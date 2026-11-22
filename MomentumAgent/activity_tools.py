"""Bounded activity tools. Read tools never start collection or infer unproductivity.

Only explicit collection (`observe` or observation_agent's lifecycle tick) writes
its private local observation database.
No Apple Screen Time database, key contents, screenshots or full URLs are read.
"""
import argparse
import datetime as dt
import fcntl
import json
import math
import os
from pathlib import Path
import plistlib
import re
import sqlite3
import subprocess
import sys
import time
import uuid

BASE = Path(__file__).resolve().parent
STATE = Path.home() / 'Library/Application Support/Vaulty/Momentum/Activity'
LOG = Path.home() / 'Library/Application Support/Vaulty/productivity.json'
TOOLS = ('activity_now', 'browser_active_tab', 'activity_window', 'vaulty_productivity', 'interruption_context')
BROWSERS = ('com.google.Chrome', 'com.apple.Safari', 'com.brave.Browser', 'com.microsoft.edgemac')


def stamp():
    return dt.datetime.now(dt.timezone.utc).isoformat()


def integer(value, low, high):
    if isinstance(value, bool) or not isinstance(value, int) or not low <= value <= high:
        raise ValueError('Invalid bounded integer')
    return value


def run(command, timeout=5):
    result = subprocess.run(command, capture_output=True, timeout=timeout)
    if result.returncode or len(result.stdout) > 256 * 1024:
        raise RuntimeError('Observation unavailable; no activity inferred')
    return result.stdout


def console_state(data, uid):
    roots = data if isinstance(data, list) else [data]
    users = [u for root in roots if isinstance(root, dict) for u in root.get('IOConsoleUsers', [])
             if isinstance(u, dict) and u.get('kCGSSessionUserIDKey') == uid]
    if len(users) != 1:
        return {'status': 'unknown', 'onConsole': None, 'locked': None, 'source': 'IOConsoleUsers metadata'}
    user = users[0]
    locked = user.get('CGSSessionScreenIsLocked', user.get('IOConsoleSessionScreenIsLocked'))
    on_console = user.get('kCGSSessionOnConsoleKey')
    return {'status': 'observed' if isinstance(locked, bool) else 'partial',
            'onConsole': on_console if isinstance(on_console, bool) else None,
            'locked': locked if isinstance(locked, bool) else None,
            'source': 'IOConsoleUsers metadata; undocumented lock field, unknown when absent'}


def snapshot(browser=None):
    if sys.platform != 'darwin':
        raise RuntimeError('macOS required')
    command = [str(BASE / 'bin/momentum-activity')]
    if browser is not None:
        if browser not in BROWSERS:
            raise ValueError('Unsupported browser')
        command.append('--browser=' + browser)
    data = json.loads(run(command, timeout=4))
    try:
        fallback = console_state(plistlib.loads(run(['/usr/sbin/ioreg', '-n', 'Root', '-d1', '-a'], timeout=1)), os.getuid())
        native = data.get('console', {})
        data['console'] = native if isinstance(native, dict) and isinstance(native.get('locked'), bool) and isinstance(native.get('onConsole'), bool) else fallback
    except (OSError, RuntimeError, ValueError, plistlib.InvalidFileException):
        data['console'] = {'status': 'unknown', 'onConsole': None, 'locked': None, 'source': 'Console metadata unavailable'}
    data['focusClock'] = {'status': 'not_connected', 'reason': 'The live native clock is not exposed to this tool yet'}
    return data


def domain_bucket(domain):
    if not isinstance(domain, str):
        return None
    host = domain.lower().rstrip('.')
    for known in ('youtube.com', 'youtu.be', 'github.com', 'docs.google.com', 'calendar.google.com', 'linkedin.com'):
        if host == known or host.endswith('.' + known):
            return known
    return 'other-domain'


def open_store(state):
    state.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(state, 0o700)
    path = state / 'activity.sqlite'
    con = sqlite3.connect(path, timeout=1)
    os.chmod(path, 0o600)
    con.execute('CREATE TABLE IF NOT EXISTS samples (id INTEGER PRIMARY KEY, run_id TEXT, epoch REAL, mono REAL, interval REAL, app TEXT, domain TEXT, idle REAL, on_console INTEGER, locked INTEGER)')
    con.execute('CREATE INDEX IF NOT EXISTS sample_time ON samples(epoch)')
    return con


def record(con, data, run_id, interval, epoch=None, mono=None, commit=True):
    app = data.get('foreground', {}).get('bundleId')
    if not isinstance(app, str) or not re.fullmatch(r'[A-Za-z0-9_.-]{1,180}', app):
        app = None
    idle = data.get('input', {}).get('idleSeconds')
    if isinstance(idle, bool) or not isinstance(idle, (int, float)) or not math.isfinite(idle) or not 0 <= idle <= 31_536_000:
        idle = None
    console = data.get('console', {})
    flag = lambda key: int(console[key]) if isinstance(console.get(key), bool) else None
    con.execute('INSERT INTO samples(run_id,epoch,mono,interval,app,domain,idle,on_console,locked) VALUES(?,?,?,?,?,?,?,?,?)',
                (run_id, time.time() if epoch is None else epoch, time.monotonic() if mono is None else mono, interval,
                 app, domain_bucket(data.get('browser', {}).get('domain')) if data.get('browser', {}).get('matchesForeground') is not False else None, idle, flag('onConsole'), flag('locked')))
    # Numeric/coarse observations only; no source message bodies or full browser domains.
    con.execute('DELETE FROM samples WHERE epoch < ?', ((time.time() if epoch is None else epoch) - 7 * 86400,))
    if commit:
        con.commit()


def summarize(rows, start, end):
    totals, observed, gaps = {}, 0.0, 0.0
    previous = None
    for row in rows:
        if previous is not None:
            duration = row['epoch'] - previous['epoch']
            monotonic = row['mono'] - previous['mono']
            same_run = row['run_id'] == previous['run_id']
            valid = same_run and 0 < duration <= previous['interval'] * 2.5 and abs(duration-monotonic) < 1
            seconds = max(0, min(row['epoch'], end) - max(previous['epoch'], start))
            if valid:
                observed += seconds
                key = (previous['app'], previous['domain'])
                item = totals.setdefault(key, {'appBundleId': key[0], 'domainBucket': key[1], 'sampledSeconds': 0.0, 'recentInputSeconds': 0.0})
                item['sampledSeconds'] += seconds
                if previous['on_console'] == 1 and previous['locked'] == 0 and previous['idle'] is not None and previous['idle'] < 300:
                    item['recentInputSeconds'] += seconds
            else:
                gaps += seconds
        previous = row
    return {'estimatedObservedSeconds': round(observed, 2), 'interSampleGapSeconds': round(gaps, 2),
            'uncoveredSeconds': round(max(0, end-start-observed), 2), 'sampleCount': len(rows),
            'items': sorted(totals.values(), key=lambda x: x['sampledSeconds'], reverse=True)[:30],
            'warning': 'Sample-and-hold estimates since explicit collection began, not Apple Screen Time or proof of attention/productivity. Recent input does not prove unlocked or available. No time is counted across gaps, sleep/clock changes or collector restarts.'}


def window(minutes=30, state=STATE, now=None):
    integer(minutes, 1, 24 * 60)
    end = time.time() if now is None else now
    start = end - minutes * 60
    path = state / 'activity.sqlite'
    if not path.is_file():
        return {'status': 'not_collected', 'observedAt': stamp(), 'items': [], 'warning': 'No observation timeline exists. No inactivity inferred.'}
    con = sqlite3.connect(path.resolve().as_uri() + '?mode=ro', uri=True, timeout=1)
    con.row_factory = sqlite3.Row
    try:
        con.execute('PRAGMA query_only=ON')
        deadline = time.monotonic()+2
        con.set_progress_handler(lambda: int(time.monotonic()>deadline), 1000)
        rows = con.execute('SELECT * FROM samples WHERE epoch >= ? AND epoch <= ? ORDER BY epoch,id LIMIT 50000', (start-60, end)).fetchall()
        return {'status': 'observed', 'observedAt': stamp(), 'source': str(path), 'windowMinutes': minutes, **summarize(rows, start, end)}
    finally:
        con.close()


def productivity(days=7, path=LOG):
    integer(days, 1, 30)
    if not path.is_file():
        return {'status': 'unavailable', 'items': [], 'warning': 'Missing log is not inactivity.'}
    if path.stat().st_size > 1024 * 1024:
        raise ValueError('Log exceeds bound')
    raw = json.loads(path.read_text())
    if not isinstance(raw, dict) or not isinstance(raw.get('minutesByDay'), dict):
        raise ValueError('Invalid productivity log schema')
    data = raw['minutesByDay']
    today = dt.datetime.now().astimezone().date()
    items = []
    for offset in range(days):
        key = (today-dt.timedelta(days=offset)).isoformat()
        value = data.get(key)
        if isinstance(value, int) and not isinstance(value, bool) and 0 <= value <= 100_000:
            items.append({'date': key, 'allowlistedMinutes': value})
    return {'status': 'observed', 'observedAt': stamp(), 'source': str(path), 'items': items, 'windowDays': days,
            'lastRecordedDay': max((key for key, value in data.items() if re.fullmatch(r'\d{4}-\d{2}-\d{2}', key) and isinstance(value, int) and not isinstance(value, bool) and value >= 0), default=None),
            'warning': 'Existing daily allowlisted-app counts only. Not total screen time, YouTube duration, proof of output, or current tracking/clock state.'}


def interruption_context(data):
    holds = []
    console = data.get('console', {})
    if console.get('locked') is not False:
        holds.append('locked_or_lock_state_unknown')
    if console.get('onConsole') is not True:
        holds.append('away_or_console_state_unknown')
    if data.get('call', {}).get('status') != 'verified_free':
        holds.append('call_current' if data.get('call', {}).get('status') == 'active' else 'call_state_unknown')
    idle = data.get('input', {}).get('idleSeconds')
    if idle is None or idle >= 300:
        holds.append('away_or_input_idle_unknown')
    holds.extend(['calendar_availability_not_connected', 'live_focus_clock_not_connected', 'no_user_confirmed_distraction_rule'])
    return {'status': 'hold', 'mayInterrupt': False, 'reasons': holds, 'observedAt': stamp(),
            'warning': 'Conservative tool diagnostic, not an enabled notifier. Missing prompts are never evidence of distraction.'}


def invoke(request):
    if not isinstance(request, dict) or set(request) - {'tool', 'input'}:
        raise ValueError('Expected tool and input only')
    tool = request.get('tool')
    args = request.get('input', {})
    if tool not in TOOLS or not isinstance(args, dict):
        raise ValueError('Unsupported tool/input')
    allowed = {'activity_window': {'minutes'}, 'vaulty_productivity': {'days'}, 'browser_active_tab': {'browser'}}.get(tool, set())
    if set(args) - allowed:
        raise ValueError('Unsupported input field')
    if tool == 'activity_now':
        return snapshot()
    if tool == 'browser_active_tab':
        browser = args.get('browser', 'com.google.Chrome')
        if not isinstance(browser, str) or browser not in BROWSERS:
            raise ValueError('Unsupported browser')
        return snapshot(browser=browser)
    if tool == 'activity_window':
        return window(**args)
    if tool == 'vaulty_productivity':
        return productivity(**args)
    from tool_service import interruption
    return interruption(STATE)


def observe(seconds, interval, state=STATE):
    integer(seconds, 1, 300)
    integer(interval, 2, 60)
    state.mkdir(parents=True, exist_ok=True, mode=0o700)
    with open(state / 'collector.lock', 'a') as owner:
        os.chmod(state / 'collector.lock', 0o600)
        fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
        con = open_store(state)
        try:
            run_id = uuid.uuid4().hex
            stop = time.monotonic()+seconds
            count = 0
            while time.monotonic() <= stop:
                record(con, snapshot(), run_id, interval)
                count += 1
                remaining = stop-time.monotonic()
                if remaining <= interval:
                    break
                time.sleep(interval)
            return {'status': 'collected', 'samples': count, 'stateDirectory': str(state), 'notificationsSent': 0}
        finally:
            con.close()


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('mode', nargs='?', choices=['tool', 'observe'], default='tool')
    parser.add_argument('--seconds', type=int, default=20)
    parser.add_argument('--interval', type=int, default=5)
    options = parser.parse_args()
    try:
        value = observe(options.seconds, options.interval) if options.mode == 'observe' else invoke(json.load(sys.stdin))
        print(json.dumps({'ok': True, 'data': value}, allow_nan=False))
    except (ValueError, OSError, RuntimeError, sqlite3.Error, subprocess.TimeoutExpired, json.JSONDecodeError):
        print(json.dumps({'ok': False, 'error': 'Activity tool unavailable or invalid request. No productivity/availability inferred.'}))
        raise SystemExit(1)
