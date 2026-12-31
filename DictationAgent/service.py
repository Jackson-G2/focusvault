#!/usr/bin/env python3
"""Vaulty's dictation child. stdout is a private JSONL status channel."""
import argparse
from collections import deque
import fcntl
import json
import os
from pathlib import Path
import signal
import sys
import threading
import time

from transcription_api import MODELS as API_MODELS

DEFAULT_STATE_DIR = Path.home() / "Library/Application Support/Vaulty/Dictation"


class Status:
    """Aggregate overlapping recording/inference instead of announcing false readiness."""

    def __init__(self, output):
        self.output = output
        self.lock = threading.RLock()
        self.model_ready = False
        self.hook_ready = False
        self.recording = False
        self.pad_recording = False
        self.pending = 0
        self.recovering = False
        self.failure = None
        self.failure_event = None
        self.local = os.environ.get("VAULTY_DICTATION_MODEL") not in API_MODELS
        self.fn = os.environ.get("VAULTY_DICTATION_SHORTCUT", "fn") == "fn"
        self.meter_active = threading.Event()
        self.levels = deque(maxlen=1)
        self.notice = None
        self.current = ("starting", "Preparing dictation")
        self._write()

    def _write(self, heartbeat=False):
        event = {"state": self.current[0], "message": self.current[1]}
        if self.current[0] == "recording" and self.pad_recording:
            event["pad"] = True
        if heartbeat:
            event["heartbeat"] = True
        if self.current[0] == "failed" and self.failure_event in ("hook_error", "model_error", "api_key_error", "mic_error"):
            event["requiresAction"] = True
        self.send(event)

    def send(self, event):
        with self.lock:
            self.output.write(json.dumps(event, separators=(",", ":"), ensure_ascii=False) + "\n")
            self.output.flush()

    def result(self, text, seconds, pad=False):
        event = {"transcript": text, "seconds": seconds}
        if pad:
            event["pad"] = True
        self.send(event)

    def update_level(self, value):
        # Don't wait for the output pipe on the microphone callback thread.
        self.levels.append(value)

    def meters(self, stopped):
        while not stopped.is_set():
            self.meter_active.wait()
            with self.lock:
                if self.recording and self.levels:
                    self.send({"level": self.levels.pop()})
            stopped.wait(0.05)

    def heartbeat(self):
        with self.lock:
            self._write(heartbeat=True)

    def fail(self, message):
        with self.lock:
            self.failure = message
            self.failure_event = None
            self._refresh()

    def _refresh(self):
        if self.failure:
            state = ("failed", self.failure)
        elif self.recovering:
            state = ("recovering", "Rearming keyboard hook")
        elif not self.model_ready or not self.hook_ready:
            state = ("starting", "Preparing dictation")
        elif self.recording:
            state = ("recording", "Listening · Esc to cancel")
        elif self.pending:
            state = ("transcribing", "Transcribing on this Mac" if self.local else "Transcribing with OpenAI")
        else:
            state = ("ready", self.notice or ("Hold Fn in any app" if self.fn else "Use the floating bar in other apps."))
        if state != self.current:
            self.current = state
            self._write()

    def notify(self, event):
        with self.lock:
            if event == "model_ready":
                self.model_ready = True
            elif event == "hook_ready":
                self.hook_ready = True
                self.recovering = False
                if self.failure_event == "hook_error":
                    self.failure = None
                    self.failure_event = None
            elif event == "hook_recovering":
                self.hook_ready = False
                self.recovering = True
                if self.failure_event == "hook_error":
                    self.failure = None
                    self.failure_event = None
            elif event in ("recording", "pad_recording"):
                self.recording = True
                self.pad_recording = event == "pad_recording"
                self.notice = None
                self.levels.clear()
                # Only a fresh hold clears a recoverable operation failure.
                if self.hook_ready:
                    self.failure = None
                    self.failure_event = None
            elif event == "recording_stopped":
                self.recording = False
            elif event == "transcription_queued":
                self.recording = False
                self.pending += 1
            elif event in ("transcription_done", "transcription_dropped"):
                self.pending = max(0, self.pending - 1)
            elif event == "copied":
                self.notice = "App changed. Your transcript is on the clipboard."
            elif event in ("api_error", "api_limit_error"):
                self.notice = ("OpenAI request failed. Check your connection and try again." if event == "api_error"
                               else "OpenAI rate or billing limit reached. Check your API account.")
            elif event.endswith("_error"):
                messages = {
                    "api_key_error": "OpenAI rejected the API key. Update it in Speech to Text.",
                    "model_error": "Local model failed to load; check cached model",
                    "mic_error": "Microphone unavailable. Check microphone access and try again.",
                    "capture_error": "Audio capture failed or exceeded three minutes",
                    "inference_error": "Transcription or insertion failed. Try again.",
                    "hook_error": "Keyboard hook unavailable; check Accessibility permission",
                    "queue_error": "Dictation is busy. Try again in a moment.",
                    "operation_error": "Audio operation failed. Try again.",
                }
                self.failure = messages.get(event, "Dictation operation failed")
                self.failure_event = event
                if event in ("mic_error", "operation_error"):
                    self.recording = False
                if event == "model_error":
                    self.model_ready = False
                if event == "hook_error":
                    self.hook_ready = False
                    self.recovering = False
            if self.recording:
                self.meter_active.set()
            else:
                self.meter_active.clear()
            self._refresh()


def read_commands(runtime, source):
    commands = {"start": (runtime.start_recording, ("bar",)),
                "finish": (runtime.stop_recording_and_transcribe, ("bar",)),
                "cancel": (runtime.cancel_recording, ())}
    if runtime.SELECTED_MODEL == runtime.ASR_MODEL:
        commands.update({"pad-start": (runtime.start_recording, ("pad",)),
                         "pad-finish": (runtime.stop_recording_and_transcribe, ("pad",)),
                         "pad-cancel": (runtime.cancel_recording, ("pad",))})
    for line in source:
        command = commands.get(line.strip())
        if command:
            function, args = command
            runtime.enqueue(runtime.audio_jobs, function, *args)


class RuntimeLock:
    def __init__(self, directory):
        self.directory = Path(directory)
        self.fd = None

    def __enter__(self):
        self.directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.fd = os.open(self.directory / "runtime.lock",
                          os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        try:
            fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BaseException:
            os.close(self.fd)
            self.fd = None
            raise
        return self

    def __exit__(self, *unused):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None
        # Never unlink: existing waiters must continue to lock the same inode.


def protocol_output():
    """Silence third-party Python AND native writes, without silencing the protocol."""
    output = os.fdopen(os.dup(sys.stdout.fileno()), "w", buffering=1)
    with open(os.devnull, "w") as sink:
        os.dup2(sink.fileno(), 1)
        os.dup2(sink.fileno(), 2)
    return output


def heartbeat_loop(status, stopped, parent_pid):
    while not stopped.wait(5):
        if os.getppid() != parent_pid:
            # A stuck CoreAudio/MLX call must not orphan the event tap after GUI exit.
            # Kernel closes the flock and all native process resources on _exit.
            os._exit(0)
        try:
            status.heartbeat()
        except OSError:
            # A closed protocol pipe must not kill only the liveness thread.
            os._exit(0)


def run_runtime(status, stopped):
    # The installed interpreter and pre-populated cache are external prerequisites.
    # Never download on launch or on a later Fn hold.
    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["TRANSFORMERS_OFFLINE"] = "1"
    os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
    from ApplicationServices import AXIsProcessTrusted
    if not AXIsProcessTrusted():
        status.notify("hook_error")
        return 1
    import whisperflow as runtime
    from AppKit import NSWorkspace
    runtime.active_app = lambda: NSWorkspace.sharedWorkspace().frontmostApplication().processIdentifier()
    runtime.notify = status.notify
    runtime.result_ready = status.result
    runtime.meter = status.update_level
    runtime.enqueue(runtime.transcription_jobs, runtime.load_model)
    for jobs in (runtime.audio_jobs, runtime.transcription_jobs):
        threading.Thread(target=runtime.run_jobs, args=(jobs,), daemon=True).start()

    listener = runtime.RecoveringKeyboardListener(
        on_press=runtime.on_press, darwin_intercept=runtime.on_darwin_event)
    try:
        listener.start()
        deadline = time.monotonic() + 5
        while not getattr(listener, "_ready", False):
            if stopped.wait(0.05):
                return 0
            if not listener.is_alive() or time.monotonic() >= deadline:
                status.notify("hook_error")
                return 1
        if not getattr(listener, "event_tap", None) or not runtime.CGEventTapIsEnabled(listener.event_tap):
            status.notify("hook_error")
            return 1
        status.notify("hook_ready")
        threading.Thread(target=read_commands, args=(runtime, sys.stdin), daemon=True).start()
        threading.Thread(target=status.meters, args=(stopped,), daemon=True).start()
        while not stopped.wait(1):
            if not listener.is_alive() or not AXIsProcessTrusted():
                status.notify("hook_error")
                return 1
            listener.check_health()
        return 0
    finally:
        listener.stop()
        # Closing streams remains on the serial audio worker. A blocked native call
        # must not pin shutdown forever; the parent owns a bounded termination timer.
        runtime.enqueue(runtime.audio_jobs, runtime.cancel_recording)


def main(argv=None):
    parent_pid = os.getppid()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state-dir", type=Path, default=DEFAULT_STATE_DIR)
    args = parser.parse_args(argv)
    output = protocol_output()
    status = Status(output)
    stopped = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stopped.set())
    try:
        with RuntimeLock(args.state_dir):
            threading.Thread(target=heartbeat_loop, args=(status, stopped, parent_pid), daemon=True).start()
            try:
                return run_runtime(status, stopped)
            except Exception:
                # Exception text can contain recognized speech, paths or model output.
                status.fail("Local dictation unavailable; check interpreter, cache and permissions")
                return 1
    except BlockingIOError:
        status.fail("Another Vaulty dictation runtime is already running")
        return 1
    except OSError:
        status.fail("Dictation state directory unavailable")
        return 1
    finally:
        stopped.set()
        output.close()


if __name__ == "__main__":
    sys.exit(main())
