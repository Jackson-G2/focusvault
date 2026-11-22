#!/usr/bin/env python3
"""Offline tests only. Run /usr/bin/python3 -B scripts/test_momentum_calendar.py.
Fixture replay uses temporary directories; no credentials or network are accessed.
"""
import copy
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch
from types import SimpleNamespace

MODULE = Path(__file__).resolve().parents[1] / 'MomentumAgent/calendar_probe.py'
spec = importlib.util.spec_from_file_location('momentum_calendar_probe', MODULE)
assert spec is not None and spec.loader is not None
p = importlib.util.module_from_spec(spec)
spec.loader.exec_module(p)
NOW = p.dt.datetime(2026, 10, 14, 2, 30, tzinfo=p.UTC)
CAL = {'id': 'own', 'accessRole': 'owner', 'timeZone': 'Australia/Brisbane'}
EVENT = {'start': {'dateTime': '2026-10-14T12:00:00+10:00'},
         'end': {'dateTime': '2026-10-14T13:00:00+10:00'}}


def data(items=None):
    return {'now': p.iso(NOW), 'accounts': [{'calendars': {'items': [copy.deepcopy(CAL)]},
            'events': {'own': {'items': copy.deepcopy(items or [])}}}]}


class Memory:
    def __init__(self, fixture):
        self.fixture = fixture
        self.accounts = list(range(len(fixture['accounts'])))
        self.event_calls = 0

    def calendars(self, account):
        value = self.fixture['accounts'][account]['calendars']
        if value == 'error':
            raise PermissionError()
        return value

    def events(self, account, cal, now):
        self.event_calls += 1
        value = self.fixture['accounts'][account]['events'][cal['id']]
        if value == 'error':
            raise PermissionError()
        return value


class ProbeTests(unittest.TestCase):
    def run_data(self, value):
        return p.probe(Memory(value), NOW)

    def assert_unknown(self, result):
        self.assertEqual(result['availability'], 'unknown')
        self.assertFalse(result['ok'])
        self.assertFalse(result['coverage']['complete'])
        self.assertEqual(result['status'], 'unavailable')

    def test_free(self):
        r = self.run_data(data())
        self.assertEqual(r['availability'], 'free')
        self.assertEqual(r['coverage'], {'accountCount': 1, 'calendarCount': 1, 'complete': True})

    def test_busy_and_redacted(self):
        event = dict(EVENT, summary='SECRET', description='SECRET', attendees=[{'email': 'SECRET'}])
        r = self.run_data(data([event]))
        self.assertEqual(r['availability'], 'busy')
        self.assertEqual(r['currentEvents'], [{'startsAt': '2026-10-14T02:00:00Z',
                         'endsAt': '2026-10-14T03:00:00Z', 'allDay': False, 'source': 'calendar'}])
        self.assertNotIn('SECRET', json.dumps(r))

    def test_cancelled_transparent(self):
        r = self.run_data(data([dict(EVENT, status='cancelled'), dict(EVENT, transparency='transparent')]))
        self.assertEqual(r['availability'], 'free')

    def test_tentative_is_plan_busy(self):
        self.assertEqual(self.run_data(data([dict(EVENT, status='tentative')]))['availability'], 'busy')

    def test_expanded_recurrence(self):
        e = dict(EVENT, recurringEventId='not exported', originalStartTime=EVENT['start'])
        self.assertEqual(self.run_data(data([e]))['availability'], 'busy')

    def test_naive_explicit_event_zone(self):
        event = {'start': {'dateTime': '2026-10-14T12:00:00', 'timeZone': 'Australia/Brisbane'},
                 'end': {'dateTime': '2026-10-14T13:00:00', 'timeZone': 'Australia/Brisbane'}}
        self.assertEqual(self.run_data(data([event]))['availability'], 'busy')

    def test_naive_calendar_zone(self):
        e = {'start': {'dateTime': '2026-10-14T12:00:00'}, 'end': {'dateTime': '2026-10-14T13:00:00'}}
        self.assertEqual(self.run_data(data([e]))['availability'], 'busy')

    def test_all_day_calendar_zone(self):
        event = {'start': {'date': '2026-10-14'}, 'end': {'date': '2026-10-15'}}
        r = self.run_data(data([event]))
        self.assertEqual(r['availability'], 'busy')
        self.assertEqual(r['currentEvents'][0]['startsAt'], '2026-10-13T14:00:00Z')
        self.assertTrue(r['currentEvents'][0]['allDay'])

    def test_missing_timezone_all_day_unknown(self):
        d = data([{'start': {'date': '2026-10-14'}, 'end': {'date': '2026-10-15'}}])
        del d['accounts'][0]['calendars']['items'][0]['timeZone']
        self.assert_unknown(self.run_data(d))

    def test_interval_half_open(self):
        for start, end, expected in [('02:30', '03:00', 'busy'), ('02:00', '02:30', 'free'),
                                     ('03:00', '04:00', 'free')]:
            e = {'start': {'dateTime': '2026-10-14T' + start + ':00Z'},
                 'end': {'dateTime': '2026-10-14T' + end + ':00Z'}}
            self.assertEqual(self.run_data(data([e]))['availability'], expected)

    def test_invalid_event_unknown(self):
        for e in [{}, {'start': EVENT['end'], 'end': EVENT['start']},
                  {'start': {'dateTime': 'bad'}, 'end': EVENT['end']},
                  {'start': {'date': '2026-10-14'}, 'end': EVENT['end']}]:
            self.assert_unknown(self.run_data(data([e])))

    def test_dst_ambiguous_and_gap(self):
        for time_value in ['2026-11-01T01:30:00', '2026-03-08T02:30:00']:
            with self.assertRaises(ValueError):
                p.instant({'dateTime': time_value}, 'America/New_York')

    def test_dst_offset_is_unambiguous(self):
        self.assertEqual(p.iso(p.instant({'dateTime': '2026-11-01T01:30:00-04:00'}, None)),
                         '2026-11-01T05:30:00Z')

    def test_pagination_never_free_or_known_busy(self):
        for items in [[], [EVENT]]:
            for resource in ['calendars', 'events']:
                d = data(items)
                page = d['accounts'][0][resource]
                if resource == 'events':
                    page = page['own']
                page['nextPageToken'] = 'more'
                self.assert_unknown(self.run_data(d))

    def test_failures(self):
        for key in ['calendars', 'events']:
            d = data()
            if key == 'events':
                d['accounts'][0]['events']['own'] = 'error'
            else:
                d['accounts'][0]['calendars'] = 'error'
            self.assert_unknown(self.run_data(d))

    def test_partial_account_failure(self):
        d = data([EVENT])
        d['accounts'].append({'calendars': 'error'})
        r = self.run_data(d)
        self.assert_unknown(r)
        self.assertEqual(r['coverage']['accountCount'], 1)
        self.assertEqual(len(r['currentEvents']), 1)

    def test_no_accounts_or_own_calendars(self):
        self.assert_unknown(self.run_data({'accounts': []}))
        d = data()
        d['accounts'][0]['calendars']['items'][0]['accessRole'] = 'reader'
        self.assert_unknown(self.run_data(d))

    def test_hidden_owner_included_shared_excluded(self):
        d = data()
        d['accounts'][0]['calendars']['items'][0].update(hidden=True, selected=False)
        d['accounts'][0]['calendars']['items'].append({'id': 'shared', 'accessRole': 'writer'})
        self.assertEqual(self.run_data(d)['availability'], 'free')

    def test_account_cap(self):
        d = data()
        d['accounts'] *= 4
        self.assert_unknown(self.run_data(d))

    def test_calendar_cap(self):
        d = data()
        a = d['accounts'][0]
        a['calendars']['items'] = [dict(CAL, id=str(i)) for i in range(11)]
        a['events'] = {str(i): {'items': []} for i in range(11)}
        source = Memory(d)
        self.assert_unknown(p.probe(source, NOW))
        self.assertEqual(source.event_calls, 10)

    def test_event_cap(self):
        d = data([EVENT] * 251)
        self.assert_unknown(self.run_data(d))

    def test_duplicate_events_deduplicated(self):
        r = self.run_data(data([EVENT, EVENT]))
        self.assertEqual(len(r['currentEvents']), 1)

    def test_current_output_cap(self):
        events = []
        for i in range(65):
            events.append({'start': {'dateTime': p.iso(NOW - p.dt.timedelta(seconds=i))},
                           'end': {'dateTime': p.iso(NOW + p.dt.timedelta(minutes=1))}})
        r = self.run_data(data(events))
        self.assert_unknown(r)
        self.assertEqual(len(r['currentEvents']), 64)

    def test_live_request_contract_without_network(self):
        source = object.__new__(p.Live)
        calls = []
        source.get = lambda *args: calls.append(args) or {}
        source.calendars('account')
        source.events('account', CAL, NOW)
        self.assertEqual(calls[0][1], 'users/me/calendarList')
        self.assertEqual(calls[1][1], 'calendars/own/events')
        params = calls[1][2]
        self.assertEqual(params['singleEvents'], 'true')
        self.assertEqual(params['timeZone'], 'UTC')
        self.assertEqual(params['timeMin'], '2026-10-14T01:30:00Z')
        self.assertEqual(params['timeMax'], '2026-10-14T03:30:00Z')
        for _, _, params in calls:
            for field in ['summary', 'attendees', 'description']:
                self.assertNotIn(field, params['fields'])

    def test_live_call_budget(self):
        source = object.__new__(p.Live)
        source.deadline = time.monotonic() + 1
        source.calls = p.MAX_CALLS
        with self.assertRaises(TimeoutError):
            source.get('unused', 'unused', {})

    def test_live_missing_credentials_no_network(self):
        source = object.__new__(p.Live)
        source.deadline = time.monotonic() + 1
        source.calls = 0
        source.credentials = {}
        with self.assertRaises(PermissionError):
            source.get('unused', 'unused', {})
        self.assertEqual(source.calls, 0)

    def test_cli_deadline_bounds_open_stdin(self):
        start = time.monotonic()
        child = subprocess.Popen(['/usr/bin/python3', '-B', str(MODULE)],
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        assert child.stdin is not None and child.stdout is not None and child.stderr is not None
        try:
            # Deliberately leave stdin open: supervisor must not wait forever.
            child.wait(timeout=8)
            output = child.stdout.read()
            self.assertLess(time.monotonic() - start, 8)
            self.assert_unknown(json.loads(output))
            self.assertIn('deadline', json.loads(output)['warning'])
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
            child.stdin.close()
            child.stdout.close()
            child.stderr.close()

    def test_cli_fixture_and_validation(self):
        with tempfile.TemporaryDirectory() as root:
            (Path(root) / 'probe.json').write_text(json.dumps(data([EVENT])))
            for request, expected in [('{}', 'busy'), ('', 'busy'), ('{"fixtureRoot":"bad"}', 'unknown'),
                                      ('[]', 'unknown'), ('null', 'unknown'), ('not json', 'unknown'),
                                      ('{"accounts":["personal"]}', 'unknown'), ('x' * 4097, 'unknown')]:
                run = subprocess.run(['/usr/bin/python3', '-B', str(MODULE), '--fixture-root', root],
                                     input=request, text=True, capture_output=True, timeout=8)
                self.assertEqual(run.returncode, 0)
                r = json.loads(run.stdout)
                self.assertEqual(r['availability'], expected)
                self.assertEqual(set(r) - {'validUntil'}, {'ok', 'observedAt', 'status', 'availability',
                                          'currentEvents', 'coverage', 'warning',
                                          'code', 'recovery', 'source'})
                if r['status'] == 'observed':
                    self.assertIn('validUntil', r)
                    self.assertLessEqual(p.dt.datetime.fromisoformat(r['validUntil'].replace('Z', '+00:00')) - p.dt.datetime.fromisoformat(r['observedAt'].replace('Z', '+00:00')), p.dt.timedelta(seconds=30))
                self.assertEqual(run.stderr, '')


class RefreshTests(unittest.TestCase):
    def source(self):
        source = object.__new__(p.Live)
        source.deadline = time.monotonic() + 10
        source.refresh_calls = source.refreshed = source.calls = 0
        return source

    def credentials(self, error=None):
        creds = SimpleNamespace(refresh_token='private', valid=False, token=None,
                                scopes=['https://www.googleapis.com/auth/calendar.readonly'],
                                granted_scopes=None)
        def refresh(request):
            if error:
                raise error
            creds.valid, creds.token = True, 'private'
        creds.refresh = refresh
        return creds

    def test_refresh_success_in_memory(self):
        source, creds = self.source(), self.credentials()
        source.refresh(creds)
        self.assertTrue(creds.valid)
        self.assertEqual(source.refreshed, 1)

    def test_refresh_expired_without_refresh_token(self):
        source, creds = self.source(), self.credentials()
        creds.refresh_token = None
        with self.assertRaises(p.ProbeError) as result:
            source.refresh(creds)
        self.assertEqual(result.exception.code, 'token_expired')

    def test_revoked_scope_and_network_diagnostics(self):
        for error, code in [(Exception('invalid_grant SECRET'), 'grant_revoked'),
                            (Exception('invalid_scope SECRET'), 'missing_scopes'),
                            (Exception('SECRET'), 'refresh_failed'),
                            (TimeoutError('SECRET'), 'deadline_exceeded'),
                            (p.urllib.error.URLError(TimeoutError()), 'deadline_exceeded')]:
            source = self.source()
            try:
                source.refresh(self.credentials(error))
            except Exception as caught:
                self.assertEqual(p.error_code(caught), code)
            else:
                self.fail('refresh unexpectedly succeeded')
            source.accounts, source.credentials = ['SECRET'], {}
            source.failures = {'SECRET': code}
            result = p.probe(source, NOW)
            self.assertEqual(result['code'], code)
            self.assertEqual(result['availability'], 'unknown')
            self.assertNotIn('SECRET', json.dumps(result))

    def test_no_scopes_or_insufficient_scopes(self):
        for scopes in [None, [], ['https://www.googleapis.com/auth/gmail.readonly'],
                       ['https://www.googleapis.com/auth/calendar.events.readonly']]:
            self.assertFalse(p.has_calendar_scopes(scopes))
        self.assertTrue(p.has_calendar_scopes(['https://www.googleapis.com/auth/calendar.readonly']))

    def test_initialization_never_upgrades_missing_scopes(self):
        import sys
        from unittest.mock import Mock
        loader = Mock(return_value=SimpleNamespace(scopes=None))
        modules = {'google_accounts': SimpleNamespace(list_accounts=lambda: ['SECRET'],
                    ACCOUNTS={'SECRET': 'private.json'}),
                   'google.oauth2.credentials': SimpleNamespace(Credentials=SimpleNamespace(
                       from_authorized_user_file=loader))}
        old_path = list(sys.path)
        try:
            with patch.dict(sys.modules, modules), patch.object(p.Live, 'refresh') as refresh:
                source = p.Live()
                refresh.assert_not_called()
                self.assertEqual(source.failures, {'SECRET': 'missing_scopes'})
                self.assertEqual(source.credentials, {})
                self.assertEqual(len(loader.call_args.args), 1)
                self.assertEqual(loader.call_args.kwargs, {})
        finally:
            sys.path[:] = old_path

    def test_initialization_refreshes_all_three_existing_accounts(self):
        import sys
        from unittest.mock import Mock
        accounts = ['private1', 'private2', 'private3']
        creds = [self.credentials() for _ in accounts]
        loader = Mock(side_effect=creds)
        modules = {'google_accounts': SimpleNamespace(list_accounts=lambda: accounts,
                    ACCOUNTS={name: name + '.json' for name in accounts}),
                   'google.oauth2.credentials': SimpleNamespace(Credentials=SimpleNamespace(
                       from_authorized_user_file=loader))}
        old_path = list(sys.path)
        try:
            with patch.dict(sys.modules, modules):
                source = p.Live()
                self.assertEqual(source.refreshed, 3)
                self.assertEqual(len(source.credentials), 3)
                self.assertEqual(source.failures, {})
        finally:
            sys.path[:] = old_path

    def test_granted_scope_loss(self):
        source, creds = self.source(), self.credentials()
        creds.granted_scopes = ['https://www.googleapis.com/auth/gmail.readonly']
        with self.assertRaises(p.ProbeError) as result:
            source.refresh(creds)
        self.assertEqual(result.exception.code, 'missing_scopes')

    def test_refresh_transport_bounds(self):
        source = self.source()
        for url, method in [('https://evil.invalid/token', 'POST'),
                            ('https://oauth2.googleapis.com/token', 'GET')]:
            with self.assertRaises(p.ProbeError):
                source.refresh_request(url, method)
        source.refresh_calls = p.MAX_ACCOUNTS
        with self.assertRaises(TimeoutError):
            source.refresh_request('https://oauth2.googleapis.com/token')
        source.refresh_calls = 0
        source.deadline = time.monotonic() - 1
        with self.assertRaises(TimeoutError):
            source.refresh_request('https://oauth2.googleapis.com/token')

    def test_refresh_transport_contract(self):
        source = self.source()
        from unittest.mock import MagicMock
        context = MagicMock()
        context.code, context.headers = 200, {}
        context.read.return_value = b'{"access_token":"private"}'
        with patch.object(p, 'opener') as opened:
            opened.return_value.open.return_value = context
            result = source.refresh_request('https://oauth2.googleapis.com/token', body=b'private')
            self.assertEqual(result.status, 200)
            self.assertLessEqual(opened.return_value.open.call_args.kwargs['timeout'], 2)
        self.assertEqual(source.refresh_calls, 1)

    def test_all_three_selected_partial_never_free(self):
        fixture = data()
        fixture['accounts'] *= 3
        source = Memory(fixture)
        self.assertEqual(p.probe(source, NOW)['coverage']['accountCount'], 3)
        fixture['accounts'][2] = {'calendars': 'error'}
        result = p.probe(Memory(fixture), NOW)
        self.assertEqual(result['source']['selectedAccountCount'], 3)
        self.assertEqual(result['coverage']['accountCount'], 2)
        self.assertEqual(result['availability'], 'unknown')

    def test_dst_all_day_duration(self):
        start = p.instant({'date': '2026-03-08'}, 'America/New_York')
        end = p.instant({'date': '2026-03-09'}, 'America/New_York')
        self.assertEqual((end - start).total_seconds(), 23 * 3600)


if __name__ == '__main__':
    unittest.main(verbosity=2)
