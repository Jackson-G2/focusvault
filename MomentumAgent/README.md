# Vaulty Momentum — Pi Durable backend

Working local runtime, not an always-on watcher. Pi Durable 1.2.0, pi-ai 1.2.0 and Chord 1.2.0 are pinned in package-lock.json. Local beta requires Node 26.4+ and /usr/bin/python3. Pi Durable remains experimental; pin upgrades and rerun recovery tests.

## Interface

`node agent.mjs` reads one JSON object from stdin until EOF and returns one JSON object on stdout. All messages/errors are bounded; no raw context, tokens or exception stacks are printed. The native bridge closes stdin after its request.

Request:

    {"requestId":"a8687c94-b76b-4fc0-b825-47b8f423f92a","mode":"checkin","limit":8}

Limit is an integer 1–8. IDs are UUIDs, normalised to lowercase. Unknown fields are rejected. A new request gets a new ID; only retry the same ID for the same logical request/mode/model. A settled duplicate returns the saved decision and original observedAt. Callers must reject stale saved decisions before actions.

Response includes ok, requestId, engine=pi-durable, reasoningMode=source-based|model, action={title,reason,minutes,sourcePath,sourceLine}, sources and observedAt. Failures return {ok:false,error} and nonzero exit status; unavailable data never means inactivity or task completion.

Flags: --state-dir PATH, --reasoning source-based|model, --model MODEL_ID. --fixture-root PATH is for isolated tests only and cannot be enabled through the JSON request.

## Source-based versus AI

Default source-based mode chooses a source-listed action without a model call. It prefers current adviser-register acceptance steps and unchecked career notes, with status explicitly unverified. Calendar rules are a fallback, never frontmatter or table headers. It reads a small relevant profile overview and bounded recent project conversation excerpts; raw tool payloads/private reasoning/credential configuration are excluded. Common credential patterns, email addresses and Australian phone numbers in text are redacted, but this is not a guarantee that all sensitive data is removed. Career references must resolve inside the approved career subtree; a symlinked career root is rejected. Fixed calendar/profile sources cannot traverse symlinks. Unrelated session titles and bodies are excluded.

AI is explicitly selected in Vaulty's mode menu or with --reasoning model. The model chooses a supplied reference and duration; final displayed title/reason are deterministically derived from that reference with an explicit unverified-status caveat, not free-form model assertions. Selected career/schedule/context excerpts go to the configured OpenAI subscription-backed model. It never imports Hermes/Pi rotating credentials, accepts API keys, reads ambient API-key environment variables or falls back to another provider/source mode after a requested AI failure. The native UI requests gpt-6.1-sol; actual entitlement/model access must be verified after login.

One-time, user-driven sign-in from an interactive terminal:

    node MomentumAgent/auth.mjs --login

For a packaged build:

    node "dist/momentum-preview/Vaulty.app/Contents/Resources/MomentumAgent/auth.mjs" --login

The script prints the official sign-in URL/code as needed. Follow that flow yourself; no password capture, automatic browser consent or copied tokens. --status reports credential presence only, not valid entitlement. --logout removes only Momentum's own credential. Optional --state-dir selects an isolated test store. No live OAuth sign-in or model inference was performed during this build.

## Ownership and durability

Default state: ~/Library/Application Support/Vaulty/Momentum/. Private directory, SQLite session/task/transcript data and optional openai-oauth.json; UI cache is ui-state.json. Credential files/database are owner-only. Source Life Doc and Hermes history remain read-only.

A Python flock helper enforces one active owner. It releases on parent death; stale PID guessing is unnecessary. A real Pi Harness conversation, native request admission dedup, typed Requests document and checkpointed task link each request to a durable outcome. A killed task retries its current source read on reopen; it does not reuse an old raw-context snapshot.

Fresh interactive requests supersede unfinished older requests before those older tasks reread context or call a model. In particular, switching from AI to source-based does not silently revive a cancelled AI request. Same-ID same-mode crash recovery is preserved. No notifications, mail/calendar mutations, blocker commands or general-purpose coding tools are exposed here.

The library's SQLite defaults cover process crashes, not a guarantee that the latest write survives power/host failure. These tests do not prove disk-corruption recovery. Sleeping devices cannot run checks; no automatic catch-up nudges exist in this slice.

## Tests

    npm ci --prefix MomentumAgent
    npm test --prefix MomentumAgent
    python3 -m unittest scripts.test_momentum_durability -v

17 Node tests cover real SQLite/conversation/task persistence, duplicate IDs, fresh rereads, SIGKILL recovery, exclusive ownership, input/output bounds, source boundaries, actual register/calendar/message extraction, current pi-ai SystemMessage format, credential isolation, no API-key/provider fallback and superseded model work. Four independent Python-driven tests exercise real child-process restart, deduplication, locking and SQLite inspection using the matching Node runtime. No model credential or live network is needed for these tests.

## Files

agent.mjs: stdin/JSON envelope.
backend.mjs: durable harness, task, cached outcomes, validated source selection.
platform.mjs + lock.py: owned process lock and bounded Python context bridge.
launch_group.py: private native bridge launcher, nonce-bound process-group readiness and bounded Node-version selection. The group isolates the request from Vaulty and its supervisor; native cancellation terminates descendants as well as the leader.
context.py: read-only, source-qualified career/calendar/profile/recent-project context.
models.mjs: OpenAI-only, isolated OAuth store and model action generation.
auth.mjs: explicit interactive setup/status/logout.
options.mjs: fixed CLI options/defaults.

No scheduler, login item, phone/browser/call sensor or automatic outreach is implemented by this runtime. Native Vaulty owns the focus clock, UI and any future permission/notification policy.
