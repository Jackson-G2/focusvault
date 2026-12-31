"""Shared int16 level measurement and optional standalone WhisperFlow output."""
import os
import stat
from contextlib import suppress
from pathlib import Path


def capture_level(block):
    # Convert before abs: the most negative int16 would otherwise overflow.
    peak = max(abs(int(block.min())), abs(int(block.max())))
    return min(1.0, (peak / 16000) ** 0.5)


class StandaloneMeter:
    """One byte per block to a private, nonblocking FIFO; never send audio."""

    def __init__(self, directory):
        self.path = Path(directory) / ".vaulty-levels"
        self.fd = None

    def start(self):
        # Called on the serial audio worker, not the keyboard or microphone callback.
        if self.fd is not None:
            return
        try:
            fd = os.open(self.path, os.O_WRONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
            try:
                info = os.fstat(fd)
                if stat.S_ISFIFO(info.st_mode) and info.st_uid == os.getuid() and not info.st_mode & 0o077:
                    self.fd = fd
                    self._send(1)
            finally:
                if self.fd is None:
                    os.close(fd)
        except OSError:
            pass  # Vaulty may be closed. Dictation must work independently.

    def update(self, block):
        if self.fd is not None:
            self._send(1 + round(capture_level(block) * 254))

    def stop(self):
        if self.fd is not None:
            self._send(0)
            with suppress(OSError):
                os.close(self.fd)
            self.fd = None

    def _send(self, value):
        fd = self.fd
        if fd is not None:
            with suppress(OSError):
                os.write(fd, bytes((value,)))
