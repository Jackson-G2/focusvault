"""Private native-launch bridge: establish an owned group, then exec fixed argv.

No shell parsing. Readiness is a private nonce-bound file for the native owner.
"""
import json
import os
import re
import subprocess
from pathlib import Path
import sys


def main():
    if len(sys.argv) < 4:
        raise SystemExit(2)
    ready = Path(sys.argv[1])
    nonce = sys.argv[2]
    command = sys.argv[3:]
    if not nonce or len(nonce) > 100 or (command[0] != '--node-candidates' and not Path(command[0]).is_absolute()):
        raise SystemExit(2)
    os.setpgid(0, 0)
    descriptor = os.open(str(ready), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, 'w') as stream:
        json.dump({'pid': os.getpid(), 'nonce': nonce}, stream)
        stream.flush()
        os.fsync(stream.fileno())
    if command[0] == '--node-candidates':
        candidates = json.loads(command[1])
        selected = None
        for candidate in candidates:
            if not Path(candidate).is_absolute():
                continue
            try:
                result = subprocess.run([candidate, '--version'], capture_output=True, text=True, timeout=2)
                match = re.fullmatch(r'v(\d+)\.(\d+)\.(\d+)\s*', result.stdout)
                if result.returncode == 0 and match and tuple(map(int, match.groups())) >= (26, 4, 0):
                    selected = candidate
                    break
            except (OSError, subprocess.TimeoutExpired):
                continue
        if selected is None:
            print(json.dumps({'ok': False, 'error': 'Momentum runtime missing'}), flush=True)
            raise SystemExit(2)
        command = [selected] + command[2:]
    os.execv(command[0], command)


if __name__ == '__main__':
    main()
