# Vaulty local dictation runtime

The native app launches the **existing external interpreter**, without a shell:

```text
~/miniconda3/envs/mega-asr/bin/python -u <bundle>/DictationAgent/service.py
```

No arguments are required. `--state-dir PATH` overrides the lock directory for isolated tests. Default: `~/Library/Application Support/Vaulty/Dictation/runtime.lock`. Nonblocking `fcntl.flock` excludes a second Vaulty dictation child, closes on exit, and never deletes the lock inode or kills unrelated processes. This does not control or interrupt standalone WhisperFlow; avoid enabling both hotkey listeners together during normal use.

## External prerequisites

- macOS on Apple Silicon; a working `mega-asr` conda interpreter with `numpy`, `sounddevice`/PortAudio, `pynput`, PyObjC Quartz/ApplicationServices, `mlx_qwen3_asr`, and `scipy` for native-rate resampling.
- `Qwen/Qwen3-ASR-1.7B` weights and tokenizer **already in that interpreter/user's Hugging Face cache**. The service enforces `HF_HUB_OFFLINE=1`, `TRANSFORMERS_OFFLINE=1`, and disables Hub telemetry before dependency/model imports. It does not install dependencies or download models.
- Accessibility/Input Monitoring permissions for the actual host/interpreter and microphone permission. Trust is checked without prompting. An enabled real event tap plus completed `Session` construction are required before `ready`. Microphone opening is deferred to the first hold, so an idle `ready` is not a microphone-permission probe.
- macOS Fn shortcut preferences must not conflict. This service does not alter system preferences or request credentials.

`whisperflow.py` adapts the local WhisperFlow worker for bounded queues/capture, status callbacks, privacy, and cleanup. The build bundles `vocabulary.json` by default; keep a personal dictionary in the ignored `vocabulary.local.json` for local builds only. Hold physical Fn to record; release queues transcription and Cmd+V paste; Esc cancels that hold until a fresh release/press. Navigation keys carrying the Fn flag do not activate dictation. Clipboard contents are necessarily replaced when pasting.

## Protocol

Only JSONL status is written to stdout. Every event has exactly:

```json
{"state":"ready","message":"Hold Fn to dictate"}
```

A heartbeat adds only `"heartbeat":true`, every five seconds, repeating the **current** state/message. State values: `starting`, `ready`, `recording`, `transcribing`, `recovering`, `failed`. No timestamps, transcript fields, or `off` event. `message` is always a short fixed string, never raw exception text.

State is aggregated across model/hook readiness, active recording, outstanding transcription jobs, recovery, and latched operation failures. Completing one inference cannot report `ready` over another recording or queued inference. Hook recovery emits `recovering`, resets stale Fn, rearms the tap, and cancels interrupted audio on the audio worker before reporting healthy hook readiness. Failed hook rearming never reports `ready`. Mic/inference failures stay visible until a fresh hold; workers remain available to retry. Startup/import/trust/listener death errors emit `failed` and exit nonzero. A standalone model-load failure remains `failed` but allows a later hold to retry through the same inference worker.

The native supervisor owns heartbeat/stall deadlines, bounded restarts and UI. The child has one one-second listener health poll and one five-second heartbeat/parent-liveness check. A changed parent PID exits immediately (including blocked native workers), preventing orphan dictation after the GUI quits. SIGTERM/SIGINT stop the loop; process exit releases native resources and the lock. There is no autonomous restart loop or process scanning/killing here.

## Execution and privacy

All microphone discovery/open/start/stop/close operations run on one serial audio worker. Model construction and all inference/paste jobs run on one separate serial inference worker, preserving MLX thread affinity. Audio queue: 16 control jobs; transcription queue: 3 waiting recordings. Capture is capped at 180 seconds per recording. Overflow/capture errors emit `failed`, not unbounded buffering.

No transcript/history/log files are created. Transcript text exists only in inference memory and the clipboard/paste path. Temporary WAVs are deleted on normal completion and exceptions; abrupt process/OS termination during inference can leave a temporary WAV in the OS scratch directory. Both Python and native dependency stdout/stderr are redirected to `/dev/null`; the JSONL writer uses a separate descriptor. Errors are deliberately sanitized. `pbcopy` uses a fixed absolute executable, no shell, and a bounded timeout. Temporary audio is not stored in the state directory; its only persistent artifact is `runtime.lock`.

## Hardware-free verification

```sh
python3 -B scripts/test_dictation_agent.py
```

Tests use stdlib `unittest` mocks and isolated subprocess fixtures. They never create a real hotkey, mic, model session, clipboard write or paste. They cover protocol/privacy, parent death, lock exclusion/release, status overlap, Fn/Esc transitions, wake recovery, capture bounds, serial worker ordering, model/inference thread affinity, WAV cleanup, failures/retry, and paste contracts. These tests do not establish real microphone, physical-key, paste-permission, or lid-close/wake behavior. No app build/install or live hotkey test is needed to run them.
