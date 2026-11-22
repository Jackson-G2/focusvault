"""One lifecycle-owned observation tick. No daemon, model, network or notifications.

stdin: observerId UUID, focus {phase,intention}, paused bool; optional explicitFocusUntil,
allowPersonalNudges, youtubeIsDistraction, callFreeUntil, feedback {eventId,status}.
Fixture root explicitly selects snapshot.json + clock.json (epoch,mono), optional
calendar.json. Fixture evidence is labelled, never silently used by a live caller.
"""
import argparse
import datetime as dt
import fcntl
import hashlib
import json
import math
import os
import signal
from pathlib import Path
import sqlite3
import subprocess
import sys
import time
import uuid

import activity_tools as activity

INTERVAL = 15
MAX_GAP = 40
PERSISTENCE = 120
COOLDOWN = 1800
MAX_INPUT = 8192


def iso(epoch):
    return dt.datetime.fromtimestamp(epoch, dt.timezone.utc).isoformat()


def epoch(value):
    if not isinstance(value, str) or len(value) > 40:
        raise ValueError('Invalid timestamp')
    parsed = dt.datetime.fromisoformat(value.replace('Z', '+00:00'))
    if parsed.tzinfo is None:
        raise ValueError('Timestamp requires timezone')
    return parsed.timestamp()


def finite(value):
    return not isinstance(value, bool) and isinstance(value, (int, float)) and math.isfinite(value)


def validate(request, now):
    allowed = {'observerId', 'focus', 'paused', 'explicitFocusUntil', 'allowPersonalNudges',
               'youtubeIsDistraction', 'callFreeUntil', 'feedback'}
    if not isinstance(request, dict) or set(request) - allowed:
        raise ValueError('Unsupported request')
    observer = request.get('observerId')
    if not isinstance(observer, str) or str(uuid.UUID(observer)) != observer.lower():
        raise ValueError('observerId must be canonical UUID')
    focus = request.get('focus')
    if not isinstance(focus, dict) or set(focus) != {'phase', 'intention'}:
        raise ValueError('Invalid focus')
    if focus['phase'] not in ('ready', 'active', 'paused', 'completed'):
        raise ValueError('Invalid phase')
    if not isinstance(focus['intention'], str) or len(focus['intention']) > 100:
        raise ValueError('Intention exceeds bound')
    if type(request.get('paused')) is not bool:
        raise ValueError('paused must be bool')
    for key in ('allowPersonalNudges', 'youtubeIsDistraction'):
        if key in request and type(request[key]) is not bool:
            raise ValueError('Consent must be bool')
    for key in ('explicitFocusUntil', 'callFreeUntil'):
        # Expired consent becomes a policy hold, not a reason to stop collecting.
        if key in request and epoch(request[key]) > now + 4 * 3600:
            raise ValueError('Explicit interval exceeds four hours')
    feedback = request.get('feedback')
    if feedback is not None:
        if not isinstance(feedback, dict) or set(feedback) != {'eventId', 'status'}:
            raise ValueError('Invalid feedback')
        uuid.UUID(feedback['eventId'])
        if feedback['status'] not in ('ignored', 'acknowledged', 'dismissed'):
            raise ValueError('Invalid feedback status')
    return request


def read_json(path, maximum=65536):
    if path.stat().st_size > maximum:
        raise ValueError('Fixture exceeds bound')
    return json.loads(path.read_text())


def read_calendar(root):
    """Consume a fresh local calendar.json cache; never run a networking probe.

    Accept calendar_probe.py's complete observed free/busy envelope, or v1
    explicit availability flags. Missing/incompatible output is not free.
    Parent may atomically publish an independently collected probe result here.
    """
    try:
        return read_json(root / 'calendar.json')
    except (OSError, ValueError):
        return {'status': 'unavailable'}


def calendar_availability(data, now):
    try:
        age = now - epoch(data['observedAt'])
        value = data['availability']
        if (data.get('ok') is True and data.get('status') == 'observed' and 0 <= age <= 30
                and data.get('coverage', {}).get('complete') is True and value in ('free', 'busy')
                and ('validUntil' not in data or now < epoch(data['validUntil']))):
            return {'meeting': value == 'busy', 'rest': False, 'protectedWork': False, 'personalFocus': False}
        if data.get('schemaVersion') == 1 and data.get('status') == 'observed' and 0 <= age <= 30:
            if isinstance(value, dict) and all(type(value.get(k)) is bool for k in ('meeting', 'rest', 'protectedWork', 'personalFocus')):
                return value
    except (KeyError, TypeError, ValueError, OverflowError, AttributeError):
        pass
    return None


def active_until(request, key, now):
    try:
        return now < epoch(request[key]) <= now + 4 * 3600
    except (KeyError, ValueError, TypeError, OverflowError):
        return False


def evidence_holds(request, data, calendar, now):
    """Pure safety gates; absences, app names and missing prompts prove nothing."""
    holds = []
    # Explicit personal focus may run without engaging the blocking task clock.
    # A paused/completed clock still holds; a ready clock is not fabricated as active.
    personal_ready = request['focus']['phase'] == 'ready' and active_until(request, 'explicitFocusUntil', now)
    if request['paused'] or (request['focus']['phase'] != 'active' and not personal_ready):
        holds.append('paused_or_focus_not_active')
    if not request['focus']['intention'].strip():
        holds.append('focus_intention_missing')
    try:
        age = now - epoch(data['observedAt'])
        if not 0 <= age <= 10:
            holds.append('observation_stale_or_future')
    except (KeyError, TypeError, ValueError, OverflowError):
        holds.append('observation_time_unknown')
    console = data.get('console', {})
    if console.get('locked') is not False:
        holds.append('locked_or_lock_unknown')
    if console.get('onConsole') is not True:
        holds.append('away_or_console_unknown')
    idle = data.get('input', {}).get('idleSeconds')
    if data.get('input', {}).get('status') != 'observed' or not finite(idle) or not 0 <= idle < 120:
        holds.append('input_idle_or_unknown')
    call = data.get('call', {})
    if call.get('status') == 'active':
        holds.append('call_active')
    elif call.get('status') != 'verified_free':
        # This is explicit user self-report, never supplied by the collector.
        if not active_until(request, 'callFreeUntil', now):
            holds.append('call_state_unknown')
    else:
        try:
            if not 0 <= now - epoch(call['observedAt']) <= 15:
                holds.append('call_evidence_stale')
        except (KeyError, ValueError, TypeError):
            holds.append('call_evidence_unknown')
    availability = calendar_availability(calendar, now)
    if availability is None:
        holds.append('calendar_unavailable')
    elif availability['meeting'] or availability['rest'] or availability['protectedWork']:
        holds.append('meeting_rest_or_protected_work')
    # Local 9–5 is a protected floor, not a claim about the user's real schedule.
    local = dt.datetime.fromtimestamp(now).astimezone()
    if 9 <= local.hour < 17:
        holds.append('protected_09_17')
    if not active_until(request, 'explicitFocusUntil', now) and not (availability and availability['personalFocus']):
        holds.append('personal_focus_interval_unconfirmed')
    if request.get('allowPersonalNudges') is not True or request.get('youtubeIsDistraction') is not True:
        holds.append('user_distraction_rule_unconfirmed')
    browser = data.get('browser', {})
    if not (browser.get('status') == 'observed' and browser.get('matchesForeground') is True
            and browser.get('bundleId') in activity.BROWSERS
            and browser.get('bundleId') == data.get('foreground', {}).get('bundleId')
            and data.get('foreground', {}).get('status') == 'observed'
            and activity.domain_bucket(browser.get('domain')) in ('youtube.com', 'youtu.be')):
        holds.append('no_verified_foreground_rule_match')
    return holds


def policy(request, data, calendar, state, now, mono):
    """Deterministic transition; returns decision, state, holds. No delivery side effects."""
    state = dict(state)
    holds = evidence_holds(request, data, calendar, now)
    previous = state.get('lastEpoch')
    continuous = (finite(previous) and finite(state.get('lastMono'))
                  and state.get('owner') == request['observerId']
                  and 0 < now - previous <= MAX_GAP
                  and abs((now - previous) - (mono - state['lastMono'])) < 1)
    if not continuous:
        holds.append('observation_start_or_gap')
    focus_key = hashlib.sha256(request['focus']['intention'].encode()).hexdigest()
    if state.get('focusKey') != focus_key:
        state.pop('eligibleSince', None)
    state['focusKey'] = focus_key
    state.update(owner=request['observerId'], lastEpoch=now, lastMono=mono)
    feedback = request.get('feedback')
    if feedback and feedback['eventId'] == state.get('pendingEvent'):
        if feedback['status'] in ('ignored', 'dismissed'):
            state['ignored'] = min(3, state.get('ignored', 0) + 1)
        state.pop('pendingEvent', None)
    # Unanswered proposals only reduce contact; never trigger escalation.
    if state.get('pendingEvent') and now - state.get('lastEvent', now) >= COOLDOWN:
        state['ignored'] = min(3, state.get('ignored', 0) + 1)
        state.pop('pendingEvent', None)
    if state.get('ignored', 0) >= 3:
        holds.append('contact_disabled_after_ignored_events')
    if state.get('lastEvent') is not None and now - state['lastEvent'] < COOLDOWN * (2 ** state.get('ignored', 0)):
        holds.append('cooldown')
    browser = data.get('browser', {})
    # Only a successful, fresh foreground observation can establish episode exit.
    try:
        fresh = 0 <= now - epoch(data['observedAt']) <= 10
    except (KeyError, TypeError, ValueError):
        fresh = False
    if fresh and data.get('foreground', {}).get('status') == 'observed':
        bundle = data['foreground'].get('bundleId')
        non_browser = isinstance(bundle, str) and bool(bundle) and bundle not in activity.BROWSERS
        readable_other = (browser.get('status') == 'observed' and browser.get('matchesForeground') is True
                          and activity.domain_bucket(browser.get('domain')) not in (None, 'youtube.com', 'youtu.be'))
        if non_browser or readable_other:
            state.pop('emittedEpisode', None)
    if state.get('emittedEpisode'):
        holds.append('episode_already_contacted')
    if holds:
        state.pop('eligibleSince', None)
        return {'mayInitiate': False, 'reason': holds[0], 'eventId': None}, state, holds
    since = state.setdefault('eligibleSince', now)
    if now - since < PERSISTENCE:
        holds.append('distraction_persistence_pending')
        return {'mayInitiate': False, 'reason': holds[0], 'eventId': None}, state, holds
    event = str(uuid.uuid4())
    state.update(lastEvent=now, pendingEvent=event, emittedEpisode=event)
    state.pop('eligibleSince', None)
    return {'mayInitiate': True, 'reason': 'persistent_user_confirmed_distraction', 'eventId': event}, state, []


def coverage(data, calendar, now, holds, fixture=False):
    result = [{'name': name, 'status': str(data.get(name, {}).get('status', 'unknown'))[:80]}
              for name in ('foreground', 'input', 'browser', 'call', 'console')]
    result.append({'name': 'calendar', 'status': 'verified' if calendar_availability(calendar, now) else 'unavailable'})
    result.append({'name': 'source', 'status': 'fixture_not_live' if fixture else 'live'})
    result.extend({'name': 'hold', 'status': reason} for reason in holds)
    return result


def tick(request, state_dir=activity.STATE, fixture_root=None):
    now, mono = time.time(), time.monotonic()
    if fixture_root is not None:
        clock = read_json(fixture_root / 'clock.json')
        now, mono = clock['epoch'], clock['mono']
        if not finite(now) or not finite(mono) or mono < 0:
            raise ValueError('Invalid fixture clock')
    validate(request, now)
    state_dir = Path(state_dir)
    if fixture_root is not None and state_dir.resolve() == activity.STATE.resolve():
        raise ValueError('Fixtures require an isolated state directory')
    state_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(state_dir, 0o700)
    # Exactly the same lock as the standalone observer. Kernel releases it on death.
    with open(state_dir / 'collector.lock', 'a') as owner:
        os.chmod(state_dir / 'collector.lock', 0o600)
        fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
        con = activity.open_store(state_dir)
        try:
            con.execute('CREATE TABLE IF NOT EXISTS monitor_state (id INTEGER PRIMARY KEY CHECK(id=1), value TEXT NOT NULL)')
            row = con.execute('SELECT value FROM monitor_state WHERE id=1').fetchone()
            state = json.loads(row[0]) if row else {}
            source_mode = 'fixture' if fixture_root is not None else 'live'
            if fixture_root is not None and row is None and con.execute('SELECT 1 FROM samples LIMIT 1').fetchone():
                raise ValueError('Fixtures require an empty or fixture-only store')
            if state.get('sourceMode', source_mode) != source_mode:
                raise ValueError('Live and fixture stores cannot be mixed')
            state['sourceMode'] = source_mode
            if (state.get('owner') != request['observerId'] and finite(state.get('lastEpoch'))
                    and 0 <= now - state['lastEpoch'] <= MAX_GAP):
                raise RuntimeError('Another observer owns the active lease')
            data = read_json(fixture_root / 'snapshot.json') if fixture_root is not None else activity.snapshot()
            if not isinstance(data, dict):
                raise ValueError('Invalid observation')
            calendar = read_calendar(fixture_root if fixture_root is not None else state_dir)
            if fixture_root is None:
                now, mono = time.time(), time.monotonic()
            decision, state, holds = policy(request, data, calendar, state, now, mono)
            # Rejected source times are not inserted as real samples. Gaps are stored
            # honestly; the shared sample-and-hold summarizer does not bridge them.
            if not any(reason in holds for reason in ('observation_stale_or_future', 'observation_time_unknown')):
                activity.record(con, data, request['observerId'], INTERVAL, epoch=now, mono=mono, commit=False)
            con.execute('INSERT OR REPLACE INTO monitor_state(id,value) VALUES(1,?)', (json.dumps(state, allow_nan=False),))
            con.commit()
            return {'ok': True, 'observedAt': iso(now), 'snapshot': data, 'decision': decision,
                    'coverage': coverage(data, calendar, now, holds, fixture_root is not None)}
        finally:
            con.close()


def deadline(signum, frame):
    raise TimeoutError('Observation deadline exceeded')


class JSONArgumentParser(argparse.ArgumentParser):
    def error(self, message):
        raise ValueError('Invalid command options')


def main():
    signal.signal(signal.SIGALRM, deadline)
    signal.setitimer(signal.ITIMER_REAL, 8)
    parser = JSONArgumentParser()
    parser.add_argument('--state-dir', type=Path, default=activity.STATE)
    parser.add_argument('--fixture-root', type=Path)
    try:
        options = parser.parse_args()
        raw = sys.stdin.buffer.read(MAX_INPUT + 1)
        if len(raw) > MAX_INPUT:
            raise ValueError('Input exceeds bound')
        result = tick(json.loads(raw), options.state_dir, options.fixture_root)
    except (ValueError, TypeError, KeyError, AttributeError, OverflowError, OSError, RuntimeError,
            sqlite3.Error, subprocess.TimeoutExpired):
        result = {'ok': False, 'observedAt': activity.stamp(), 'snapshot': None,
                  'decision': {'mayInitiate': False, 'reason': 'invalid_request_or_observation_unavailable', 'eventId': None},
                  'coverage': [{'name': 'observer', 'status': 'unavailable_or_owned'}]}
    signal.setitimer(signal.ITIMER_REAL, 0)
    print(json.dumps(result, allow_nan=False))
    return 0 if result['ok'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
