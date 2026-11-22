#!/usr/bin/env python3
"""Read-only Google Calendar plan availability, never attendance inference.

Default source selection: every existing account exposed by google_accounts.list_accounts,
and ALL owner-role calendars (including hidden/unselected calendars). Shared reader/writer
calendars are deliberately excluded. Existing OAuth grants may refresh IN MEMORY with
only stored scopes; no login, scope upgrades, credential writes, discovery or event writes.
stdin accepts only an optional empty JSON object. --fixture-root is CLI-only, reading
probe.json {now, accounts:[{calendars:<CalendarList response>, events:{id:response}}]}.
Counts describe successful CalendarList/event-list reads, not token-file presence.
Pagination, malformed data, caps and failures prohibit free. CLI supervisor: 12-second
hard cap (stdin retains 7s), 11.5s child wait, 10.5s worker budget. Callers must allow
12s plus launch overhead. At most 3 refresh POSTs, 13 GETs, 10 calendars, 3 accounts,
250 events/page. A remaining page marks partial coverage; it never implies free.
"""
import argparse
import datetime as dt
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from zoneinfo import ZoneInfo

UTC = dt.timezone.utc
HERMES_PYTHON = Path.home() / '.hermes/hermes-agent/venv/bin/python'
HELPER_DIR = Path.home() / '.hermes/google'
MAX_CALLS, MAX_CALENDARS, MAX_ACCOUNTS, MAX_CURRENT = 13, 10, 3, 64


def iso(value):
    return value.astimezone(UTC).isoformat().replace('+00:00', 'Z')


def empty(now=None, warning='Calendar probe unavailable.'):
    return {'ok': False, 'observedAt': iso(now or dt.datetime.now(UTC)),
            'status': 'unavailable', 'availability': 'unknown', 'currentEvents': [],
            'coverage': {'accountCount': 0, 'calendarCount': 0, 'complete': False},
            'warning': warning, 'code': 'unavailable',
            'recovery': 'Retry the read-only probe; no login attempted.',
            'source': {'provider': 'google_calendar', 'selection': 'all_existing_accounts_owner_calendars',
                       'selectedAccountCount': 0, 'refreshedAccountCount': 0, 'issues': []}}


def opener():
    # Both bearer GETs and credential refresh POSTs prohibit redirects.
    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, *args, **kwargs):
            return None
    return urllib.request.build_opener(NoRedirect)


def instant(part, calendar_zone):
    if not isinstance(part, dict):
        raise ValueError('invalid event time')
    if 'date' in part:
        value = dt.datetime.combine(dt.date.fromisoformat(part['date']), dt.time())
        zone = ZoneInfo(calendar_zone)
    else:
        value = dt.datetime.fromisoformat(part['dateTime'].replace('Z', '+00:00'))
        if value.tzinfo is not None:
            return value.astimezone(UTC)
        zone = ZoneInfo(part.get('timeZone') or calendar_zone)
    # Do not guess for ambiguous or nonexistent local times.
    a, b = value.replace(tzinfo=zone, fold=0), value.replace(tzinfo=zone, fold=1)
    if a.utcoffset() != b.utcoffset() or a.astimezone(UTC).astimezone(zone).replace(tzinfo=None) != value:
        raise ValueError('ambiguous event time')
    return a.astimezone(UTC)


class ProbeError(PermissionError):
    def __init__(self, code):
        self.code = code
        super().__init__(code)


def error_code(error):
    if isinstance(error, ProbeError):
        return error.code
    if isinstance(error, TimeoutError) or (isinstance(error, urllib.error.URLError)
                                         and isinstance(error.reason, TimeoutError)):
        return 'deadline_exceeded'
    if isinstance(error, PermissionError):
        return 'access_denied'
    return 'invalid_or_inaccessible_data'


RECOVERY = {
    'grant_revoked': 'User action required: restore the existing Google grant outside this tool.',
    'missing_scopes': 'Existing grant lacks Calendar read scopes; no scope upgrade attempted.',
    'token_expired': 'Existing token cannot refresh; credential manager action required.',
    'refresh_failed': 'Retry later; existing-token refresh failed without credential changes.',
    'token_rejected': 'Google rejected the token; check the existing grant outside this tool.',
    'deadline_exceeded': 'Retry later; bounded Calendar request timed out.',
}


def has_calendar_scopes(scopes):
    prefix = 'https://www.googleapis.com/auth/'
    values = {s.removeprefix(prefix) for s in (scopes or [])}
    return bool(values & {'calendar', 'calendar.readonly'}) or bool(
        values & {'calendar.calendarlist', 'calendar.calendarlist.readonly'} and
        values & {'calendar.events', 'calendar.events.readonly', 'calendar.events.owned',
                  'calendar.events.owned.readonly'})


class Live:
    def __init__(self):
        # Use only the helper's account mapping; its credential loader persists and
        # falls back to broader default scopes, so it is deliberately NOT invoked.
        self.deadline = time.monotonic() + 10.5
        self.calls = 0
        self.refresh_calls = 0
        self.refreshed = 0
        self.failures = {}
        sys.path.insert(0, str(HELPER_DIR))
        from google_accounts import list_accounts, ACCOUNTS
        from google.oauth2.credentials import Credentials
        self.accounts = list_accounts()
        self.credentials = {}
        for name in self.accounts[:MAX_ACCOUNTS]:
            try:
                creds = Credentials.from_authorized_user_file(str(HELPER_DIR / ACCOUNTS[name]))
                if not has_calendar_scopes(creds.scopes):
                    raise ProbeError('missing_scopes')
                if not creds.valid or not creds.token:
                    self.refresh(creds)
                self.credentials[name] = creds
            except Exception as error:
                self.failures[name] = error_code(error)

    def refresh(self, creds):
        if not creds.refresh_token:
            raise ProbeError('token_expired')
        # google-auth uses exactly credentials.scopes loaded from the stored grant.
        # No requests Session, persistence, discovery, login or new consent flow.
        try:
            creds.refresh(self.refresh_request)
        except ProbeError:
            raise
        except TimeoutError:
            raise
        except Exception as error:
            if error_code(error) == 'deadline_exceeded':
                raise TimeoutError() from None
            # Inspect provider error privately; never emit its message/token/account.
            text = str(error).lower()
            if 'invalid_grant' in text or 'revoked' in text:
                raise ProbeError('grant_revoked') from None
            if 'invalid_scope' in text:
                raise ProbeError('missing_scopes') from None
            raise ProbeError('refresh_failed') from None
        if not creds.valid or not creds.token:
            raise ProbeError('refresh_failed')
        if not has_calendar_scopes(creds.granted_scopes or creds.scopes):
            raise ProbeError('missing_scopes')
        self.refreshed += 1

    def refresh_request(self, url, method='POST', body=None, headers=None, **kwargs):
        # Google auth transport interface, strict host/path and shared deadline.
        if url not in ('https://oauth2.googleapis.com/token',
                       'https://accounts.google.com/o/oauth2/token') or method != 'POST':
            raise ProbeError('refresh_failed')
        remaining = self.deadline - time.monotonic()
        if remaining <= 0 or self.refresh_calls >= MAX_ACCOUNTS:
            raise TimeoutError()
        self.refresh_calls += 1
        request = urllib.request.Request(url, data=body, headers=headers or {}, method='POST')
        try:
            response = opener().open(request, timeout=min(2.0, remaining))
        except urllib.error.HTTPError as error:
            response = error
        with response:
            raw = response.read(65537)
            if len(raw) > 65536:
                raise ProbeError('refresh_failed')
            # Minimal google.auth.transport.Response contract.
            return type('TokenResponse', (), {'status': response.code, 'data': raw,
                                              'headers': response.headers})()

    def get(self, account, resource, params):
        remaining = self.deadline - time.monotonic()
        if remaining <= 0 or self.calls >= MAX_CALLS:
            raise TimeoutError()
        creds = self.credentials.get(account)
        if creds is None:
            raise ProbeError(getattr(self, 'failures', {}).get(account, 'access_denied'))
        self.calls += 1
        url = 'https://www.googleapis.com/calendar/v3/' + resource + '?' + urllib.parse.urlencode(params)
        req = urllib.request.Request(url, headers={'Authorization': 'Bearer ' + creds.token})
        try:
            with opener().open(req, timeout=min(1.5, remaining)) as response:
                raw = response.read(1024 * 1024 + 1)
        except urllib.error.HTTPError as error:
            raise ProbeError('token_rejected' if error.code == 401 else 'access_denied') from None
        if len(raw) > 1024 * 1024:
            raise ValueError('oversize response')
        return json.loads(raw)

    def calendars(self, account):
        return self.get(account, 'users/me/calendarList', {
            'maxResults': 250, 'showHidden': 'true',
            'fields': 'nextPageToken,items(id,accessRole,timeZone,deleted)'})

    def events(self, account, calendar, now):
        return self.get(account, 'calendars/' + urllib.parse.quote(calendar['id'], safe='') + '/events', {
            'timeMin': iso(now - dt.timedelta(hours=1)),
            'timeMax': iso(now + dt.timedelta(hours=1)), 'timeZone': 'UTC',
            'singleEvents': 'true', 'showDeleted': 'false', 'maxResults': 250,
            'fields': 'nextPageToken,timeZone,items(start,end,status,transparency)'})


class Fixture:
    def __init__(self, root):
        path = Path(root) / 'probe.json'
        if path.stat().st_size > 1024 * 1024:
            raise ValueError('oversize fixture')
        self.data = json.loads(path.read_text())
        self.accounts = list(range(len(self.data['accounts'])))

    def calendars(self, account):
        result = self.data['accounts'][account]['calendars']
        if result == 'error':
            raise PermissionError()
        return result

    def events(self, account, calendar, now):
        result = self.data['accounts'][account]['events'][calendar['id']]
        if result == 'error':
            raise PermissionError()
        return result


def probe(source, now):
    result = empty(now)
    coverage = result['coverage']
    issues = set()
    result['source']['selectedAccountCount'] = len(source.accounts)
    result['source']['refreshedAccountCount'] = getattr(source, 'refreshed', 0)
    complete = bool(source.accounts) and len(source.accounts) <= MAX_ACCOUNTS
    if not complete:
        issues.add('selection_incomplete')
    selected_count = 0
    current = set()
    valid_until = now + dt.timedelta(seconds=30)
    for account in source.accounts[:MAX_ACCOUNTS]:
        try:
            page = source.calendars(account)
            calendars = page.get('items', [])
            if not isinstance(calendars, list) or len(calendars) > 250:
                raise ValueError()
            coverage['accountCount'] += 1
            if page.get('nextPageToken'):
                complete = False
                issues.add('page_cap')
            for cal in calendars:
                if cal.get('deleted') or cal.get('accessRole') != 'owner':
                    continue
                selected_count += 1
                if selected_count > MAX_CALENDARS:
                    complete = False
                    issues.add('calendar_cap')
                    continue
                try:
                    events = source.events(account, cal, now)
                    items = events.get('items', [])
                    if not isinstance(items, list) or len(items) > 250:
                        raise ValueError()
                    coverage['calendarCount'] += 1
                    if events.get('nextPageToken'):
                        complete = False
                        issues.add('page_cap')
                    for event in items:
                        if event.get('status') == 'cancelled' or event.get('transparency') == 'transparent':
                            continue
                        zone = cal.get('timeZone')
                        start, end = instant(event.get('start'), zone), instant(event.get('end'), zone)
                        all_day = 'date' in event['start']
                        if all_day != ('date' in event['end']) or end <= start:
                            raise ValueError()
                        for boundary in (start, end):
                            if now < boundary < valid_until:
                                valid_until = boundary
                        if start <= now < end:
                            current.add((iso(start), iso(end), all_day))
                except Exception as error:
                    complete = False
                    issues.add(error_code(error))
        except Exception as error:
            complete = False
            issues.add(error_code(error))
    if not selected_count or len(current) > MAX_CURRENT:
        complete = False
        issues.add('no_owner_calendars' if not selected_count else 'event_cap')
    result['currentEvents'] = [{'startsAt': s, 'endsAt': e, 'allDay': a, 'source': 'calendar'}
                               for s, e, a in sorted(current)[:MAX_CURRENT]]
    coverage['complete'] = complete
    result['validUntil'] = iso(valid_until)
    if complete:
        result.update(ok=True, status='observed', availability='busy' if current else 'free',
                      code='observed', recovery=None,
                      warning='Calendar plans only; not proof of attendance or work hours.')
    else:
        priority = ['grant_revoked', 'missing_scopes', 'token_expired', 'token_rejected',
                    'deadline_exceeded', 'refresh_failed']
        result['code'] = next((code for code in priority if code in issues), 'coverage_incomplete')
        result['recovery'] = RECOVERY.get(result['code'],
                                        'Retry or check selected owner calendars; partial coverage is not free.')
        result['warning'] = 'Calendar coverage incomplete; availability unknown. ' + result['recovery']
    result['source']['issues'] = sorted(issues)
    return result


def alarm_handler(signum, frame):
    raise TimeoutError()


def main():
    # POSIX deadline also bounds blocked stdin and response reads. SIGALRM only exits
    # the outer supervisor, whose finally block kills/reaps its child.
    signal.signal(signal.SIGALRM, alarm_handler)
    started = time.monotonic()
    signal.setitimer(signal.ITIMER_REAL, 7.0)
    child = None
    try:
        parser = argparse.ArgumentParser(add_help=False)
        parser.add_argument('--fixture-root')
        parser.add_argument('--worker', action='store_true')
        args, extras = parser.parse_known_args()
        raw = sys.stdin.buffer.read(4097)
        request = json.loads(raw) if raw.strip() else {}
        if extras or len(raw) > 4096 or not isinstance(request, dict) or request:
            raise ValueError()
        signal.setitimer(signal.ITIMER_REAL, max(0.001, 12.0 - (time.monotonic() - started)))
        if args.fixture_root:
            source = Fixture(args.fixture_root)
            now = dt.datetime.fromisoformat(source.data['now'].replace('Z', '+00:00'))
            if now.tzinfo is None:
                raise ValueError()
            result = probe(source, now.astimezone(UTC))
        elif args.worker:
            result = probe(Live(), dt.datetime.now(UTC))
        else:
            if not HERMES_PYTHON.is_file():
                raise FileNotFoundError()
            env = dict(os.environ, PYTHONDONTWRITEBYTECODE='1')
            # No inherited PYTHONPATH/HOME redirection to alternate helper stores.
            env.pop('PYTHONPATH', None)
            child = subprocess.Popen([str(HERMES_PYTHON), '-I', '-B', str(Path(__file__).resolve()), '--worker'],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env)
            output, _ = child.communicate(b'{}', timeout=11.5)
            if child.returncode or len(output) > 32768:
                raise ValueError()
            result = json.loads(output)
    except (TimeoutError, subprocess.TimeoutExpired):
        result = empty(warning='Calendar probe deadline exceeded; availability unknown.')
        result.update(code='deadline_exceeded', recovery=RECOVERY['deadline_exceeded'])
    except Exception:
        result = empty(warning='Calendar probe unavailable or invalid request; no login attempted.')
    finally:
        if child is not None and child.poll() is None:
            child.kill()
            child.communicate()
        signal.setitimer(signal.ITIMER_REAL, 0)
    print(json.dumps(result, separators=(',', ':')))


if __name__ == '__main__':
    main()
