#!/usr/bin/env python3
"""Hardware-free contracts for the packaged runtime; never starts a real event tap."""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import queue
import subprocess
import sys
import tempfile
import threading
import types
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
AGENT = ROOT / "DictationAgent"


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


service = load("dictation_service", AGENT / "service.py")


class FakeListener:
    def _create_event_tap(self):
        return "tap"

    def _handler(self, *args):
        return args[2]


def vendor():
    quartz = types.ModuleType("Quartz")
    for i, name in enumerate(("kCGEventTapDisabledByTimeout", "kCGEventTapDisabledByUserInput",
                              "kCGEventFlagsChanged", "kCGEventFlagMaskSecondaryFn",
                              "kCGKeyboardEventKeycode"), 1):
        setattr(quartz, name, i)
    quartz.CGEventGetFlags = lambda event: event["flags"]
    quartz.CGEventGetIntegerValueField = lambda event, field: event["key"]
    quartz.CGEventTapEnable = Mock()
    quartz.CGEventTapIsEnabled = Mock(return_value=True)
    keyboard = types.SimpleNamespace(Listener=FakeListener, Key=types.SimpleNamespace(esc="esc", cmd="cmd"), Controller=Mock())
    modules = {"numpy": Mock(), "sounddevice": Mock(), "Quartz": quartz,
               "pynput": types.SimpleNamespace(keyboard=keyboard)}
    with patch.dict(sys.modules, modules):
        return load("dictation_vendor", AGENT / "whisperflow.py")


class StateTests(unittest.TestCase):
    def setUp(self):
        self.out = io.StringIO()
        self.status = service.Status(self.out)

    def ready(self):
        self.status.notify("model_ready")
        self.status.notify("hook_ready")

    def state(self):
        return self.status.current[0]

    def test_readiness_requires_model_and_hook(self):
        self.status.notify("hook_ready")
        self.assertEqual(self.state(), "starting")
        self.status.notify("model_ready")
        self.assertEqual(self.state(), "ready")
        self.status.notify("hook_error")
        self.assertEqual(self.state(), "failed")
        self.status.notify("recording")
        self.assertEqual(self.state(), "failed")

    def test_overlap_and_recovery_do_not_claim_ready(self):
        self.ready()
        self.status.notify("recording")
        self.status.notify("transcription_queued")
        self.status.notify("recording")
        self.status.notify("transcription_done")
        self.assertEqual(self.state(), "recording")
        self.status.notify("transcription_queued")
        self.status.notify("hook_recovering")
        self.assertEqual(self.state(), "recovering")
        self.status.notify("recording_stopped")
        self.status.notify("hook_ready")
        self.assertEqual(self.state(), "transcribing")
        self.status.notify("transcription_done")
        self.assertEqual(self.state(), "ready")

    def test_failure_latches_until_next_hold(self):
        self.ready()
        self.status.notify("recording")
        self.status.notify("mic_error")
        self.status.notify("recording_stopped")
        self.status.notify("hook_ready")
        self.assertEqual(self.state(), "failed")
        self.status.notify("recording")
        self.assertEqual(self.state(), "recording")
        self.status.notify("transcription_queued")
        self.status.notify("inference_error")
        self.status.notify("transcription_done")
        self.assertEqual(self.state(), "failed")
        self.assertEqual(self.status.pending, 0)

    def test_heartbeat_preserves_current_busy_state_and_exact_schema(self):
        self.ready()
        self.status.notify("recording")
        self.status.heartbeat()
        events = [json.loads(line) for line in self.out.getvalue().splitlines()]
        for event in events:
            self.assertIsInstance(event["message"], str)
            self.assertEqual(set(event), {"state", "message", "heartbeat"} if "heartbeat" in event else {"state", "message"})
        self.assertEqual(events[-1]["state"], "recording")
        self.assertIs(events[-1]["heartbeat"], True)

    def test_parent_death_exits_without_waiting_for_native_workers(self):
        stopped = Mock()
        stopped.wait.return_value = False
        with patch.object(service.os, "getppid", return_value=999), patch.object(service.os, "_exit", side_effect=SystemExit) as exit_process:
            with self.assertRaises(SystemExit):
                service.heartbeat_loop(self.status, stopped, 123)
        exit_process.assert_called_once_with(0)
        stopped.wait.assert_called_once_with(5)

    def test_heartbeat_loop_interval(self):
        stopped = Mock()
        stopped.wait.side_effect = [False, True]
        with patch.object(service.os, "getppid", return_value=123):
            service.heartbeat_loop(self.status, stopped, 123)
        self.assertEqual([c.args for c in stopped.wait.call_args_list], [(5,), (5,)])
        self.assertTrue(json.loads(self.out.getvalue().splitlines()[-1])["heartbeat"])

    def test_hook_failure_recovery_clears_only_hook_failure(self):
        self.ready()
        self.status.notify("hook_error")
        self.status.notify("hook_recovering")
        self.assertEqual(self.state(), "recovering")
        self.status.notify("hook_ready")
        self.assertEqual(self.state(), "ready")
        self.status.notify("model_error")
        self.status.notify("hook_ready")
        self.assertEqual(self.state(), "failed")
        self.assertFalse(self.status.model_ready)

    def test_dropped_queued_transcription_stays_failed_not_busy_forever(self):
        self.ready()
        self.status.notify("transcription_queued")
        self.status.notify("queue_error")
        self.status.notify("transcription_dropped")
        self.assertEqual(self.status.pending, 0)
        self.assertEqual(self.state(), "failed")


class VendorTests(unittest.TestCase):
    def setUp(self):
        self.runtime = vendor()
        self.events = []
        self.runtime.notify = self.events.append

    def drain_audio(self):
        while not self.runtime.audio_jobs.empty():
            function, args = self.runtime.audio_jobs.get_nowait()
            function(*args)
            self.runtime.audio_jobs.task_done()

    def test_fn_hold_release_escape_and_navigation(self):
        r = self.runtime
        r.start_recording = Mock()
        r.stop_recording_and_transcribe = Mock()
        r.cancel_recording = Mock()
        down = {"key": 63, "flags": r.kCGEventFlagMaskSecondaryFn}
        up = {"key": 63, "flags": 0}
        r.on_darwin_event(r.kCGEventFlagsChanged, {"key": 123, "flags": down["flags"]})
        self.assertTrue(r.audio_jobs.empty())
        self.assertIs(r.on_darwin_event(r.kCGEventFlagsChanged, down), down)
        r.on_darwin_event(r.kCGEventFlagsChanged, down)
        r.on_press("esc")
        r.on_darwin_event(r.kCGEventFlagsChanged, down)
        r.on_darwin_event(r.kCGEventFlagsChanged, up)
        r.on_darwin_event(r.kCGEventFlagsChanged, down)
        self.drain_audio()
        self.assertEqual(r.start_recording.call_count, 2)
        r.cancel_recording.assert_called_once()
        r.stop_recording_and_transcribe.assert_called_once()

    def test_audio_ownership_and_serial_hardware(self):
        r = self.runtime
        r.sd.query_devices.side_effect = lambda *args: {"default_samplerate": 16000, "name": "MacBook"} if args else [{"max_input_channels": 1, "name": "MacBook"}]
        first = Mock()
        second = Mock()
        r.sd.InputStream.side_effect = [first, second]
        r.start_recording()
        chunk = Mock()
        r.audio_callback(chunk, 1600, None, False)
        chunks = r.audio_buffer
        r.stop_recording_and_transcribe()
        r.start_recording()
        self.assertIsNot(chunks, r.audio_buffer)
        function, args = r.transcription_jobs.get_nowait()
        self.assertIs(args[0], chunks)
        self.assertEqual(args[1], 16000)
        self.assertEqual(len(chunks), 1)
        first.stop.assert_called_once()
        first.close.assert_called_once()
        self.assertEqual(self.events, ["recording", "transcription_queued", "recording"])
        r.cancel_recording()
        second.close.assert_called_once()

    def test_mic_error_is_visible_and_next_hold_can_retry(self):
        r = self.runtime
        r.sd.query_devices.side_effect = RuntimeError("private detail")
        r.start_recording()
        self.assertFalse(r.is_recording)
        self.assertIn("mic_error", self.events)
        r.sd.query_devices.side_effect = lambda *args: {"default_samplerate": 16000, "name": "MacBook"} if args else []
        r.start_recording()
        self.assertTrue(r.is_recording)
        r.cancel_recording()

    def test_capture_bounds_and_queue_bounds(self):
        r = self.runtime
        r.is_recording = True
        r.recorded_frames = 16000 * 180
        r.audio_callback(Mock(), 1, None, False)
        r.audio_callback(Mock(), 1, None, False)
        self.assertEqual(self.events.count("capture_error"), 1)
        self.assertEqual(r.audio_buffer, [])
        self.drain_audio()
        self.assertFalse(r.is_recording)
        bounded = queue.Queue(maxsize=1)
        self.assertTrue(r.enqueue(bounded, Mock()))
        self.assertFalse(r.enqueue(bounded, Mock()))
        self.assertIn("queue_error", self.events)

    def test_hook_recovery_cancels_before_ready_and_resets_fn(self):
        r = self.runtime
        listener = r.RecoveringKeyboardListener()
        listener.event_tap = "tap"
        r.fn_held = True
        r.is_recording = True
        listener.recover_hotkey("wake")
        self.assertFalse(r.fn_held)
        self.assertEqual(self.events, ["hook_recovering"])
        self.drain_audio()
        self.assertEqual(self.events, ["hook_recovering", "recording_stopped", "hook_ready"])
        r.CGEventTapIsEnabled.return_value = False
        listener.recover_hotkey("disabled")
        self.drain_audio()
        self.assertEqual(self.events[-1], "hook_error")

    def test_sleep_gap_rearms_but_normal_poll_does_not(self):
        r = self.runtime
        listener = r.RecoveringKeyboardListener()
        listener.last_health_check = 10
        listener.event_tap = "tap"
        with patch.object(r.time, "time", return_value=11):
            listener.check_health()
        self.assertEqual(self.events, [])
        with patch.object(r.time, "time", return_value=20):
            listener.check_health()
        self.assertEqual(self.events, ["hook_recovering"])

    def test_serial_model_and_inference_cleanup_and_no_transcript_output(self):
        r = self.runtime
        threads = []
        wavs = []
        def session(**kwargs):
            threads.append(threading.get_ident())
            return types.SimpleNamespace(transcribe=transcribe)
        def transcribe(path, **kwargs):
            threads.append(threading.get_ident())
            wavs.append(path)
            self.assertTrue(Path(path).exists())
            if len(wavs) == 1:
                raise RuntimeError("SECRET TRANSCRIPT")
            return types.SimpleNamespace(text="SECRET TRANSCRIPT")
        r.np.concatenate.return_value.flatten.return_value.tobytes.return_value = b"\0\0" * 4
        r.type_text = Mock()
        def stop():
            raise SystemExit
        jobs = queue.Queue()
        jobs.put((r.load_model, ()))
        jobs.put((r.transcribe_audio, ([Mock()], 16000)))
        jobs.put((r.transcribe_audio, ([Mock()], 16000)))
        jobs.put((stop, ()))
        captured = io.StringIO()
        with patch.dict(sys.modules, {"mlx_qwen3_asr": types.SimpleNamespace(Session=session)}), contextlib.redirect_stdout(captured), contextlib.redirect_stderr(captured):
            worker = threading.Thread(target=r.run_jobs, args=(jobs,))
            worker.start()
            worker.join(3)
        self.assertFalse(worker.is_alive())
        self.assertEqual(len(threads), 3)
        self.assertEqual(len(set(threads)), 1)
        self.assertNotEqual(threads[0], threading.get_ident())
        self.assertTrue(all(not Path(path).exists() for path in wavs))
        self.assertEqual(captured.getvalue(), "")
        self.assertIn("model_ready", self.events)
        self.assertIn("inference_error", self.events)
        self.assertEqual(self.events.count("transcription_done"), 2)
        r.type_text.assert_called_once_with("SECRET TRANSCRIPT")

    def test_worker_reports_error_and_continues(self):
        r = self.runtime
        ran = []
        jobs = queue.Queue()
        jobs.put((Mock(side_effect=RuntimeError("secret")), ()))
        jobs.put((lambda: ran.append(True), ()))
        def stop():
            raise SystemExit
        jobs.put((stop, ()))
        with self.assertRaises(SystemExit):
            r.run_jobs(jobs)
        self.assertEqual(ran, [True])
        self.assertEqual(self.events, ["operation_error"])
        self.assertEqual(jobs.unfinished_tasks, 0)

    def test_paste_semantics_no_shell_and_release_modifier_on_failure(self):
        r = self.runtime
        controller = r.keyboard.Controller.return_value
        controller.press.side_effect = [None, RuntimeError("paste failed")]
        with patch.object(r.subprocess, "run") as copy, patch.object(r.time, "sleep"):
            with self.assertRaises(RuntimeError):
                r.type_text("private dictated text")
        copy.assert_called_once_with(["/usr/bin/pbcopy"], input=b"private dictated text", stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True, timeout=5)
        controller.release.assert_called_once_with("cmd")


class ProcessTests(unittest.TestCase):
    def fixture(self, code, *args):
        prelude = f"import sys,os; sys.path.insert(0,{str(AGENT)!r}); import service; "
        return subprocess.run([sys.executable, "-B", "-u", "-c", prelude + code, *args], capture_output=True, text=True, timeout=10)

    def test_lock_excludes_second_process_and_releases_on_close(self):
        with tempfile.TemporaryDirectory() as directory:
            with service.RuntimeLock(directory):
                result = self.fixture("\ntry:\n with service.RuntimeLock(sys.argv[1]): print('owned')\nexcept BlockingIOError:\n print('locked')", directory)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), "locked")
            result = self.fixture("\nwith service.RuntimeLock(sys.argv[1]): print('owned')", directory)
            self.assertEqual(result.stdout.strip(), "owned")
            self.assertEqual(set(os.listdir(directory)), {"runtime.lock"})

    def test_protocol_fd_isolated_from_python_and_native_diagnostics(self):
        result = self.fixture("output=service.protocol_output(); status=service.Status(output); print('SECRET'); os.write(1,b'SECRET NATIVE'); os.write(2,b'SECRET STDERR'); status.notify('model_ready'); status.notify('hook_ready'); status.heartbeat()")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        self.assertNotIn("SECRET", result.stdout)
        events = [json.loads(line) for line in result.stdout.splitlines()]
        self.assertEqual([event["state"] for event in events], ["starting", "ready", "ready"])
        self.assertTrue(events[-1]["heartbeat"])

    def test_service_main_fixture_error_is_sanitized_and_releases_lock(self):
        with tempfile.TemporaryDirectory() as directory:
            result = self.fixture("service.run_runtime=lambda *args: (_ for _ in ()).throw(RuntimeError('SECRET')); sys.exit(service.main(['--state-dir',sys.argv[1]]))", directory)
            self.assertEqual(result.returncode, 1)
            self.assertEqual(result.stderr, "")
            self.assertNotIn("SECRET", result.stdout)
            self.assertEqual(json.loads(result.stdout.splitlines()[-1])["state"], "failed")
            with service.RuntimeLock(directory):
                pass

    def test_untrusted_hook_never_imports_runtime_or_claims_ready(self):
        status = service.Status(io.StringIO())
        modules = {"ApplicationServices": types.SimpleNamespace(AXIsProcessTrusted=lambda: False)}
        with patch.dict(sys.modules, modules), patch.dict(os.environ, {}, clear=False):
            self.assertEqual(service.run_runtime(status, threading.Event()), 1)
            self.assertEqual(os.environ["HF_HUB_OFFLINE"], "1")
        self.assertEqual(status.current[0], "failed")
        self.assertFalse(status.hook_ready)

    def test_disabled_startup_tap_never_claims_ready(self):
        status = service.Status(io.StringIO())
        listener = Mock()
        listener._ready = True
        listener.event_tap = "disabled-tap"
        runtime = types.SimpleNamespace(
            enqueue=Mock(), transcription_jobs=queue.Queue(), audio_jobs=queue.Queue(),
            load_model=Mock(), run_jobs=Mock(), cancel_recording=Mock(),
            RecoveringKeyboardListener=Mock(return_value=listener),
            on_press=Mock(), on_darwin_event=Mock(),
            CGEventTapIsEnabled=Mock(return_value=False))
        modules = {"ApplicationServices": types.SimpleNamespace(AXIsProcessTrusted=lambda: True),
                   "whisperflow": runtime}
        with patch.dict(sys.modules, modules), patch.dict(os.environ, {}, clear=False), patch.object(service.threading, "Thread"):
            self.assertEqual(service.run_runtime(status, threading.Event()), 1)
        self.assertEqual(status.current[0], "failed")
        self.assertFalse(status.hook_ready)
        listener.stop.assert_called_once()

    def test_service_duplicate_lock_reports_failure_without_runtime(self):
        with tempfile.TemporaryDirectory() as directory:
            with service.RuntimeLock(directory):
                result = self.fixture("service.run_runtime=lambda *args: (_ for _ in ()).throw(AssertionError('must not start')); sys.exit(service.main(['--state-dir',sys.argv[1]]))", directory)
            self.assertEqual(result.returncode, 1)
            self.assertEqual(result.stderr, "")
            event = json.loads(result.stdout.splitlines()[-1])
            self.assertEqual(event["state"], "failed")
            self.assertIn("already running", event["message"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
