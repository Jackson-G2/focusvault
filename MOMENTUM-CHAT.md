# Momentum: integrated Vaulty chat and tools

## Product

The Vaulty app has top-level Dashboard / Momentum navigation. Momentum contains persistent chat, a composer, independent background observation, Pause/Resume, and a Sources & rules sheet. The old manual Check in widget is not the product interaction.

Source is part of the Vaulty repository, not a separate Hermes plugin:
- `Sources/FocusVaultApp/VaultyWorkspaceView.swift`
- `MomentumChat{View,Model,Bridge,Transport,SelfTest}.swift`
- `MomentumSourceHealth.swift`, `MomentumToolsPanel.swift`
- `MomentumAgent/tool_service.py`, `chat-{agent,backend,tools}.mjs`
- Native activity, Calendar, scoped context and observation-policy adapters in `MomentumAgent/`.

Installed app: `/Applications/Vaulty.app` (the single Spotlight app).
Build into an inactive `VAULTY_DIST_DIR`, then inspect and apply `python3 scripts/install-current-app.py <verified-dist/Vaulty.app> --apply` for an authorized update. The installer preserves data/services and removes stale launchable copies; rollback archives live under `Updates.noindex`. A preview path alone is not an installed update.

## One data boundary

`tool_service.py` is the common read boundary used by the model, native Sources sheet and native observation integration. Each model tool returns:

`{schemaVersion:1, tool, status, observedAt, source, summary, coverage, warnings, recovery, data}`

Status is explicit: `ready`, `partial`, `unavailable`, `empty`, `hold`, or `verified`. A successfully read empty window is not an unavailable source; a non-foreground browser is not broken; unknown call/lock state is not free time. Agent prompts receive structured JSON and provenance, not raw shell output.

Seven fixed bounded tools:
1. `activity_now`: foreground app, input age, console lock/session, and current native focus/rule metadata when fresh.
2. `browser_active_tab`: host only; actual foreground or explicitly requested allowlisted browser. PID-addressed Apple Events avoid ambiguous duplicate Chrome instances. No launch, activation, automatic permission prompt, title or full-URL output.
3. `activity_window`: private sample-and-hold timeline, observed/uncovered seconds, gaps and sample count. No retrospective Screen Time claims, sleep backfill or restart bridging.
4. `vaulty_productivity`: pre-existing allowlisted-app minutes, separate from total activity; empty recent windows include the last stored day when known.
5. `read_context`: cleaned, bounded career/action-register/schedule/profile references and relevant user/assistant history. Citations retain source lines; source status/health and caps are explicit. Source-listed is not currently pending.
6. `calendar_context`: all selected existing accounts' owner calendars; read-only plan availability, complete coverage required for free/busy. Existing OAuth refresh uses granted scopes in memory; no new login, credential copies/persistence or scope upgrade. No titles, attendees or event bodies. Cache expires at the earliest upcoming event boundary or short freshness deadline; a single-owner refresh lock prevents duplicate work.
7. `interruption_context`: shared deterministic checks using fresh native state, real observations, complete Calendar coverage and a matching live issued episode. No model-supplied permission override. Rechecked before model generation and before persisting a proactive reply.

Read tools never begin observation. Calendar/reference reads may update their own private caches, never source documents/calendar state. Only the native lifecycle `observe` path writes activity samples. The GUI alone publishes native control state, so an old cancelled helper cannot overwrite a newer pause/rule revocation.

## Rules and lifecycle

Sources & rules → Personal focus provides a goal, 1–240 minutes, explicit YouTube-not-research consent, and an optional time-bounded no-call declaration. It does not start a blocking clock, change protection or fabricate an active timer. Unknown calls without the declaration hold; a known active call always holds. Expiry, pause, sleep, unavailable/partial Calendar coverage, locked/away state, working hours and cooldowns override consent.

The app-owned timer samples independently of the selected tab. Sleep starts a new observation identity on wake; no missed ticks are replayed. A persisted episode is issued only after sustained matching evidence, once per episode, with cooldown and reduced contact after ignored events. Node receives that exact event ID; a forged/stale/unmatched/fixture episode cannot authorize live delivery. Native stop/pause/revocation invalidates delivery context. No desktop notifications or forced focus are sent; unread messages use the existing tab/dock badge.

## Live findings

Live Calendar reads succeed across the three existing accounts and three owner calendars, with complete coverage. Native app/input/console observations work on this OS. `IOConsoleLocked` is an observed OS-dependent property; missing/non-boolean remains unknown, and a lock transition has not been forced during testing. PID-targeted Chrome reads work when the intended instance is foreground; background ambiguity is returned explicitly.

There is no reliable universal macOS call-state adapter. The tool therefore returns unknown rather than inventing availability. The explicit no-call declaration is labelled user-reported and expires. A browser outside the foreground and an empty recent productivity window are valid data conditions, not tool failures.

## Model boundary

Chat history is a private SQLite durable ledger with stable IDs/retry deduplication. The installed Pi AI SDK runs a bounded read-tool loop. This is not falsely labelled Pi Durable conversation persistence. Tools cannot write source files, send mail, change calendars or control privileged protection. User/assistant conversation text and concise tool receipts persist; raw tool bodies/private reasoning do not.

The global account cog opens native OpenAI account settings from either tab. Connect/switch starts the bundled OAuth helper, opens only the official `auth.openai.com` browser endpoint and receives the validated localhost callback automatically—no Terminal required. A stable private installation UUID and Vaulty agent name are supplied to the SDK. The account sheet supports status, cancellation, explicit live connection testing and removal of only Vaulty’s own sign-in. Errors are classified without exposing credential or callback values. The helper must close its callback listener on completion/cancellation. Tokens remain in the private isolated Vaulty store, never copied from Hermes.

Momentum on Mac has separate subscription and model selectors. The default is ChatGPT / Codex → GPT‑6.2 Sol with literal `reasoningEffort: 'xhigh'`; the phone companion and legacy action use this default. Claude uses the installed Claude Code subscription login without copying credentials or reading the Keychain directly. The selected provider receives the bounded conversation and any sources used in the reply, including when continuing an existing conversation. Claude turns use Claude Code programmatically with built-in tools disabled; the same Vaulty allowlist handles source requests. Anthropic can apply a separate programmatic usage allowance depending on the plan. No silent provider or model fallback; requests remain bounded and cancellable. The offline SDK transport test checks the actual outgoing model and `reasoning.effort`.

No API-key/provider fallback or canned assistant response. The user must complete the browser sign-in. Authenticated live inference is not claimed until a successful real test/chat occurs; local tools, OAuth setup/cancellation, SDK wire encoding and fixture conversation tests are distinct.

## Verification

- `make test source-check`: complete local research/Python/core/browser/backend regressions.
- `npm test --prefix MomentumAgent`: durable chat, schema/tool allowlists, bounded continuation, missing-auth retry, proactive initial/final guards.
- Native `--self-test`: state/cancellation/races, native rule publication, optional call declaration, pause/revocation and existing protection behavior.
- Packaged `--momentum-chat-live-smoke /tmp/vaulty-tools-ui`: real source/helper transport, all seven typed tool results, repeated native lifecycle observations into an isolated real timeline, Pause, and native tab/Send/Sources controls. Conversation replies in UI tests are labelled fixtures, not live AI.
- Real `createChatTools().execute(...)` exercised all seven tools with no mocked Python boundary; every output satisfied the versioned envelope and size limit.
- Actual native source-panel screenshot inspected for readability and status clarity.
- Packaged signature: `codesign --verify --deep --strict`.

Additional focused suites live under `scripts/test_momentum_{tool_service,context_quality,calendar,native_probe,monitor,activity_tools}.py`.
