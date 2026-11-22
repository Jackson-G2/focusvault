// Explicit terminal setup only. Never launch a browser automatically.
import { createInterface } from 'node:readline/promises';
import { ownModels } from './models.mjs';
import { ownerLock } from './platform.mjs';
import { MODEL, THINKING, AuthFailure, parseAuthArguments, pendingManualPrompt, runAuthSession, safeAuthError } from './auth-session.mjs';
const controller = new AbortController();
const cancel = () => controller.abort(new DOMException('Cancelled', 'AbortError'));
process.on('SIGINT', cancel); process.on('SIGTERM', cancel);
const timer = setTimeout(() => controller.abort(new DOMException('Timed out', 'TimeoutError')), 180000);
let release, readline, models, credentials, configured = false;
try {
  const commands = { '--login': 'connect', '--status': 'status', '--logout': 'disconnect', '--verify': 'verify' };
  const mode = commands[process.argv[2]];
  if (!mode) throw new AuthFailure('invalid_input', 'Usage: auth.mjs --login|--status|--logout|--verify [--state-dir ABSOLUTE_PATH]');
  const options = parseAuthArguments(process.argv.slice(3));
  release = await ownerLock(options.stateDir);
  ({ models, credentials } = ownModels(options.stateDir));
  if (mode !== 'disconnect') configured = (await credentials.read('openai'))?.type === 'oauth';
  if (mode === 'connect' && process.stdin.isTTY) readline = createInterface({ input: process.stdin, output: process.stderr });
  const response = await runAuthSession({ mode, stateDir: options.stateDir, models, credentials, signal: controller.signal,
    prompt: readline ? p => readline.question('Paste the final browser callback URL, or wait for automatic sign-in:\n> ', { signal: p.signal }) : pendingManualPrompt,
    // Only the explicitly requested terminal login prints the official URL for manual opening.
    notify: event => { if (event.type === 'auth_url') console.error(`Open this official OpenAI sign-in address manually:\n${event.url}`); },
  });
  console.log(JSON.stringify(response));
} catch (error) {
  console.log(JSON.stringify({ ok: false, configured, model: MODEL, thinking: THINKING, verified: false, ...safeAuthError(error, controller.signal) }));
  process.exitCode = 1;
} finally {
  clearTimeout(timer); readline?.close();
  await new Promise(resolve => setImmediate(resolve));
  await models?.close?.();
  if (release) await release();
  process.off('SIGINT', cancel); process.off('SIGTERM', cancel);
}
