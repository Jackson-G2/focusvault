"""Independent parent-side durability/transport smoke tests. Only isolated fixtures."""
import json
from pathlib import Path
import select
import shutil
import subprocess
import tempfile
import unittest
import uuid

ROOT = Path(__file__).resolve().parents[1]
AGENT = ROOT / 'MomentumAgent' / 'agent.mjs'
NODE = shutil.which('node') or '/opt/homebrew/bin/node'


class MomentumDurabilityTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='vaulty-momentum-durability-')
        self.root = Path(self.tmp.name)
        self.state = self.root/'state'
        self.fixture = self.root/'fixture'
        self.note = self.fixture/'vault/07-Career/Next.md'
        self.note.parent.mkdir(parents=True)
        self.note.write_text('# Next\n- [ ] First useful action\n')
        self.request = {'requestId': str(uuid.uuid4()), 'mode': 'checkin', 'limit': 8}

    def tearDown(self):
        self.tmp.cleanup()

    def invoke(self, request=None):
        result = subprocess.run([NODE, str(AGENT), '--state-dir', str(self.state),
                                 '--fixture-root', str(self.fixture)],
                                input=json.dumps(request or self.request), text=True,
                                capture_output=True, timeout=35)
        return result, json.loads(result.stdout)

    def test_real_sqlite_reopen_and_duplicate_request(self):
        first, value = self.invoke()
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertTrue(value['ok'])
        self.assertEqual(value['engine'], 'pi-durable')
        self.assertIn('First useful action', value['action']['title'])
        self.note.write_text('# Next\n- [ ] Changed after first decision\n')
        second, again = self.invoke()
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(value, again)
        database = self.state/'session.sqlite'
        self.assertTrue(database.is_file())
        # Inspect through the same SQLite runtime that created this fixture;
        # avoid making a cross-runtime reader part of the durability contract.
        inspect = subprocess.run([NODE, '--input-type=module', '-e',
            "import {DatabaseSync} from 'node:sqlite'; const db=new DatabaseSync(process.argv[1],{readOnly:true}); try {console.log(JSON.stringify(db.prepare(\"SELECT count(*) AS n FROM sqlite_master WHERE type='table'\").get()));} finally {db.close();}",
            str(database)], capture_output=True, text=True, timeout=5)
        self.assertEqual(inspect.returncode, 0, inspect.stderr)
        self.assertGreater(json.loads(inspect.stdout)['n'], 0)
        fresh = dict(self.request, requestId=str(uuid.uuid4()))
        third, updated = self.invoke(fresh)
        self.assertEqual(third.returncode, 0, third.stderr)
        self.assertIn('Changed after first decision', updated['action']['title'])

    def test_invalid_request_rejected_without_creating_state(self):
        process, value = self.invoke({'requestId': 'invalid', 'mode': 'checkin', 'limit': 8})
        self.assertNotEqual(process.returncode, 0)
        self.assertFalse(value['ok'])
        self.assertFalse((self.state/'session.sqlite').exists())

    def test_cross_process_owner_lock(self):
        self.state.mkdir()
        owner = subprocess.Popen(['/usr/bin/python3', str(ROOT/'MomentumAgent/lock.py'), str(self.state/'owner.lock')],
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        assert owner.stdin is not None and owner.stdout is not None
        try:
            ready, _, _ = select.select([owner.stdout], [], [], 5)
            self.assertTrue(ready, 'fixture owner did not start')
            self.assertEqual(owner.stdout.readline().strip(), 'READY')
            contender, value = self.invoke()
            self.assertNotEqual(contender.returncode, 0)
            self.assertFalse(value['ok'])
        finally:
            owner.stdin.close()
            owner.wait(timeout=5)
            owner.stdout.close()
        next_process, value = self.invoke()
        self.assertEqual(next_process.returncode, 0, next_process.stderr)
        self.assertTrue(value['ok'])

    def test_crash_after_read_recovers_with_fresh_context(self):
        runner = self.root/'crash-probe.mjs'
        runner.write_text("import {ownerLock} from " + json.dumps((ROOT/'MomentumAgent/platform.mjs').as_uri()) + ";\n" +
                          "import {checkin} from " + json.dumps((ROOT/'MomentumAgent/backend.mjs').as_uri()) + ";\n" +
                          "const release=await ownerLock("+json.dumps(str(self.state))+");\n" +
                          "try { await checkin("+json.dumps(self.request)+", {stateDir:"+json.dumps(str(self.state))+
                          ",fixtureRoot:"+json.dumps(str(self.fixture))+
                          ", afterRead: async()=>{process.stdout.write('AFTER_READ\\n');await new Promise(()=>{});}}); } finally {await release();}\n")
        child = subprocess.Popen([NODE, str(runner)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        assert child.stdout is not None and child.stderr is not None
        try:
            readable, _, _ = select.select([child.stdout], [], [], 15)
            self.assertTrue(readable, 'durable task did not reach read checkpoint')
            self.assertEqual(child.stdout.readline().strip(), 'AFTER_READ')
            self.note.write_text('# Next\n- [ ] Fresh context after killed process\n')
            child.kill()
            child.wait(timeout=5)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)
            child.stdout.close()
            child.stderr.close()
        restored, value = self.invoke()
        self.assertEqual(restored.returncode, 0, restored.stderr)
        self.assertTrue(value['ok'])
        self.assertIn('Fresh context after killed process', value['action']['title'])


if __name__ == '__main__':
    unittest.main()
