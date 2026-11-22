// Native account helper: stdout is one bounded, secret-free final JSON response.
import { ownModels } from './models.mjs';
import { ownerLock } from './platform.mjs';
import { MODEL, THINKING, AuthFailure, parseAuthArguments, parseAuthInput, createProgressWriter, runAuthSession, safeAuthError } from './auth-session.mjs';

const controller = new AbortController();
const cancel = () => controller.abort(new DOMException('Cancelled', 'AbortError'));
process.on('SIGINT', cancel);
process.on('SIGTERM', cancel);
const timer = setTimeout(() => controller.abort(new DOMException('Timed out', 'TimeoutError')), 180000);
let release, models, credentials, progress, configured = false;
try {
  const options = parseAuthArguments(process.argv.slice(2), { native: true });
  const text = await new Promise((resolve, reject) => {
    let input = '';
    const abort = () => { cleanup(); process.stdin.pause(); reject(controller.signal.reason); };
    const data = chunk => { input += chunk; if (Buffer.byteLength(input) > 4096) { cleanup(); process.stdin.pause(); reject(new AuthFailure('invalid_input', 'Invalid account-helper input.')); } };
    const end = () => { cleanup(); resolve(input); };
    const error = () => { cleanup(); reject(new AuthFailure('invalid_input', 'Could not read account-helper input.')); };
    function cleanup() { process.stdin.off('data', data); process.stdin.off('end', end); process.stdin.off('error', error); controller.signal.removeEventListener('abort', abort); }
    process.stdin.setEncoding('utf8'); process.stdin.on('data', data); process.stdin.once('end', end); process.stdin.once('error', error);
    controller.signal.addEventListener('abort', abort, { once: true });
    if (controller.signal.aborted) abort();
  });
  const { mode } = parseAuthInput(text);
  if (mode === 'connect') {
    if (!options.progressFile || !options.nonce) throw new AuthFailure('invalid_input', 'Connect requires private progress output and a nonce.');
    progress = createProgressWriter(options.progressFile, options.nonce);
  } else if (options.progressFile || options.nonce) throw new AuthFailure('invalid_input', 'Progress output is only allowed for Connect.');
  controller.signal.throwIfAborted();
  release = await ownerLock(options.stateDir);
  ({ models, credentials } = ownModels(options.stateDir));
  // Disconnect must remain possible even if the owned credential is malformed.
  if (mode !== 'disconnect') configured = (await credentials.read('openai'))?.type === 'oauth';
  const response = await runAuthSession({ mode, stateDir: options.stateDir, models, credentials, signal: controller.signal, progress });
  console.log(JSON.stringify(response));
} catch (error) {
  const failure = safeAuthError(error, controller.signal);
  try { progress?.('error', { error: failure.error }); } catch {}
  console.log(JSON.stringify({ ok: false, configured, model: MODEL, thinking: THINKING, verified: false, ...failure }));
  process.exitCode = 1;
} finally {
  clearTimeout(timer);
  // Models.login races abort; allow provider finally to close its callback server.
  await new Promise(resolve => setImmediate(resolve));
  await models?.close?.();
  if (release) await release();
  process.off('SIGINT', cancel); process.off('SIGTERM', cancel);
}
