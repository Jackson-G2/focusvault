"""Hold a kernel owner lock until parent's pipe closes, including SIGKILL."""
import fcntl
import os
import sys
fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    print('BUSY', flush=True)
    raise SystemExit(3)
print('READY', flush=True)
sys.stdin.buffer.read()
os.close(fd)
