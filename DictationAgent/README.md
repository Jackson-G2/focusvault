# Vaulty dictation worker

The packaged macOS app starts the following interpreter and bundled entry point directly.

~~~text
~/.local/share/whisperflow-cohere/bin/python -u <app>/Contents/Resources/DictationAgent/service.py
~~~

## Prerequisites

Both engines use numpy, sounddevice/PortAudio, scipy, pynput and PyObjC (Quartz, AppKit and ApplicationServices). Local transcription also needs Apple Silicon, mlx-audio and the cached nativ-community/cohere-transcribe-2.0-4bit model. API transcription uses requests. The worker forces Hugging Face offline mode and never downloads weights during use.

Grant microphone and Accessibility permissions to the host as directed by macOS. Only one Vaulty worker can acquire the runtime lock in the user's Library/Application Support/Vaulty/Dictation folder. The optional --state-dir argument supplies an isolated lock directory for tests.

## Capture and delivery

The native app sends `start`, `finish` or `cancel` commands, one per line on stdin. Local mode also accepts `pad-start`, `pad-finish` and `pad-cancel` for the editable draft. The bar, pad and physical Fn key share one serial capture queue. One input cannot finish another's recording. Pad cancellation is owner-specific; Escape cancels any recording. The listener repairs disabled event taps and discards interrupted holds after wake. Recording is capped at 180 seconds. The inference queue holds up to three waiting recordings.

Inference and model construction share one inference thread. The selected backend reads a temporary mono WAV at 16 kHz. The local backend retries a Metal out-of-memory error once using the CPU. Personal dictionary replacements take effect on the next dictation. Bar and Fn results are returned to the native app and copied for insertion. A change of foreground application leaves the result on the clipboard. Pad recordings and results carry `pad: true` on the private pipe and bypass clipboard and paste entirely.

## Standalone meter

Vaulty's own worker already sends measured levels on its status pipe. For a separate local WhisperFlow listener, `standalone-meter.patch` targets the matching Cohere `whisperflow.py` in `~/.local/share/whisperflow`, **not** the bundled script. Installing Vaulty alone does not change that listener. Back up the standalone script and check patch compatibility before opting in. Copy `voice_meter.py` alongside the standalone script, apply the patch there and restart that listener and Vaulty. Do not enable a second Fn owner.

Vaulty opens `.vaulty-levels` (a 0600 named pipe in the private 0700 standalone directory). The listener writes one byte per 50 ms block without blocking: `1` is silence, `255` is full scale, and `0` ends capture. The pipe stores no audio, words or history. If Vaulty is closed, dictation continues without the meter. Older listeners can still show recording status via Core Audio.

## IPC and storage

The native process owns the worker and consumes its private JSONL stdout stream. Status frames contain state and a short message. Heartbeats repeat status every five seconds. Actionable setup failures can include requiresAction. Separate frames carry microphone level during capture or the finished transcript and duration. The native app owns history retention. Only the private pipe receives transcripts. Third-party library output and native diagnostics are redirected to the null device.

Temporary WAVs are deleted on completion and handled exceptions. Abrupt process termination during transcription can leave a file in the OS temporary directory. The worker exits if its parent disappears. The native supervisor bounds status framing, checks heartbeat and stall deadlines, and backs off before restarting an unexpectedly failed child.

See [Speech to Text](../DICTATION.md) for user controls and verification.
