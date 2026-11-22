# Local dictation in Vaulty

The Tools card owns an optional local Qwen/Qwen3-ASR-1.7B worker. Start loads the
model; hold Fn to record, release to transcribe/paste, and Esc cancels. Stop
releases the worker/model. It is off by default and remembers an explicit Start
or Stop across Vaulty launches. It does not install a login agent.

## Ownership and dependencies

The packaged app resolves `Contents/Resources/DictationAgent/service.py`, never a
source-tree fallback. This Mac's existing `~/miniconda3/envs/mega-asr/bin/python`
and downloaded model cache are required. No dependencies or model weights are
downloaded automatically (`HF_HUB_OFFLINE=1`). This is a local integration, not a
self-contained Python/MLX distribution for other Macs.

Stop the terminal/tmux WhisperFlow instance before enabling Vaulty dictation so
only one Fn listener owns recordings and paste. The application must have macOS
microphone and Accessibility permissions. Keep the native permission prompts
user-controlled; tests must not accept them automatically.

## Health and resource policy

The native controller owns one child, drains both output streams and retains at
most 16 KiB of status framing. Only state/message JSON is accepted. No transcript
history or growing diagnostic log is retained by the controller. The worker's
heartbeat is every five seconds; the native health timer also runs every five
seconds (with tolerance) and stops completely while dictation is off.

A missing heartbeat for 20 seconds or a stuck starting/transcribing operation for
120 seconds triggers recovery. Recording is capped at 180 seconds. After wake,
the controller gives the worker one heartbeat grace period; the Python listener
also repairs disabled event taps and resets interrupted Fn holds. Recovery waits
for the owned child to exit before launching another, retries after 2/4/8 seconds,
and then displays Failed instead of looping forever. Stop cancels pending retries.
A healthy minute replenishes the retry budget. A retained child that ignores
termination is killed only after verifying that exact owned Process is still
running; no unrelated PID/name/port is searched or killed.

The monitor is lightweight, but a warm 1.7B model necessarily occupies memory.
Off releases that allocation. Do not describe the loaded model as memory-free or
claim measured full-app idle costs without profiling the installed app.

## Verification

- `swift build --product vaulty-app`
- `.build/debug/vaulty-app --dictation-self-test <isolated-scratch-directory>`
- `python3 -m unittest scripts.test_dictation_agent -v`
- Package into an inactive `VAULTY_DIST_DIR` before considering installation.

The native self-test uses isolated preferences and a fixture Python subprocess,
not microphone input or real paste. It exercises readiness, duplicate suppression,
verified Stop/Restart, stubborn-worker shutdown, missing-heartbeat recovery,
cancelled retries and a bounded crash loop. These fixtures do not prove physical
Fn, TCC permissions, accuracy or lid-close/wake behavior. Live handover needs a
verified app install, stopping the exact old tmux worker, and a user Fn/speech test.
