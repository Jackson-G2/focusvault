# Vaulty phone companion

A private, installable web app for Momentum chat and opt-in push. It ships inside the existing Vaulty app; no OpenAI credentials leave the Mac. Both iPhone and Android are supported by the web UI.

## Setup

1. In Mac Vaulty: account cog → **Phone companion…**.
2. Connect Tailscale on Mac and phone to the same tailnet. This build does not turn Tailscale on, change tailnet ACLs or expose a public tunnel.
3. The Mac sheet discovers its private `.ts.net` address. Start the companion.
4. Enable private HTTPS using the sheet's copy-command button:
   `tailscale serve --bg http://127.0.0.1:48761`
   Follow Tailscale's HTTPS approval if prompted. This is Serve (tailnet only), not Funnel (public internet). Existing Serve routes should be reviewed before changing them.
5. Open that HTTPS address on the phone. Generate a pairing code in Vaulty; enter it and a device name on the phone. Codes are single-use and expire after five minutes.
6. On iPhone, use Safari → Share → Add to Home Screen, then open the installed app. iOS/iPadOS 16.4+ supports web push from home-screen apps. On Android, use the browser's install option.
7. In the phone's Device panel, explicitly enable notifications. Use Test notification; provider acceptance is not proof of handset delivery.

Tailscale was installed but stopped during implementation. No reachable phone URL or real handset push delivery has been verified yet.

## What is—and is not—running

- Server binds only `127.0.0.1:48761`. Tailscale Serve supplies the private HTTPS front end.
- Native Vaulty starts/stops its own companion child only when enabled, and remembers that choice across normal launches. Closing Vaulty stops its owned companion; Mac sleep/offline prevents new local work.
- Phone chat uses the same canonical Momentum ledger and isolated OpenAI sign-in with the Codex default (GPT-6.2 Sol, XHigh). The subscription and model selectors are on Mac. Failed requests retain their UUID for safe retry.
- No OpenAI login endpoint, arbitrary tool execution, focus/blocking controls, shell commands or arbitrary paths are exposed to the phone.
- Phone-generated replies may notify the requesting device if it opted in. Proactive notices are limited to fresh canonical proactive messages and another deterministic interruption check. Already acknowledged/held episodes stay quiet. This is not a new phone-only nudge policy and does not bypass Mac lock/away/meeting safeguards.
- No phone activity tracking or always-on cloud brain. Independent reminders while the Mac sleeps are not implemented.

## Privacy and security

- Local admin controls require a private bearer secret; no admin secret appears in logs or browser JavaScript. TLS-proxied requests cannot use the control API.
- Short-lived hashed pairing codes, global failed-attempt throttle, at most eight devices, hashed 30-day HttpOnly/SameSite=Strict sessions, Secure cookies on HTTPS, CSRF and exact Origin checks.
- Device revoke/logout removes sessions/subscriptions and gateway request/receipt records. It never deletes the Mac conversation or alters protection.
- Push subscriptions are restricted to known HTTPS Apple/Google/Mozilla endpoints with validated keys. Redirects are not followed. VAPID identity uses the configured server origin.
- Notifications always say “Momentum has a message” / “Open Vaulty to read it.” No conversation text or arbitrary click URL is sent.
- Service worker caches only public shell assets, never API responses or chat. The browser stores only a pending draft/request UUID until sent/discarded; no conversation history or auth tokens are stored in localStorage.
- State lives in `~/Library/Application Support/Vaulty/Companion`, directories 0700/files 0600. Canonical chat remains in the existing Momentum directory. Neither is bundled into the app.
- Push receipts deduplicate attempts; they are not handset delivery receipts. Failed sends are reported honestly and expired subscriptions are cleared.

## Development and verification

From the Vaulty repository:

- `npm ci --prefix Companion`
- `npm test --prefix Companion`
- `node --test scripts/test_companion_bridge.mjs scripts/test_companion_integration.mjs`
- `npm test --prefix MomentumAgent`
- `swift build --product vaulty-app` and `.build/debug/vaulty-app --self-test`
- `.build/debug/vaulty-app --momentum-chat-ui-smoke /tmp/vaulty-phone-native`

`node scripts/companion-ui-fixture.mjs` runs an isolated local browser QA server on 48762. Its replies are explicitly labelled fixtures; it never runs a model or sends an external push. Stop it after testing. Production CLI has no fixture switch.

Browser QA covered real pairing, HttpOnly session visibility, 390px layout, message submission and canonical API handling, service-worker control and no retained local history after success. Native tests cover an isolated real server start/pair/stop and the settings sheet. Push encryption/endpoint/consent/gating tests use real crypto and stubbed transport; actual iPhone/Android permission, private HTTPS reachability and vendor-to-phone delivery still require the user's device.
