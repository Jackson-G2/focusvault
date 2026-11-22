"""Read-only context quality regressions; fixtures never touch the actual vault/history."""
import importlib.util
import json
import sqlite3
import tempfile
import unittest
from pathlib import Path

SPEC = importlib.util.spec_from_file_location('momentum_context', Path(__file__).resolve().parents[1] / 'MomentumAgent/context.py')
assert SPEC is not None and SPEC.loader is not None
context = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(context)


class ContextQuality(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name).resolve()
        self.vault = self.base / 'vault'
        self.vault.mkdir()
        self.history = self.base / 'history.sqlite'

    def note(self, path, text):
        dest = self.vault / path
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(text)
        return dest

    def db(self):
        con = sqlite3.connect(self.history)
        con.executescript('CREATE TABLE sessions(id TEXT,title TEXT,started_at REAL,source TEXT,parent_session_id TEXT); CREATE TABLE messages(id INTEGER,session_id TEXT,role TEXT,content TEXT,timestamp REAL,active INTEGER);')
        return con

    def collect(self, limit=8):
        return context.collect(limit, self.vault, self.history)

    def test_unavailable_empty_and_malformed_are_distinct(self):
        data = self.collect()
        self.assertTrue(all(v['status'] == 'unavailable' for v in data['sources'].values()))
        self.note('01-Dashboard/Calendar.md', '# Calendar\n')
        self.note('02-Me/Me.md', '')
        (self.vault / '07-Career').mkdir()
        with self.db():
            pass
        data = self.collect()
        self.assertTrue(all(v['status'] == 'empty' for v in data['sources'].values()))
        self.history.write_bytes(b'not sqlite')
        self.note('02-Me/Me.md', '---\nGovy: frontmatter secret')
        data = self.collect()
        self.assertEqual(data['sources']['history']['status'], 'unavailable')
        self.assertEqual(data['sources']['profile']['status'], 'partial')
        self.assertFalse(data['profileOverview'])
        self.note('01-Dashboard/Calendar.md', '\ufffd\n')
        self.assertFalse(self.collect()['schedule'])

    def test_markdown_cleanup_templates_fences_and_original_citation(self):
        path = self.note('07-Career/A.md', '---\n- [ ] Hidden YAML\n---\n# Goals\n```\n- [ ] Hidden code\n```\n~~~python\n- [ ] Hidden alternate code\n~~~\n- [ ] **Review** [[publication draft]]\n- [ ] Review publication draft\n- [ ] Example task: replace this\n- [ ] TBD\n## Templates\n- [ ] Fake item\n## Completed\n- [ ] Old item\n')
        self.note('07-Career/B.md', '- [ ] Review [publication draft](https://example.test)\n')
        data = self.collect()
        self.assertEqual([x['text'] for x in data['candidates']], ['Review publication draft'])
        item = data['candidates'][0]
        self.assertEqual(item['path'], str(path))
        self.assertEqual(item['line'], 11)
        self.assertEqual(item['citation'], {'path': str(path), 'line': 11})
        self.assertIn('not verified pending', item['status'])

    def test_schedule_profile_source_metadata_and_bounds(self):
        self.note('01-Dashboard/Calendar.md', '# Calendar\n| Time | Activity |\n|---|---|\n| 9:00 AM | **Work** on [[Govy]] |\n- [[Lime Recruitment|Lime]] weekdays\n')
        self.note('02-Me/Me.md', '# Profile\n- **Govy** founder\nLime ' + 'x' * 1000)
        data = self.collect()
        self.assertEqual(data['schemaVersion'], 2)
        self.assertEqual(data['schedule'][0]['text'], '9:00 AM; Work on Govy')
        for key in ('schedule', 'profileOverview'):
            for item in data[key]:
                self.assertLessEqual(len(item['text']), 240)
                self.assertIsInstance(item['line'], int)
                self.assertIn('unverified', item['status'])
                self.assertEqual(item['sourceStatus'], 'source-listed')
                self.assertIn(item['source'], data['sources'])
                self.assertEqual(item['citation']['line'], item['line'])
        self.assertFalse('|' in json.dumps(data['schedule']))

    def test_history_relevance_before_limit_active_roles_and_read_only(self):
        with self.db() as con:
            con.execute("INSERT INTO sessions VALUES('relevant','Govy onboarding',1,'cli',NULL)")
            for i in range(30):
                con.execute('INSERT INTO sessions VALUES(?,?,?,?,?)', (str(i), 'Unrelated topic', i + 2, 'cli', None))
            for row in [(1, 'relevant', 'user', 'Review **Govy** onboarding', 1, 1), (2, 'relevant', 'assistant', 'Previously completed a review', 2, 1), (3, 'relevant', 'tool', 'PRIVATE TOOL RESULT', 3, 1), (4, 'relevant', 'user', 'REWOUND PRIVATE', 4, 0)]:
                con.execute('INSERT INTO messages VALUES(?,?,?,?,?,?)', row)
        before = self.history.read_bytes()
        data = self.collect(1)
        self.assertEqual(self.history.read_bytes(), before)
        self.assertEqual(len(data['recentHistory']), 1)
        history = data['recentHistory'][0]
        self.assertEqual(history['sessionId'], 'relevant')
        self.assertIsNone(history['line'])
        self.assertEqual([e['role'] for e in history['excerpts']], ['user', 'assistant'])
        self.assertNotIn('PRIVATE', json.dumps(data))
        self.assertFalse(data['candidates'])
        self.assertIn('unverified', history['status'])
        self.assertEqual(history['excerpts'][0]['citation']['messageId'], 1)

    def test_symlink_sources_and_nested_symlinks_do_not_leak(self):
        outside = self.base / 'private.md'
        outside.write_text('- [ ] OUTSIDE PRIVATE\n')
        career = self.vault / '07-Career'
        career.mkdir()
        (career / 'Outside.md').symlink_to(outside)
        (career / 'alias').symlink_to(self.base, target_is_directory=True)
        data = self.collect()
        self.assertFalse(data['candidates'])
        self.assertNotIn('OUTSIDE PRIVATE', json.dumps(data))
        self.assertEqual(data['sources']['career']['status'], 'unavailable')
        linked = self.base / 'linked-vault'
        linked.symlink_to(self.vault, target_is_directory=True)
        self.assertFalse(context.collect(8, linked, self.history)['candidates'])

    def test_historical_register_rows_never_promote_to_current(self):
        self.note('07-Career/Action Register.md', '## Current / Next\n| ID | Action | Owner | Status / evidence | Acceptance / next step |\n| A01 | Review draft | Owner | Source says ongoing | Check the draft |\n| A02 | Finished work | Owner | Completed | Check old result |\n## Historical\n| A03 | Old obligation | Owner | Ongoing | Do something |\n- [ ] Old checkbox\n')
        data = self.collect()
        self.assertEqual([x['text'] for x in data['candidates']], ['Review draft'])
        self.assertEqual(data['candidates'][0]['referenceStatus'], 'Source says ongoing')
        self.assertEqual(data['candidates'][0]['nextAction'], 'Check the draft')

    def test_history_unsupported_schema_and_titles_only_coverage(self):
        with sqlite3.connect(self.history) as con:
            con.execute('CREATE TABLE sessions(id TEXT)')
        self.assertEqual(self.collect()['sources']['history']['status'], 'unavailable')
        self.history.unlink()
        with sqlite3.connect(self.history) as con:
            con.executescript("CREATE TABLE sessions(id TEXT,title TEXT,started_at REAL,source TEXT,parent_session_id TEXT); INSERT INTO sessions VALUES('one','Govy review',1,'cli',NULL);")
        data = self.collect()
        self.assertEqual(data['sources']['history']['status'], 'partial')
        self.assertEqual(data['sources']['history']['excerptCount'], 0)
        self.assertEqual(data['recentHistory'][0]['excerpts'], [])
        self.assertIn('titles only', data['sources']['history']['reason'])

    def test_invalid_utf8_limits_and_source_exclusions(self):
        path = self.note('07-Career/A.md', '- [ ] First real action\n' * 2100)
        self.note('07-Career/Sources/private.md', '- [ ] EXCLUDED\n')
        self.assertEqual(len(self.collect(1)['candidates']), 1)
        self.assertEqual(self.collect()['sources']['career']['status'], 'partial')
        path.write_bytes(b'\xff')
        self.assertEqual(self.collect()['sources']['career']['status'], 'unavailable')
        for limit in (True, 0, 9, '8'):
            with self.assertRaises(ValueError):
                self.collect(limit)


if __name__ == '__main__':
    unittest.main()
