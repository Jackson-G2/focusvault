#!/usr/bin/env python3
"""
WhisperFlow — Local speech-to-text dictation for macOS.
Hold Fn to record → release to transcribe → type at cursor.
Uses Cohere Transcribe 2 with MLX/Metal acceleration.
"""

import queue
import time
import wave
import tempfile
import os
import subprocess
from pathlib import Path
from transcription_api import APIError, MODELS, transcribe as api_transcribe
from voice_meter import capture_level

import json
import re
import numpy as np
import sounddevice as sd
from pynput import keyboard
from Quartz import (
    CGEventGetFlags,
    CGEventGetIntegerValueField,
    CGEventTapEnable,
    CGEventTapIsEnabled,
    kCGEventTapDisabledByTimeout,
    kCGEventTapDisabledByUserInput,
    kCGEventFlagsChanged,
    kCGEventFlagMaskSecondaryFn,
    kCGKeyboardEventKeycode,
)

# ── Config ──────────────────────────────────────────────────────────
ASR_MODEL = "nativ-community/cohere-transcribe-2.0-4bit"  # quality-first local model for English dictation
SELECTED_MODEL = os.environ.get("VAULTY_DICTATION_MODEL", ASR_MODEL)
USE_FN = os.environ.get("VAULTY_DICTATION_SHORTCUT", "fn") == "fn"
SAMPLE_RATE = 16000                 # Cohere Transcribe 2 expects 16kHz audio
VOCAB_FILE = os.path.join(os.path.dirname(__file__), "vocabulary.json")
# ────────────────────────────────────────────────────────────────────

# Vocabulary is refreshed before each transcription so edits take effect
# without restarting WhisperFlow.
vocab = {"corrections": {}, "prompt_words": []}


def load_vocabulary():
    """Refresh saved corrections and preferred spellings."""
    global vocab
    vocab = {"corrections": {}, "prompt_words": []}
    if os.path.exists(VOCAB_FILE):
        with open(VOCAB_FILE, encoding="utf-8") as f:
            vocab = json.load(f)
    personal = os.environ.get("VAULTY_DICTATION_DICTIONARY")
    if personal and Path(personal).is_file():
        with open(personal, encoding="utf-8") as f:
            words = json.load(f)
        corrections = {key.casefold(): value for key, value in vocab.get("corrections", {}).items()}
        corrections.update({key.casefold(): value for key, value in words.items()})
        vocab["corrections"] = corrections


load_vocabulary()

# State
is_recording = False
audio_buffer = []
model = None
stream = None
recording_rate = SAMPLE_RATE
audio_jobs = queue.Queue(maxsize=16)
transcription_jobs = queue.Queue(maxsize=3)
MAX_RECORDING_SECONDS = 180
recorded_frames = 0
capture_error = False
notify = lambda event: None
meter = lambda level: None
result_ready = lambda text, seconds, pad=False: None
active_app = lambda: None
recording_owner = None
target_app = None


def enqueue(jobs, function, *args):
    try:
        jobs.put_nowait((function, args))
        return True
    except queue.Full:
        notify("queue_error")
        return False


def run_jobs(jobs):
    """Report failures without silently losing the worker."""
    while True:
        function, args = jobs.get()
        try:
            function(*args)
        except Exception:
            notify("model_error" if function is load_model else "operation_error")
        finally:
            jobs.task_done()


def load_model():
    """Load Cohere Transcribe 2 model (lazy, on first use)."""
    global model
    if model is not None:
        return
    if SELECTED_MODEL in MODELS:
        notify("model_ready")
        return
    if SELECTED_MODEL != ASR_MODEL:
        raise ValueError("Unknown local model")
    from mlx_audio.stt import load
    model = load(ASR_MODEL)
    notify("model_ready")


def apply_corrections(text: str) -> str:
    """Apply vocabulary corrections to transcribed text."""
    corrections = vocab.get("corrections", {})
    # Replace each spoken span once, so a snippet cannot trigger another snippet.
    terms = {term.casefold(): term for term in vocab.get("prompt_words", []) if term}
    terms.update({key.casefold(): value for key, value in corrections.items() if key})
    if terms:
        alternatives = "|".join(re.escape(key) for key in sorted(terms, key=len, reverse=True))
        text = re.sub(r"(?<!\w)(?:" + alternatives + r")(?!\w)",
                      lambda match: terms.get(match.group().casefold(), match.group()), text, flags=re.IGNORECASE)
    return text


def find_mic():
    """Find the best mic device (prefer built-in over Bluetooth)."""
    devices = sd.query_devices()
    # Prefer built-in mic
    for i, d in enumerate(devices):
        if d["max_input_channels"] > 0 and "macbook" in d["name"].lower():
            return i
    # Fallback to first input device that isn't Bluetooth
    for i, d in enumerate(devices):
        if d["max_input_channels"] > 0 and "bluetooth" not in d["name"].lower():
            return i
    # Last resort: default
    return None


MIC_DEVICE = None  # Device discovery runs on the audio worker.


def audio_callback(indata, frames, time_info, status):
    """Callback for sounddevice stream — fills audio_buffer."""
    global recorded_frames, capture_error
    if is_recording:
        if status or recorded_frames + frames > recording_rate * MAX_RECORDING_SECONDS:
            if not capture_error:
                capture_error = True
                notify("capture_error")
                enqueue(audio_jobs, cancel_recording)
            return
        recorded_frames += frames
        audio_buffer.append(indata.copy())
        meter(capture_level(indata))


def start_recording(owner="key"):
    """Begin capturing mic audio."""
    global is_recording, stream, audio_buffer, recording_rate, MIC_DEVICE, recorded_frames, capture_error
    global recording_owner, target_app
    if is_recording:
        return

    recording_owner = owner
    target_app = None if owner == "pad" else active_app()
    notify("pad_recording" if owner == "pad" else "recording")
    is_recording = True
    recorded_frames = 0
    capture_error = False
    audio_buffer = []


    try:
        # Query device native sample rate
        MIC_DEVICE = find_mic()
        dev_info = sd.query_devices(MIC_DEVICE, "input")
        native_rate = int(dev_info["default_samplerate"])
        recording_rate = native_rate


        stream = sd.InputStream(
            samplerate=native_rate,
            channels=1,
            dtype="int16",
            callback=audio_callback,
            blocksize=int(native_rate * 0.05),  # One level sample every 50 ms.
            device=MIC_DEVICE,
        )
        stream.start()
    except Exception:
        is_recording = False
        failed_stream, stream = stream, None
        audio_buffer.clear()
        notify("mic_error")
        if failed_stream is not None:
            failed_stream.close()


def stop_recording_and_transcribe(owner="key"):
    """Detach this recording before the next hold replaces its buffer."""
    global is_recording, stream, audio_buffer

    if not is_recording or owner != recording_owner:
        return

    is_recording = False
    if stream:
        stopped_stream = stream
        stream = None
        try:
            stopped_stream.stop()
        finally:
            stopped_stream.close()

    chunks = audio_buffer
    audio_buffer = []
    if capture_error:
        notify("recording_stopped")
        return
    if not chunks:
        notify("recording_stopped")
        return

    notify("transcription_queued")
    if not enqueue(transcription_jobs, transcribe_audio, chunks, recording_rate, target_app, owner == "pad"):
        notify("transcription_dropped")


def transcribe_audio(chunks, native_rate, target=None, pad=False):
    try:
        _transcribe_audio(chunks, native_rate, target, pad)
    except APIError as exc:
        notify(str(exc))
    except Exception:
        notify("inference_error")
    finally:
        notify("transcription_done")


def _transcribe_audio(chunks, native_rate, target, pad):
    """Run on the single inference worker, never concurrently on one MLX session."""

    # Combine audio chunks
    audio_data = np.concatenate(chunks, axis=0).flatten()

    # Resample to 16kHz if mic recorded at different rate
    if native_rate != SAMPLE_RATE:
        from scipy.signal import resample
        num_samples = int(len(audio_data) * SAMPLE_RATE / native_rate)
        audio_data = resample(audio_data, num_samples).astype(np.int16)

    # Delete even when WAV writing/model inference fails; no transcript history.
    with tempfile.NamedTemporaryFile(suffix=".wav") as tmp:
        with wave.open(tmp.name, "wb") as wf:
            wf.setnchannels(1)
            wf.setsampwidth(2)
            wf.setframerate(SAMPLE_RATE)
            wf.writeframes(audio_data.tobytes())
        load_vocabulary()
        if SELECTED_MODEL in MODELS:
            raw = api_transcribe(tmp.name, SELECTED_MODEL)
        else:
            load_model()
            raw = local_transcribe(tmp.name)
        text = apply_corrections(raw.strip())

    if not text.strip():
        return


    seconds = len(audio_data) / SAMPLE_RATE
    if pad:
        # Deliver to the editor even if focus changed. Never simulate a paste for this input.
        result_ready(text, seconds, pad=True)
    else:
        result_ready(text, seconds)
        type_text(text, target)


def local_transcribe(path):
    global model
    try:
        return model.generate(path, language="en", transcript_mode="verbatim").text
    except RuntimeError as exc:
        detail = str(exc).lower()
        if "metal" not in detail or not any(marker in detail for marker in
                                             ("outofmemory", "out of memory", "insufficient memory")):
            raise
    import mlx.core as mx
    model = None
    mx.clear_cache()
    mx.set_default_device(mx.cpu)
    load_model()
    return model.generate(path, language="en", transcript_mode="verbatim").text


def copy_text(text):
    subprocess.run(["/usr/bin/pbcopy"], input=text.encode("utf-8"),
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                   check=True, timeout=5)


def type_text(text: str, target=None):
    copy_text(text)
    # Simulate Cmd+V
    controller = keyboard.Controller()
    time.sleep(0.15)  # Small delay for clipboard to register
    if target is not None and active_app() != target:
        notify("copied")
        return
    controller.press(keyboard.Key.cmd)
    try:
        controller.press("v")
        controller.release("v")
    finally:
        controller.release(keyboard.Key.cmd)



def cancel_recording(owner=None):
    """Cancel current recording without transcribing."""
    global is_recording, stream
    if not is_recording or (owner is not None and owner != recording_owner):
        return
    is_recording = False
    if stream:
        stopped_stream = stream
        stream = None
        try:
            stopped_stream.stop()
        finally:
            stopped_stream.close()
    audio_buffer.clear()
    notify("recording_stopped")


def finish_recovery(listener):
    cancel_recording()
    if CGEventTapIsEnabled(listener.event_tap):
        notify("hook_ready")
    else:
        notify("hook_error")


# ── Hotkey handling (hold Fn to record) ─────────────────────────────

fn_held = False


class RecoveringKeyboardListener(keyboard.Listener):
    """Re-arm a disabled event tap instead of leaving a live but deaf process."""

    def _create_event_tap(self):
        self.event_tap = super()._create_event_tap()
        self.last_health_check = time.time()
        return self.event_tap

    def recover_hotkey(self, reason):
        global fn_held
        # Sleep can swallow Fn release. Discard any interrupted recording.
        notify("hook_recovering")
        fn_held = False
        CGEventTapEnable(self.event_tap, True)
        self.last_health_check = time.time()
        if not CGEventTapIsEnabled(self.event_tap):
            notify("hook_error")
        enqueue(audio_jobs, finish_recovery, self)

    def _handler(self, proxy, event_type, event, refcon):
        if event_type in (kCGEventTapDisabledByTimeout, kCGEventTapDisabledByUserInput):
            # These are control notifications, not keyboard events for pynput to decode.
            self.recover_hotkey("macOS disabled the hook")
            return event
        return super()._handler(proxy, event_type, event, refcon)

    def check_health(self):
        now = time.time()
        elapsed = now - self.last_health_check
        self.last_health_check = now
        if elapsed > 5:
            self.recover_hotkey("resumed after sleep or a long pause")
        elif not CGEventTapIsEnabled(self.event_tap):
            self.recover_hotkey("hook was disabled")


def on_darwin_event(event_type, event):
    """Read physical Fn transitions, which pynput does not expose as a Key."""
    global fn_held
    # Navigation keys can also carry the Fn flag; only keycode 63 is Fn itself.
    if (not USE_FN or event_type != kCGEventFlagsChanged
            or CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode) != 63):
        return event

    held = bool(CGEventGetFlags(event) & kCGEventFlagMaskSecondaryFn)
    if held != fn_held:
        fn_held = held
        if held:
            enqueue(audio_jobs, start_recording)
        else:
            enqueue(audio_jobs, stop_recording_and_transcribe)
    return event


def on_press(key):
    """Cancel without allowing another start until Fn is released."""
    if key == keyboard.Key.esc and (fn_held or is_recording):
        enqueue(audio_jobs, cancel_recording)
