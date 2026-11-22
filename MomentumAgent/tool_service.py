#!/usr/bin/env python3
"""Vaulty's single bounded source boundary. Reads never start observation.

Only native `observe` explicitly records a sample and publishes native context.
Model tools cannot change rules, collect, launch apps or accept caller paths.
"""
import argparse
import datetime as dt
import fcntl
import json
import os
from pathlib import Path
import signal
import sqlite3
import subprocess
import sys
import time
import uuid

import activity_tools as activity
import observation_agent as monitor
import context as references

BASE = Path(__file__).resolve().parent
TOOLS = (*activity.TOOLS, 'read_context', 'calendar_context')
STATUSES = {'ready', 'partial', 'unavailable', 'empty', 'hold', 'verified'}


def clean(value, cap=240):
    return ' '.join(str(value or '').replace('\x00', '').split())[:cap]


def read_json(path, maximum=65536):
    if path.is_symlink() or path.stat().st_size > maximum:
        raise ValueError('Invalid state file')
    return json.loads(path.read_text())


def atomic_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(path.parent, 0o700)
    temporary = path.with_name('.' + path.name + '.' + uuid.uuid4().hex)
    try:
        fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, 'w') as stream:
            json.dump(value, stream, allow_nan=False)
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


def age(data):
    try:
        return time.time() - monitor.epoch(data['observedAt'])
    except (ValueError, KeyError, TypeError, OverflowError):
        return float('inf')


def native_context(state):
    try:
        data = read_json(state / 'native-state.json', 8192)
        monitor.validate(data['request'], time.time())
        if data.get('schemaVersion') == 1 and 0 <= age(data) <= 35:
            return data
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        pass
    return None


def read_calendar(state, refresh=False):
    state.mkdir(parents=True, exist_ok=True, mode=0o700)
    with open(state / 'calendar.lock', 'a') as owner:
        os.chmod(state / 'calendar.lock', 0o600)
        try:
            fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            try:
                cached = read_json(state / 'calendar.json')
                if 0 <= age(cached) <= 20 and ('validUntil' not in cached or time.time() < monitor.epoch(cached['validUntil'])):
                    return cached
            except (OSError, ValueError, KeyError, TypeError):
                pass
            return {'ok': False, 'observedAt': activity.stamp(), 'status': 'unavailable', 'availability': 'unknown',
                    'coverage': {'complete': False, 'accountCount': 0, 'calendarCount': 0},
                    'warning': 'A Calendar refresh is already in progress; no free time inferred.'}
        return _read_calendar_locked(state, refresh)


def _read_calendar_locked(state, refresh=False):
    try:
        cached = read_json(state / 'calendar.json')
        ttl = 20 if cached.get('status') == 'observed' else 120
        if not refresh and 0 <= age(cached) <= ttl:
            if 'validUntil' not in cached or time.time() < monitor.epoch(cached['validUntil']):
                return cached
    except (OSError, ValueError, KeyError, TypeError):
        pass
    try:
        # Networking is isolated from the no-network observation tick.
        result = subprocess.run(['/usr/bin/python3', str(BASE / 'calendar_probe.py')],
                                input=b'{}', capture_output=True, timeout=14)
        if result.returncode or len(result.stdout) > 65536:
            raise ValueError('Calendar helper unavailable')
        data = json.loads(result.stdout)
        if not isinstance(data, dict) or data.get('availability') not in ('unknown', 'free', 'busy') or not 0 <= age(data) <= 20:
            raise ValueError('Invalid calendar data')
    except (OSError, ValueError, subprocess.TimeoutExpired):
        data = {'ok': False, 'status': 'unavailable', 'availability': 'unknown', 'observedAt': activity.stamp(),
                'coverage': {'complete': False, 'accountCount': 0, 'calendarCount': 0},
                'warning': 'Calendar could not be read within its deadline. Availability remains unknown.'}
    atomic_json(state / 'calendar.json', data)
    return data


def snapshot(state, browser=None):
    return enrich_native(activity.snapshot(browser), state)


def enrich_native(value, state):
    native = native_context(state)
    if native:
        request = native['request']
        value['focusClock'] = {'status': 'observed', 'source': 'Vaulty native task clock',
                               'phase': request['focus']['phase'], 'observedAt': native['observedAt']}
        value['personalFocus'] = {'status': 'declared' if monitor.active_until(request, 'explicitFocusUntil', time.time()) else 'not_configured',
                                 'source': 'Explicit Vaulty user rule', 'until': request.get('explicitFocusUntil'),
                                 'intention': request['focus']['intention'], 'callFreeUntil': request.get('callFreeUntil')}
    return value


def interruption(state, event_id=None, data=None):
    now = time.time()
    native = native_context(state)
    reasons = []
    if native is None:
        reasons.append('native_context_missing_or_stale')
    else:
        data = data if data is not None else snapshot(state)
        calendar = monitor.read_calendar(state)
        reasons.extend(monitor.evidence_holds(native['request'], data, calendar, now))
        # Only an atomically issued live episode can authorize automatic delivery.
        try:
            path = state / 'activity.sqlite'
            con = sqlite3.connect(path.resolve().as_uri() + '?mode=ro', uri=True, timeout=0.5)
            try:
                con.execute('PRAGMA query_only=ON')
                row = con.execute('SELECT value FROM monitor_state WHERE id=1').fetchone()
                ledger = json.loads(row[0]) if row else {}
            finally:
                con.close()
            if (ledger.get('sourceMode') != 'live' or ledger.get('owner') != native['request']['observerId']
                    or not monitor.finite(ledger.get('lastEpoch')) or not 0 <= now-ledger['lastEpoch'] <= 35):
                reasons.append('live_observer_unverified')
            if event_id is None or ledger.get('pendingEvent') != event_id:
                reasons.append('no_authorized_episode')
            if not monitor.finite(ledger.get('lastEvent')) or not 0 <= now-ledger['lastEvent'] <= 90:
                reasons.append('episode_expired')
        except (OSError, ValueError, sqlite3.Error):
            reasons.append('live_observer_unavailable')
    reasons = list(dict.fromkeys(reasons))
    return {'status': 'hold' if reasons else 'verified', 'mayInterrupt': not reasons,
            'reasons': reasons, 'observedAt': activity.stamp(),
            'source': 'Shared deterministic Vaulty policy; no model override'}


def envelope(tool, value, status, summary, source, recovery=None, coverage=None):
    if status not in STATUSES:
        raise ValueError('Invalid source status')
    warning = value.get('warning') if isinstance(value, dict) else None
    return {'schemaVersion': 1, 'tool': tool, 'status': status, 'observedAt': value.get('observedAt', activity.stamp()),
            'source': source, 'summary': clean(summary, 320), 'coverage': coverage or {},
            'warnings': [clean(warning, 600)] if warning else [], 'recovery': recovery, 'data': value}


def tool(name, args=None, state=activity.STATE, event_id=None):
    args = {} if args is None else args
    schemas = {'browser_active_tab': {'browser'}, 'activity_window': {'minutes'},
               'vaulty_productivity': {'days'}, 'read_context': {'limit'}}
    if name not in TOOLS or not isinstance(args, dict) or set(args)-schemas.get(name, set()):
        raise ValueError('Unsupported tool input')
    if name in ('activity_now', 'browser_active_tab'):
        browser = args.get('browser') if name == 'browser_active_tab' else None
        if browser is not None and browser not in activity.BROWSERS:
            raise ValueError('Unsupported browser')
        value = snapshot(state, browser)
        fg, web = value.get('foreground', {}), value.get('browser', {})
        if name == 'activity_now':
            status = 'ready' if fg.get('status') == 'observed' else 'unavailable'
            summary = 'Foreground: ' + clean(fg.get('name') or fg.get('bundleId') or 'unknown', 100)
            summary += '; lock ' + ('locked' if value.get('console', {}).get('locked') is True else 'unlocked' if value.get('console', {}).get('locked') is False else 'unknown')
            summary += '; calls ' + clean(value.get('call', {}).get('status', 'unknown'), 40).replace('_', ' ')
            recovery = None if status == 'ready' else 'Check that Vaulty is running in your signed-in Mac session.'
        else:
            observed = web.get('status') in ('observed', 'observed_background_tab_not_attention')
            status = 'ready' if web.get('status') == 'observed' else 'partial' if observed or web.get('status') in ('not_foreground_browser', 'not_running', 'no_readable_browser_window', 'no_window', 'non_web_page') else 'unavailable'
            summary = clean(web.get('domain')) if observed else 'Browser: ' + clean(web.get('status'), 100).replace('_', ' ')
            recovery = 'Use a supported browser in the foreground. If access is denied, allow Vaulty in System Settings → Privacy & Security → Automation.' if not observed else None
        coverage = {key: value.get(key, {}).get('status', 'unknown') for key in ('foreground', 'browser', 'input', 'console', 'call', 'focusClock')}
        return envelope(name, value, status, summary, 'Live macOS metadata', recovery, coverage)
    if name == 'activity_window':
        value = activity.window(args.get('minutes', 30), state=state)
        observed = value.get('estimatedObservedSeconds', 0)
        status = 'empty' if not value.get('sampleCount') else 'ready' if observed else 'partial'
        summary = '{} samples; {} seconds observed; {} seconds uncovered.'.format(value.get('sampleCount', 0), observed, value.get('uncoveredSeconds', args.get('minutes', 30)*60))
        return envelope(name, value, status, summary, 'Private sampled activity timeline', 'Leave observation running to collect real samples; gaps are never backfilled.' if status != 'ready' else None,
                        {k: value[k] for k in ('sampleCount','uncoveredSeconds','estimatedObservedSeconds') if k in value})
    if name == 'vaulty_productivity':
        value = activity.productivity(args.get('days', 7))
        status = 'ready' if value.get('items') else 'empty' if value.get('status') == 'observed' else 'unavailable'
        summary = '{} recorded days in the last {}; allowlisted-app minutes, not total screen time.'.format(len(value.get('items', [])), args.get('days', 7))
        if not value.get('items') and value.get('lastRecordedDay'): summary += ' Last stored day: ' + value['lastRecordedDay'] + '.'
        return envelope(name, value, status, summary, 'Existing Vaulty productivity log',
                        'Keep Vaulty running; this historical log is separate from the observation timeline.' if status != 'ready' else None)
    if name == 'read_context':
        limit = activity.integer(args.get('limit', 6), 1, 8)
        value = references.collect(limit)
        count = len(value.get('candidates', []))
        has = any(value.get(key) for key in ('candidates','schedule','profileOverview','recentHistory'))
        status = 'ready' if has else 'empty'
        sources = value.get('sources', {})
        source_rows = list(sources.values()) if isinstance(sources, dict) else sources
        if any(s.get('status') in ('unavailable', 'error') for s in source_rows if isinstance(s, dict)):
            status = 'partial' if has else 'unavailable'
        return envelope(name, value, status, '{} source-listed actions, {} schedule references, {} relevant conversations. Completion is unverified.'.format(count, len(value.get('schedule', [])), len(value.get('recentHistory', []))),
                        'Scoped Life Doc and read-only Hermes history', 'Check Life Doc/iCloud availability and history access.' if status in ('unavailable','partial') else None)
    if name == 'calendar_context':
        value = read_calendar(state)
        ready = value.get('status') == 'observed' and value.get('coverage', {}).get('complete') is True
        status = 'ready' if ready else 'partial' if value.get('coverage', {}).get('calendarCount') else 'unavailable'
        return envelope(name, value, status, 'Calendar plan: ' + value.get('availability', 'unknown') + '; {} calendars checked.'.format(value.get('coverage', {}).get('calendarCount', 0)),
                        'Read-only Google Calendar availability', value.get('recovery') or ('Restore existing Google Calendar read access; no new login is opened automatically.' if not ready else None), value.get('coverage'))
    value = interruption(state, event_id)
    summary = 'Ready for the authorized episode.' if value['mayInterrupt'] else 'Staying quiet: ' + ', '.join(x.replace('_', ' ') for x in value['reasons'][:3])
    return envelope(name, value, value['status'], summary, value['source'], 'Review source coverage and personal-focus rules in Momentum.' if not value['mayInterrupt'] else None)


def diagnostics(state):
    read_calendar(state, refresh=True)
    values = []
    for name in TOOLS:
        try:
            item = tool(name, state=state)
        except (OSError, ValueError, TypeError, KeyError, AttributeError, RuntimeError, sqlite3.Error, subprocess.TimeoutExpired):
            item = envelope(name, {}, 'unavailable', 'Source could not be read; no conclusion inferred.', 'Vaulty tool service', 'Check permissions/source availability and refresh.')
        values.append({k: v for k, v in item.items() if k not in ('data', 'coverage')})
    return {'ok': True, 'schemaVersion': 1, 'observedAt': activity.stamp(), 'tools': values}


def observe(request, state):
    monitor.validate(request, time.time())
    # Native operation explicitly owns observation and control-state publication.
    read_calendar(state)
    # Native control state has one writer (the GUI). A cancelled old helper
    # must never overwrite a newer pause/rule revocation.
    value = monitor.tick(request, state_dir=state)
    if isinstance(value.get('snapshot'), dict): enrich_native(value['snapshot'], state)
    return value


def invoke(request, state=activity.STATE):
    if not isinstance(request, dict):
        raise ValueError('Invalid request')
    mode = request.get('mode')
    if mode == 'observe' and set(request) == {'mode', 'request'}:
        return observe(request['request'], state)
    if mode == 'diagnostics' and set(request) == {'mode'}:
        return diagnostics(state)
    if mode == 'tool' and not set(request)-{'mode','tool','input','eventId'}:
        event = request.get('eventId')
        if event is not None:
            uuid.UUID(event)
        return {'ok': True, **tool(request.get('tool'), request.get('input', {}), state, event)}
    raise ValueError('Unsupported request')


def main():
    def expired(*_):
        raise TimeoutError('Tool service deadline')
    signal.signal(signal.SIGALRM, expired)
    signal.setitimer(signal.ITIMER_REAL, 24)
    parser = argparse.ArgumentParser()
    parser.add_argument('--state-dir', type=Path, default=activity.STATE)
    options = parser.parse_args()
    try:
        raw = sys.stdin.buffer.read(8193)
        if len(raw) > 8192:
            raise ValueError('Request exceeds bound')
        value = invoke(json.loads(raw), options.state_dir)
        if len(json.dumps(value)) > 128*1024:
            raise ValueError('Output exceeds bound')
    except (OSError, ValueError, TypeError, KeyError, AttributeError, RuntimeError, sqlite3.Error, subprocess.TimeoutExpired):
        value = {'ok': False, 'status': 'unavailable', 'error': 'Source unavailable or invalid request; no activity or availability inferred.', 'observedAt': activity.stamp()}
    print(json.dumps(value, allow_nan=False))


if __name__ == '__main__':
    main()
