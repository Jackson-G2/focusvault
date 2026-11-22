#!/usr/bin/env python3
"""Install one current Vaulty and retire duplicate project bundles.

Dry-run by default. --apply authorizes a normal GUI restart, never service kills.
Run after the source bundle has passed app/self/live smoke tests.
"""
import argparse
import ctypes
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
HOME = Path.home()
TARGET = Path('/Applications/Vaulty.app')
ID = 'com.jacksongb.focusvault'
LS = '/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister'
LIB = ctypes.CDLL('/usr/lib/libproc.dylib')
LIB.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
LIB.proc_pidpath.restype = ctypes.c_int


def command(args):
    return subprocess.run(list(map(str, args)), check=True, capture_output=True, text=True).stdout.strip()


def executable(pid):
    buffer = ctypes.create_string_buffer(4096)
    return Path(os.fsdecode(buffer.value)) if LIB.proc_pidpath(pid, buffer, len(buffer)) > 0 else None


def processes():
    rows = []
    for line in command(['/bin/ps', '-axo', 'pid=,command=']).splitlines():
        pid, _, text = line.strip().partition(' ')
        if '/Contents/MacOS/Vaulty' in text and 'python' not in text:
            rows.append({'pid': int(pid), 'command': text, 'executable': str(executable(int(pid)))})
    return rows


def bundle_id(path):
    return plistlib.loads((path/'Contents/Info.plist').read_bytes()).get('CFBundleIdentifier')


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def private_json(path, data):
    temporary = path.with_name('.' + path.name + '.tmp')
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'w') as stream:
        json.dump(data, stream, indent=2)
    os.replace(temporary, path)


def pin_supervisors(supervisors, records, backup):
    """Move each shared executable inode once, then update every owner record."""
    groups = {}
    # Check every identity before moving anything. Several supervisors normally
    # share the GUI binary: moving it for the first PID changes ALL their paths.
    for process in supervisors:
        path = Path(process['executable'])
        if executable(process['pid']) != path:
            raise RuntimeError('Supervisor identity changed; update stopped.')
        groups.setdefault(path, []).append(process)
    for original, group in groups.items():
        pinned = backup/f'supervisor-{group[0]["pid"]}.runtime'
        os.replace(original, pinned)
        actual = executable(group[0]['pid'])
        if actual is None or any(executable(p['pid']) != actual for p in group):
            # Keep the installed app launchable if the ownership check fails.
            os.replace(pinned, original)
            raise RuntimeError('Supervisor identity changed during pinning; original executable restored.')
        for record, data in records:
            if any(data['supervisorPID'] == process['pid'] for process in group):
                private_json(backup/(record.name+'.before.json'), data)
                data['supervisorExecutablePath'] = str(actual)
                private_json(record, data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('--apply', action='store_true')
    args = parser.parse_args()
    source = args.source.resolve()
    if source == TARGET or bundle_id(source) != ID:
        raise SystemExit('Source must be a separate verified Vaulty app bundle.')
    if TARGET.exists() and bundle_id(TARGET) != ID:
        raise SystemExit('Refusing to replace another application.')
    candidates = {p.resolve() for p in (ROOT/'dist').rglob('Vaulty.app') if bundle_id(p) == ID}
    if TARGET.exists(): candidates.add(TARGET)
    if source not in candidates:
        raise SystemExit('Source must be a project dist bundle; no arbitrary cleanup scope.')
    before = processes()
    known = {str(p/'Contents/MacOS/Vaulty'): p for p in candidates}
    all_records = []
    for path in (HOME/'Library/Application Support/Vaulty/ToolRuns').glob('*.state.json'):
        all_records.append((path, json.loads(path.read_text())))
    owned = [p for p in before if p['executable'] in known]
    # Older pre-guard packaging may already have unlinked a supervisor's image.
    # Preserve that live process; never impersonate a verified executable or signal it.
    unlinked = [p for p in before if p['executable'] == 'None' and any(
        data.get('supervisorPID') == p['pid'] and p['command'].endswith('--tool-supervisor '+data.get('configurationPath', '\\0'))
        for _,data in all_records)]
    preserved_runtime = [p for p in before if p not in owned and p not in unlinked and any(
        data.get('supervisorPID') == p['pid'] and data.get('supervisorExecutablePath') == p['executable']
        and p['command'].endswith('--tool-supervisor '+data.get('configurationPath', '\0'))
        for _,data in all_records)]
    unknown = [p for p in before if p['executable'] not in known and p not in unlinked and p not in preserved_runtime]
    if unknown:
        raise SystemExit('Unaccounted Vaulty process; inspect before updating: '+str(unknown))
    gui = [p for p in owned if '--tool-supervisor ' not in p['command']]
    supervisors = [p for p in owned if '--tool-supervisor ' in p['command']]
    records = []
    for path in (HOME/'Library/Application Support/Vaulty/ToolRuns').glob('*.state.json'):
        data = json.loads(path.read_text())
        if any(p['pid'] == data.get('supervisorPID') for p in supervisors): records.append((path, data))
    if any(not any(data['supervisorPID'] == p['pid'] for _,data in records) for p in supervisors):
        raise SystemExit('Supervisor ownership record missing; do not remove its executable.')
    command(['codesign', '--verify', '--deep', '--strict', source])
    plan = {'source': str(source), 'target': str(TARGET), 'removeBundles': sorted(map(str, candidates-{TARGET})),
            'restartGUI': gui, 'preserveSupervisors': supervisors + unlinked + preserved_runtime, 'sourceSHA256': sha(source/'Contents/MacOS/Vaulty')}
    print(json.dumps(plan, indent=2), flush=True)
    if not args.apply: return
    stamp = dt.datetime.now().strftime('%Y%m%d-%H%M%S')
    backup = HOME/'Library/Application Support/Vaulty/Updates.noindex'/stamp
    backup.mkdir(parents=True, mode=0o700)
    private_json(backup/'manifest.json', plan)
    # Retain rollback as a zip, never another Spotlight-launchable application.
    for index, app in enumerate(sorted(candidates-{source})):
        command(['ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', app, backup/f'previous-{index}.zip'])
    with tempfile.TemporaryDirectory(prefix='.vaulty-install-', dir=TARGET.parent) as staging:
        staged = Path(staging)/'Vaulty.app'
        command(['ditto', source, staged])
        command(['codesign', '--verify', '--deep', '--strict', staged])
        for process in gui:
            app = known[process['executable']]
            quoted = str(app).replace('\\', '\\\\').replace('"', '\\"')
            command(['/usr/bin/osascript', '-e', f'tell application "{quoted}" to quit'])
        deadline = time.monotonic()+20
        while any(executable(p['pid']) is not None for p in gui):
            if time.monotonic() >= deadline: raise RuntimeError('GUI did not quit normally; no force kill or removal performed.')
            time.sleep(0.1)
        pin_supervisors(supervisors, records, backup)
        for app in candidates:
            subprocess.run([LS, '-u', str(app)], capture_output=True)
        if TARGET.exists(): shutil.rmtree(TARGET)
        os.replace(staged, TARGET)
        command(['codesign', '--verify', '--deep', '--strict', TARGET])
        if sha(TARGET/'Contents/MacOS/Vaulty') != plan['sourceSHA256']: raise RuntimeError('Installed executable hash mismatch.')
        command([LS, '-f', TARGET])
        command(['/usr/bin/open', TARGET])
        deadline = time.monotonic()+20
        while not any(p['executable'] == str(TARGET/'Contents/MacOS/Vaulty') and '--tool-supervisor ' not in p['command'] for p in processes()):
            if time.monotonic() >= deadline: raise RuntimeError('New GUI launch not observed; old bundles retained for recovery.')
            time.sleep(0.1)
        for app in candidates-{TARGET}:
            if any(executable(p['pid']) == app/'Contents/MacOS/Vaulty' for p in supervisors):
                raise RuntimeError('Supervisor still resolves to retired bundle; retain it for recovery.')
            shutil.rmtree(app)
    subprocess.run(['/usr/bin/mdimport', str(TARGET)], capture_output=True)
    plan['after'] = processes()
    plan['installedSHA256'] = sha(TARGET/'Contents/MacOS/Vaulty')
    plan['backup'] = str(backup)
    private_json(backup/'manifest.json', plan)
    print('INSTALLED '+json.dumps(plan, indent=2))


if __name__ == '__main__': main()
