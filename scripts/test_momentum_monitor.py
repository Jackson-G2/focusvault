"""No network/notification fixtures; SQLite lifecycle and conservative policy tests."""
import copy
import datetime as dt
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest
import uuid
from unittest.mock import patch

BASE = Path(__file__).resolve().parents[1] / 'MomentumAgent'
sys.path.insert(0, str(BASE))
spec = importlib.util.spec_from_file_location('observation_agent', BASE / 'observation_agent.py')
assert spec is not None and spec.loader is not None
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

# Local 20:00 keeps fixture tests independent of the machine's timezone.
NOW = dt.datetime(2026, 10, 14, 20, 0).astimezone().timestamp()
OBSERVER = '11f21359-6196-4b5b-9d82-bb766a9d063c'


def request(now=NOW):
    return {'observerId': OBSERVER, 'focus': {'phase': 'active', 'intention': 'Write application'},
            'paused': False, 'explicitFocusUntil': m.iso(now + 3600),
            'allowPersonalNudges': True, 'youtubeIsDistraction': True}


def snapshot(now=NOW):
    return {'observedAt': m.iso(now), 'foreground': {'status': 'observed', 'bundleId': 'com.google.Chrome'},
            'browser': {'status': 'observed', 'bundleId': 'com.google.Chrome', 'matchesForeground': True, 'domain': 'www.youtube.com'},
            'input': {'status': 'observed', 'idleSeconds': 1},
            'console': {'status': 'observed', 'onConsole': True, 'locked': False},
            'call': {'status': 'verified_free', 'observedAt': m.iso(now)}}


def calendar(now=NOW):
    return {'schemaVersion': 1, 'observedAt': m.iso(now), 'status': 'observed',
            'availability': {'meeting': False, 'rest': False, 'protectedWork': False, 'personalFocus': False}}


def step(state=None, now=NOW, req=None, data=None, cal=None, mono=None):
    return m.policy(req or request(), snapshot(now) if data is None else data,
                    calendar(now) if cal is None else cal, state or {}, now, now if mono is None else mono)


def emitted():
    state = {}
    for offset in range(0, 151, 15):
        decision, state, holds = step(state, NOW + offset)
        if decision['mayInitiate']:
            return decision, state, NOW + offset
    raise AssertionError('Complete verified fixture must have a positive branch')


class PolicyTests(unittest.TestCase):
    def test_complete_evidence_persistence_and_one_event_per_episode(self):
        decision, state, now = emitted()
        uuid.UUID(decision['eventId'])
        self.assertGreaterEqual(now - NOW, 120)
        decision, state, holds = step(state, now + 15)
        self.assertFalse(decision['mayInitiate'])
        self.assertIn('episode_already_contacted', holds)
        # Even after a long clock/sleep gap an unchanged episode cannot re-emit.
        decision, state, holds = step(state, now + 1900)
        self.assertFalse(decision['mayInitiate'])
        self.assertIn('episode_already_contacted', holds)

    def test_no_inference_from_missing_coverage_or_prompts(self):
        holds = m.evidence_holds(request(), {}, {}, NOW)
        for reason in ('observation_time_unknown', 'locked_or_lock_unknown', 'away_or_console_unknown',
                       'input_idle_or_unknown', 'call_state_unknown', 'calendar_unavailable',
                       'no_verified_foreground_rule_match'):
            self.assertIn(reason, holds)
        data = snapshot(); data['recentHermesPrompts'] = []
        data['call'] = {'status': 'unknown'}
        self.assertIn('call_state_unknown', m.evidence_holds(request(), data, calendar(), NOW))

    def test_each_safety_gate(self):
        cases = [('paused', lambda r,d,c: r.update(paused=True), 'paused_or_focus_not_active'),
                 ('ready_without_personal_window', lambda r,d,c: (r['focus'].update(phase='ready'), r.pop('explicitFocusUntil')), 'paused_or_focus_not_active'),
                 ('break', lambda r,d,c: r['focus'].update(phase='paused'), 'paused_or_focus_not_active'),
                 ('completed', lambda r,d,c: r['focus'].update(phase='completed'), 'paused_or_focus_not_active'),
                 ('lock', lambda r,d,c: d['console'].update(locked=True), 'locked_or_lock_unknown'),
                 ('unknownlock', lambda r,d,c: d['console'].pop('locked'), 'locked_or_lock_unknown'),
                 ('away', lambda r,d,c: d['console'].update(onConsole=False), 'away_or_console_unknown'),
                 ('idle', lambda r,d,c: d['input'].update(idleSeconds=300), 'input_idle_or_unknown'),
                 ('call', lambda r,d,c: d['call'].update(status='active'), 'call_active'),
                 ('meeting', lambda r,d,c: c['availability'].update(meeting=True), 'meeting_rest_or_protected_work'),
                 ('rest', lambda r,d,c: c['availability'].update(rest=True), 'meeting_rest_or_protected_work'),
                 ('work', lambda r,d,c: c['availability'].update(protectedWork=True), 'meeting_rest_or_protected_work'),
                 ('rule', lambda r,d,c: r.pop('youtubeIsDistraction'), 'user_distraction_rule_unconfirmed'),
                 ('consent', lambda r,d,c: r.pop('allowPersonalNudges'), 'user_distraction_rule_unconfirmed'),
                 ('interval', lambda r,d,c: r.pop('explicitFocusUntil'), 'personal_focus_interval_unconfirmed'),
                 ('research', lambda r,d,c: r.update(youtubeIsDistraction=False), 'user_distraction_rule_unconfirmed'),
                 ('background', lambda r,d,c: d['browser'].update(matchesForeground=False), 'no_verified_foreground_rule_match'),
                 ('permission_only', lambda r,d,c: d['browser'].update(status='no_readable_browser_window',permissionCode=0), 'no_verified_foreground_rule_match')]
        for name, change, reason in cases:
            with self.subTest(name=name):
                r,d,c = request(),snapshot(),calendar(); change(r,d,c)
                decision,_,holds = step(req=r,data=d,cal=c)
                self.assertFalse(decision['mayInitiate']); self.assertIn(reason,holds)

    def test_workhours_floor_even_explicit_focus(self):
        now = dt.datetime(2026,10,14,12,0).astimezone().timestamp()
        self.assertIn('protected_09_17', m.evidence_holds(request(now),snapshot(now),calendar(now),now))

    def test_explicit_call_self_report_is_bounded_and_never_overrides_active_call(self):
        r,d = request(),snapshot(); d['call']={'status':'unknown'}
        self.assertIn('call_state_unknown',m.evidence_holds(r,d,calendar(),NOW))
        r['callFreeUntil']=m.iso(NOW+60)
        self.assertNotIn('call_state_unknown',m.evidence_holds(r,d,calendar(),NOW))
        d['call']['status']='active'
        self.assertIn('call_active',m.evidence_holds(r,d,calendar(),NOW))
        d['call']['status']='unknown'; r['callFreeUntil']=m.iso(NOW-1)
        self.assertIn('call_state_unknown',m.evidence_holds(r,d,calendar(),NOW))

    def test_calendar_worker_schema_only_complete_fresh_free(self):
        for complete, status, age in [(False,'free',0),(True,'free',31),(True,'unknown',0)]:
            c={'ok':True,'status':'observed','observedAt':m.iso(NOW-age),
               'availability':status,'coverage':{'complete':complete}}
            self.assertIsNone(m.calendar_availability(c,NOW))
        c={'ok':True,'status':'observed','observedAt':m.iso(NOW),'availability':'free','coverage':{'complete':True}}
        self.assertEqual(m.calendar_availability(c,NOW)['meeting'],False)
        c['availability']='busy'
        self.assertTrue(m.calendar_availability(c,NOW)['meeting'])

    def test_future_stale_clock_sleep_and_restart_reset_persistence(self):
        _,state,_=step()
        for now, mono in [(NOW+1000,NOW+15),(NOW+15,NOW+1000),(NOW-1,NOW+15)]:
            decision,new,holds=step(state,now,mono=mono)
            self.assertFalse(decision['mayInitiate']); self.assertIn('observation_start_or_gap',holds)
            self.assertNotIn('eligibleSince',new)
        for observed in (NOW+1,NOW-11):
            d=snapshot(); d['observedAt']=m.iso(observed)
            self.assertIn('observation_stale_or_future',step(data=d)[2])
        r=request(); r['observerId']=str(uuid.uuid4())
        self.assertIn('observation_start_or_gap',step(state,NOW+15,req=r)[2])

    def test_cooldown_and_ignored_events_reduce_contact_never_escalate(self):
        decision,state,now=emitted()
        r=request();r['feedback']={'eventId':decision['eventId'],'status':'ignored'}
        _,state,holds=step(state,now+15,req=r)
        self.assertEqual(state['ignored'],1);self.assertIn('cooldown',holds)
        self.assertIn('cooldown',step(state,now+2000)[2])
        state.update(ignored=3)
        self.assertIn('contact_disabled_after_ignored_events',step(state,now+4000)[2])

    def test_new_episode_only_after_acknowledgement_cooldown_and_new_evidence(self):
        first,state,now=emitted()
        r=request();r['feedback']={'eventId':first['eventId'],'status':'acknowledged'}
        d=snapshot(now+15);d['foreground']['bundleId']='com.apple.Terminal'
        _,state,_=step(state,now+15,req=r,data=d)
        self.assertNotIn('pendingEvent',state)
        self.assertNotIn('emittedEpisode',state)
        start=now+1900
        second=None
        for offset in range(0,151,15):
            decision,state,_=step(state,start+offset)
            if decision['mayInitiate']:
                second=decision
                break
        self.assertIsNotNone(second)
        assert second is not None
        self.assertNotEqual(first['eventId'],second['eventId'])

    def test_productive_app_exits_episode_but_does_not_initiate(self):
        _,state,now=emitted();d=snapshot(now+15)
        d['foreground']['bundleId']='com.apple.Terminal';d['browser']={'status':'not_foreground_browser'}
        decision,state,holds=step(state,now+15,data=d)
        self.assertFalse(decision['mayInitiate']);self.assertNotIn('emittedEpisode',state)
        self.assertIn('no_verified_foreground_rule_match',holds)

    def test_validation_rejects_unknown_keys_unbounded_intervals_and_coercions(self):
        for field,value in [('observerId','bad'),('paused',1),('youtubeIsDistraction','true'),
                            ('explicitFocusUntil',m.iso(NOW+14401)),('callFreeUntil','not-a-time'),
                            ('shell','anything')]:
            r=request();r[field]=value
            with self.assertRaises((ValueError,TypeError)):m.validate(r,NOW)
        r=request();r['focus']['intention']='x'*101
        with self.assertRaises(ValueError):m.validate(r,NOW)


class TickTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup)
        self.root=Path(self.temp.name);self.fixture=self.root/'fixtures';self.fixture.mkdir()
        self.state=self.root/'state'
        self.write_fixture(NOW)

    def write_fixture(self,now,domain='www.youtube.com'):
        d=snapshot(now);d['browser']['domain']=domain
        for name,value in [('snapshot',d),('clock',{'epoch':now,'mono':now}),('calendar',calendar(now))]:
            (self.fixture/(name+'.json')).write_text(json.dumps(value))

    def tick(self):return m.tick(request(),self.state,self.fixture)

    def test_real_sqlite_ticks_same_owner_and_no_backfill(self):
        first=self.tick();self.assertFalse(first['decision']['mayInitiate'])
        self.write_fixture(NOW+15,domain='private.medical.example');self.tick()
        con=sqlite3.connect(self.state/'activity.sqlite');self.addCleanup(con.close)
        rows=con.execute('SELECT run_id,domain FROM samples ORDER BY id').fetchall()
        self.assertEqual(rows,[(OBSERVER,'youtube.com'),(OBSERVER,'other-domain')])
        self.assertEqual((self.state/'activity.sqlite').stat().st_mode&0o777,0o600)
        value=m.activity.window(1,self.state,NOW+15)
        self.assertEqual(value['estimatedObservedSeconds'],15)
        self.write_fixture(NOW+1000);self.tick()
        value=m.activity.window(30,self.state,NOW+1000)
        self.assertEqual(value['estimatedObservedSeconds'],15)
        self.assertNotIn('private.medical', (self.state/'activity.sqlite').read_bytes().decode('utf-8',errors='ignore'))

    def test_fixture_positive_branch_is_labelled_not_live(self):
        out = None
        for offset in range(0,151,15):
            self.write_fixture(NOW+offset);out=self.tick()
            if out['decision']['mayInitiate']:break
        assert out is not None
        self.assertTrue(out['decision']['mayInitiate'])
        self.assertIn({'name':'source','status':'fixture_not_live'},out['coverage'])
        self.assertFalse(self.tick()['decision']['mayInitiate'])

    def test_single_owner_lock_and_lease_recovery(self):
        self.tick();self.write_fixture(NOW+15)
        r=request();r['observerId']=str(uuid.uuid4())
        with self.assertRaises(RuntimeError):m.tick(r,self.state,self.fixture)
        with open(self.state/'collector.lock','a') as lock:
            fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
            with self.assertRaises(BlockingIOError):self.tick()
        self.write_fixture(NOW+1000)
        out=m.tick(r,self.state,self.fixture)
        self.assertEqual(out['decision']['reason'],'observation_start_or_gap')

    def test_expired_consent_still_collects_but_never_authorises(self):
        r=request();r['explicitFocusUntil']=m.iso(NOW-1);r['callFreeUntil']=m.iso(NOW-1)
        d=snapshot();d['call']={'status':'unknown'}
        (self.fixture/'snapshot.json').write_text(json.dumps(d))
        out=m.tick(r,self.state,self.fixture)
        self.assertFalse(out['decision']['mayInitiate'])
        self.assertIn({'name':'hold','status':'personal_focus_interval_unconfirmed'},out['coverage'])
        self.assertIn({'name':'hold','status':'call_state_unknown'},out['coverage'])
        con=sqlite3.connect(self.state/'activity.sqlite');self.addCleanup(con.close)
        self.assertEqual(con.execute('SELECT count(*) FROM samples').fetchone()[0],1)

    def test_stale_source_not_inserted(self):
        (self.fixture/'snapshot.json').write_text(json.dumps(snapshot(NOW-11)))
        self.assertEqual(self.tick()['decision']['reason'],'observation_stale_or_future')
        con=sqlite3.connect(self.state/'activity.sqlite');self.addCleanup(con.close)
        self.assertEqual(con.execute('SELECT count(*) FROM samples').fetchone()[0],0)

    def test_cli_exact_single_json_and_bounded_failure(self):
        command=[sys.executable,str(BASE/'observation_agent.py'),'--state-dir',str(self.state),'--fixture-root',str(self.fixture)]
        result=subprocess.run(command,input=json.dumps(request()),text=True,capture_output=True,timeout=10)
        self.assertEqual(result.returncode,0,result.stderr)
        out=json.loads(result.stdout);self.assertTrue(out['ok']);self.assertEqual(result.stdout.count('\n'),1)
        bad=subprocess.run(command,input='x'*9000,text=True,capture_output=True,timeout=10)
        self.assertEqual(bad.returncode,1);self.assertFalse(json.loads(bad.stdout)['ok']);self.assertEqual(bad.stderr,'')

    def test_incomplete_stdin_has_eight_second_hard_deadline(self):
        child=subprocess.Popen([sys.executable,str(BASE/'observation_agent.py'),'--state-dir',str(self.state)],
                               stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        try:
            child.wait(timeout=9.5)
            self.assertEqual(child.returncode,1)
            assert child.stdout is not None and child.stderr is not None
            self.assertFalse(json.loads(child.stdout.read())['ok'])
            self.assertEqual(child.stderr.read(),b'')
        finally:
            if child.poll() is None:child.kill();child.wait()
            for stream in (child.stdin,child.stdout,child.stderr):
                if stream is not None:stream.close()

    def test_fixtures_refuse_existing_unlabelled_samples(self):
        con=m.activity.open_store(self.state)
        m.activity.record(con,snapshot(),OBSERVER,15,epoch=NOW,mono=NOW)
        con.close()
        with self.assertRaises(ValueError):self.tick()

    def test_fixtures_cannot_write_default_live_store(self):
        with self.assertRaises(ValueError):m.tick(request(),m.activity.STATE,self.fixture)

    def test_injected_snapshot_uses_live_adapter_path_without_network(self):
        with patch.object(m.activity,'snapshot',return_value=snapshot()),patch.object(m.time,'time',return_value=NOW):
            out=m.tick(request(),self.state)
        self.assertIn({'name':'source','status':'live'},out['coverage'])
        self.assertIn({'name':'hold','status':'calendar_unavailable'},out['coverage'])
        with self.assertRaises(ValueError):m.tick(request(),self.state,self.fixture)


if __name__=='__main__':unittest.main()
