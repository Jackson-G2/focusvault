#!/usr/bin/env python3
"""Unified tool boundary tests: actual stores, deterministic source fixtures."""
import datetime as dt
import json
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
from unittest.mock import patch
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'MomentumAgent'))
import tool_service as service
import observation_agent as monitor
import activity_tools as activity


class ToolServiceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.now = dt.datetime.now().astimezone().replace(hour=20, minute=0, second=0, microsecond=0).timestamp()
        self.observer_id = str(uuid.uuid4())
        self.event = str(uuid.uuid4())
        self.request = {'observerId': self.observer_id, 'paused': False, 'focus': {'phase': 'ready', 'intention': 'Fixture personal focus'},
                        'explicitFocusUntil': monitor.iso(self.now+1800), 'allowPersonalNudges': True,
                        'youtubeIsDistraction': True, 'callFreeUntil': monitor.iso(self.now+1800)}
        self.data = {'observedAt': monitor.iso(self.now), 'foreground': {'status': 'observed', 'name': 'Chrome', 'bundleId': 'com.google.Chrome'},
                     'input': {'status': 'observed', 'idleSeconds': 0}, 'console': {'status': 'observed', 'locked': False, 'onConsole': True},
                     'call': {'status': 'unknown'}, 'browser': {'status': 'observed', 'domain': 'www.youtube.com', 'bundleId': 'com.google.Chrome', 'matchesForeground': True}}
        self.calendar = {'ok': True, 'observedAt': monitor.iso(self.now), 'status': 'observed', 'availability': 'free',
                         'validUntil': monitor.iso(self.now+20), 'coverage': {'complete': True, 'accountCount': 3, 'calendarCount': 3}}

    def prepare(self, source='live'):
        service.atomic_json(self.root/'native-state.json', {'schemaVersion': 1, 'observedAt': monitor.iso(self.now), 'request': self.request})
        service.atomic_json(self.root/'calendar.json', self.calendar)
        con = activity.open_store(self.root)
        con.execute('CREATE TABLE monitor_state (id INTEGER PRIMARY KEY, value TEXT)')
        con.execute('INSERT INTO monitor_state VALUES(1,?)', (json.dumps({'sourceMode': source, 'owner': self.observer_id, 'lastEpoch': self.now,
                         'lastEvent': self.now, 'pendingEvent': self.event}),))
        con.commit(); con.close()

    def test_shared_delivery_authority_and_live_fixture_separation(self):
        self.prepare()
        with patch.object(service.time, 'time', return_value=self.now):
            self.assertTrue(service.interruption(self.root, self.event, self.data)['mayInterrupt'])
            self.assertFalse(service.interruption(self.root, str(uuid.uuid4()), self.data)['mayInterrupt'])
            self.assertFalse(service.interruption(self.root, None, self.data)['mayInterrupt'])
        con = sqlite3.connect(self.root/'activity.sqlite')
        ledger = json.loads(con.execute('SELECT value FROM monitor_state').fetchone()[0]); ledger['sourceMode'] = 'fixture'
        con.execute('UPDATE monitor_state SET value=?', (json.dumps(ledger),)); con.commit(); con.close()
        with patch.object(service.time, 'time', return_value=self.now):
            self.assertFalse(service.interruption(self.root, self.event, self.data)['mayInterrupt'])

    def test_pause_revoke_known_call_expired_calendar_and_stale_context(self):
        self.prepare()
        with patch.object(service.time, 'time', return_value=self.now):
            self.data['call'] = {'status': 'active'}
            self.assertIn('call_active', service.interruption(self.root, self.event, self.data)['reasons'])
            self.data['call'] = {'status': 'unknown'}
            self.calendar['validUntil'] = monitor.iso(self.now)
            service.atomic_json(self.root/'calendar.json', self.calendar)
            self.assertIn('calendar_unavailable', service.interruption(self.root, self.event, self.data)['reasons'])
            self.request['paused'] = True
            service.atomic_json(self.root/'native-state.json', {'schemaVersion': 1, 'observedAt': monitor.iso(self.now), 'request': self.request})
            self.assertIn('paused_or_focus_not_active', service.interruption(self.root, self.event, self.data)['reasons'])
        with patch.object(service.time, 'time', return_value=self.now+40):
            self.assertIn('native_context_missing_or_stale', service.interruption(self.root, self.event, self.data)['reasons'])

    def test_personal_rule_without_faking_active_blocking_clock(self):
        self.assertNotIn('paused_or_focus_not_active', monitor.evidence_holds(self.request, self.data, self.calendar, self.now))
        self.request['focus']['phase'] = 'paused'
        self.assertIn('paused_or_focus_not_active', monitor.evidence_holds(self.request, self.data, self.calendar, self.now))

    def test_unknown_lock_counts_zero_recent_input(self):
        rows = [{'epoch': self.now+i, 'mono': i, 'run_id': 'same', 'interval': 15, 'app': 'fixture', 'domain': None,
                 'on_console': 1, 'locked': None, 'idle': 0} for i in (0, 15)]
        result = activity.summarize(rows, self.now, self.now+30)
        self.assertEqual(result['estimatedObservedSeconds'], 15)
        self.assertEqual(result['items'][0]['recentInputSeconds'], 0)
        self.assertEqual(result['uncoveredSeconds'], 15)

    def test_model_tool_input_is_read_only_and_bounded(self):
        for name, args in [('shell', {}), ('activity_now', {'path':'/tmp'}), ('read_context', {'limit':True}),
                           ('browser_active_tab', {'browser':'arbitrary'}), ('activity_window', {'minutes':0})]:
            with self.assertRaises(ValueError): service.tool(name, args, self.root)
        for body in ({'mode':'observe','request':self.request,'fixtureRoot':'x'}, {'mode':'diagnostics','command':'x'},
                     {'mode':'tool','tool':'observe','input':{}}):
            with self.assertRaises(ValueError): service.invoke(body, self.root)
        self.assertFalse((self.root/'activity.sqlite').exists())

    def test_clean_envelopes_and_empty_vs_unavailable(self):
        result = service.tool('activity_window', state=self.root)
        self.assertEqual(result['status'], 'empty')
        self.assertEqual(result['schemaVersion'], 1)
        self.assertIn('uncovered', result['summary'])
        self.assertFalse((self.root/'activity.sqlite').exists())
        with patch.object(service.activity, 'snapshot', return_value=self.data):
            result = service.tool('browser_active_tab', state=self.root)
            self.assertEqual(result['status'], 'ready')
            self.assertEqual(result['summary'], 'www.youtube.com')
        with patch.object(service.references, 'collect', return_value={'observedAt':activity.stamp(), 'sources':{'career':{'status':'unavailable'}},'candidates':[],'schedule':[],'recentHistory':[]}):
            result = service.tool('read_context', state=self.root)
            self.assertEqual(result['status'], 'unavailable')
            self.assertIn('Completion is unverified', result['summary'])

    def test_atomic_private_state_and_scope_symlink_rejection(self):
        service.atomic_json(self.root/'safe.json', {'ok': True})
        self.assertEqual((self.root/'safe.json').stat().st_mode & 0o777, 0o600)
        (self.root/'link.json').symlink_to(self.root/'safe.json')
        with self.assertRaises(ValueError): service.read_json(self.root/'link.json')

    def test_reading_tool_does_not_record_or_initiate(self):
        with patch.object(service.activity, 'snapshot', return_value=self.data):
            service.tool('activity_now', state=self.root)
            result = service.tool('interruption_context', state=self.root)
        self.assertFalse(result['data']['mayInterrupt'])
        self.assertFalse((self.root/'activity.sqlite').exists())

    def test_calendar_boundary_invalidates_cached_free(self):
        self.calendar['validUntil'] = monitor.iso(self.now+3)
        service.atomic_json(self.root/'calendar.json', self.calendar)
        with patch.object(service.time, 'time', return_value=self.now):
            with patch.object(service.subprocess, 'run') as run:
                self.assertEqual(service.read_calendar(self.root)['availability'], 'free'); run.assert_not_called()
        with patch.object(service.time, 'time', return_value=self.now+4):
            with patch.object(service.subprocess, 'run', side_effect=OSError()):
                self.assertEqual(service.read_calendar(self.root)['availability'], 'unknown')


if __name__ == '__main__': unittest.main()
