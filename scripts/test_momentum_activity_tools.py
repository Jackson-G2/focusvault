"""Activity foundation tests: coverage and privacy, not invented productivity labels."""
import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import unittest

MODULE = Path(__file__).resolve().parents[1] / 'MomentumAgent/activity_tools.py'
spec = importlib.util.spec_from_file_location('activity_tools', MODULE)
assert spec is not None and spec.loader is not None
a = importlib.util.module_from_spec(spec)
spec.loader.exec_module(a)


def sample(app='com.cmuxterm.app', domain=None, idle=1, locked=None):
    return {'foreground': {'bundleId': app}, 'browser': {'domain': domain},
            'input': {'idleSeconds': idle}, 'console': {'onConsole': True, 'locked': locked},
            'call': {'status': 'unknown'}}


class ActivityToolTests(unittest.TestCase):
    def test_request_bounds_and_no_arbitrary_path_or_command(self):
        for request in [{}, {'tool':'shell'}, {'tool':'activity_window','input':{'minutes':True}},
                        {'tool':'activity_window','input':{'minutes':0}}, {'tool':'activity_window','input':{'path':'/etc/hosts'}},
                        {'tool':'activity_now','input':{'command':'anything'}}, {'tool':'activity_now','extra':1},
                        {'tool':'browser_active_tab','input':{'browser':None}}]:
            with self.assertRaises(ValueError): a.invoke(request)

    def test_absent_lock_flag_is_unknown_not_unlocked(self):
        value = a.console_state({'IOConsoleUsers':[{'kCGSSessionUserIDKey':501,'kCGSSessionOnConsoleKey':True}]},501)
        self.assertIsNone(value['locked'])
        self.assertEqual(value['status'],'partial')
        self.assertTrue(value['onConsole'])

    def test_other_users_console_is_not_this_users_availability(self):
        value = a.console_state({'IOConsoleUsers':[{'kCGSSessionUserIDKey':502,'kCGSSessionOnConsoleKey':True,'CGSSessionScreenIsLocked':False}]},501)
        self.assertIsNone(value['onConsole'])
        self.assertIsNone(value['locked'])

    def test_explicit_lock_flag_observed(self):
        self.assertTrue(a.console_state({'IOConsoleUsers':[{'kCGSSessionUserIDKey':501,'CGSSessionScreenIsLocked':True}]},501)['locked'])

    def test_private_browser_hosts_are_not_persisted(self):
        self.assertEqual(a.domain_bucket('patient.secret.example.com'),'other-domain')
        self.assertEqual(a.domain_bucket('www.youtube.com'),'youtube.com')
        self.assertEqual(a.domain_bucket('youtube.com.evil.example'),'other-domain')

    def test_missing_timeline_is_not_inactivity(self):
        with tempfile.TemporaryDirectory() as root:
            data = a.window(state=Path(root))
            self.assertEqual(data['status'],'not_collected')
            self.assertNotIn('unproductive',str(data))

    def test_private_numeric_store_and_read_only_window(self):
        with tempfile.TemporaryDirectory() as root:
            state=Path(root); con=a.open_store(state)
            a.record(con,sample(domain='person.secret.example.com'),'one',5,epoch=100,mono=100)
            a.record(con,sample(domain='person.secret.example.com'),'one',5,epoch=105,mono=105)
            con.close()
            path=state/'activity.sqlite'; before=path.read_bytes()
            value=a.window(minutes=1,state=state,now=110)
            self.assertEqual(value['estimatedObservedSeconds'],5)
            self.assertEqual(value['uncoveredSeconds'],55)
            self.assertEqual(value['items'][0]['domainBucket'],'other-domain')
            self.assertNotIn('person.secret',str(value))
            self.assertEqual(before,path.read_bytes())
            self.assertEqual(path.stat().st_mode&0o777,0o600)

    def test_gaps_restarts_clock_changes_never_count_as_time(self):
        rows=[]
        for run,epoch,mono in [('one',100,100),('one',105,105),('one',200,110),('two',205,115),('two',210,120)]:
            rows.append(dict(run_id=run,epoch=epoch,mono=mono,interval=5,app='com.cmuxterm.app',domain=None,idle=1,on_console=1,locked=None))
        value=a.summarize(rows,100,210)
        self.assertEqual(value['estimatedObservedSeconds'],10)
        self.assertEqual(value['interSampleGapSeconds'],100)
        self.assertEqual(value['uncoveredSeconds'],100)

    def test_background_browser_tab_is_not_counted_as_attention(self):
        with tempfile.TemporaryDirectory() as root:
            con=a.open_store(Path(root)); data=sample(domain='youtube.com')
            data['browser']['matchesForeground']=False
            a.record(con,data,'one',5,epoch=100,mono=100)
            row=con.execute('SELECT domain FROM samples').fetchone()
            self.assertIsNone(row[0]); con.close()

    def test_locked_or_idle_not_recent_input(self):
        rows=[dict(run_id='one',epoch=t,mono=t,interval=5,app='anything',domain=None,idle=400,on_console=1,locked=1) for t in (100,105)]
        value=a.summarize(rows,100,105)
        self.assertEqual(value['items'][0]['recentInputSeconds'],0)

    def test_unknown_call_and_lock_suppress_interruptions(self):
        value=a.interruption_context(sample())
        self.assertFalse(value['mayInterrupt'])
        self.assertIn('call_state_unknown',value['reasons'])
        self.assertIn('locked_or_lock_state_unknown',value['reasons'])

    def test_history_count_is_not_screen_time(self):
        with tempfile.TemporaryDirectory() as root:
            path=Path(root)/'productivity.json'; day=a.dt.datetime.now().astimezone().date().isoformat()
            path.write_text(json.dumps({'minutesByDay':{day:20}}))
            value=a.productivity(days=1,path=path)
            self.assertEqual(value['items'][0]['allowlistedMinutes'],20)
            self.assertIn('Not total screen time',value['warning'])


if __name__ == '__main__': unittest.main()
