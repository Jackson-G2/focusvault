import { randomUUID } from 'node:crypto';
import { open, mkdir, chmod } from 'node:fs/promises';
import { constants, lstatSync, openSync, writeFileSync, closeSync, renameSync, unlinkSync } from 'node:fs';
import { dirname, isAbsolute, join } from 'node:path';
import { DEFAULT_STATE } from './options.mjs';
import { DEFAULT_MODEL as MODEL, DEFAULT_EFFORT as THINKING } from './model-selection.mjs';

export const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
export { MODEL, THINKING };
export class AuthFailure extends Error {
  constructor(code, message) { super(message); this.code = code; }
}
const invalid = () => new AuthFailure('invalid_input', 'Invalid account-helper input.');

// Caller holds the installation owner lock. Never consult any external credential store.
export async function installationLoginOptions(stateDir) {
  await mkdir(stateDir, { recursive: true, mode: 0o700 });
  await chmod(stateDir, 0o700);
  const path = join(stateDir, 'installation-id');
  let file;
  try {
    file = await open(path, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL | constants.O_NOFOLLOW, 0o600);
    await file.writeFile(`${randomUUID()}\n`);
    await file.sync();
  } catch (error) {
    if (error.code !== 'EEXIST') throw error;
  } finally { await file?.close(); }
  file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW);
  try {
    const stat = await file.stat();
    if (!stat.isFile() || (stat.mode & 0o777) !== 0o600 || stat.uid !== process.getuid() || stat.size > 64) {
      throw new AuthFailure('installation_id', 'The private installation identifier is invalid.');
    }
    const id = (await file.readFile('utf8')).trim();
    if (!UUID.test(id)) throw new AuthFailure('installation_id', 'The private installation identifier is invalid.');
    return { agentName: 'Vaulty', getDeviceId: () => id };
  } finally { await file.close(); }
}

export function parseAuthArguments(argv, { native = false } = {}) {
  const options = { stateDir: DEFAULT_STATE };
  const allowed = native ? ['--state-dir', '--progress-file', '--nonce'] : ['--state-dir'];
  const seen = new Set();
  for (let i = 0; i < argv.length; i += 2) {
    const flag = argv[i], value = argv[i + 1];
    if (!allowed.includes(flag) || seen.has(flag) || typeof value !== 'string' || !value || value.startsWith('--') || value.includes('\0')) throw invalid();
    seen.add(flag);
    if (flag === '--nonce') { if (!UUID.test(value)) throw invalid(); options.nonce = value; }
    else { if (!isAbsolute(value)) throw invalid(); options[flag === '--state-dir' ? 'stateDir' : 'progressFile'] = value; }
  }
  return options;
}

export function parseAuthInput(text) {
  if (Buffer.byteLength(text) > 4096) throw invalid();
  let input;
  try { input = JSON.parse(text); } catch { throw invalid(); }
  if (!input || Array.isArray(input) || typeof input !== 'object' || Object.keys(input).some(k => k !== 'mode') || !['connect', 'status', 'disconnect', 'verify'].includes(input.mode)) throw invalid();
  return input;
}

export function officialAuthorizationURL(value) {
  try {
    const url = new URL(value);
    return url.protocol === 'https:' && url.hostname === 'auth.openai.com' && !url.port && !url.username && !url.password && !url.hash && url.pathname === '/api/accounts/authorize' ? url.href : undefined;
  } catch { return undefined; }
}

export function createProgressWriter(path, nonce) {
  if (!isAbsolute(path) || !UUID.test(nonce)) throw invalid();
  const directory = lstatSync(dirname(path));
  if (!directory.isDirectory() || directory.isSymbolicLink() || (directory.mode & 0o077) || directory.uid !== process.getuid()) throw new AuthFailure('progress_file', 'Account progress requires a private directory.');
  return (status, extra = {}) => {
    if (!['starting', 'waiting_browser', 'exchanging', 'connected', 'error'].includes(status)) throw invalid();
    const payload = { nonce, status };
    if (status === 'waiting_browser') {
      const url = officialAuthorizationURL(extra.authorizationURL);
      if (!url) throw new AuthFailure('authorization_url', 'OpenAI supplied an unsupported authorization address.');
      payload.authorizationURL = url;
    }
    if (status === 'error') payload.error = String(extra.error || 'Account connection failed.').slice(0, 240);
    const temp = `${path}.${randomUUID()}.tmp`;
    let fd;
    try {
      fd = openSync(temp, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL | constants.O_NOFOLLOW, 0o600);
      writeFileSync(fd, JSON.stringify(payload));
      closeSync(fd); fd = undefined;
      renameSync(temp, path);
    } finally { if (fd !== undefined) closeSync(fd); try { unlinkSync(temp); } catch {} }
  };
}

// Non-TTY EOF is not cancellation: the automatic callback remains active until abort.
export function pendingManualPrompt({ signal }) {
  return new Promise((resolve, reject) => {
    const abort = () => { signal.removeEventListener('abort', abort); reject(signal.reason ?? new DOMException('Cancelled', 'AbortError')); };
    if (signal.aborted) abort();
    else signal.addEventListener('abort', abort, { once: true });
  });
}

export function safeAuthError(error, signal) {
  if (signal?.aborted || error?.name === 'AbortError' || error?.name === 'TimeoutError') {
    const timeout = signal?.reason?.name === 'TimeoutError' || error?.name === 'TimeoutError';
    return { errorCode: timeout ? 'timeout' : 'cancelled', error: timeout ? 'OpenAI account operation timed out. Please try again.' : 'OpenAI account operation cancelled.' };
  }
  if (error instanceof AuthFailure) return { errorCode: error.code, error: error.message };
  // Inspect only to classify; never return SDK messages (they can contain tokens or OAuth state).
  const message = String(error?.message || '');
  if (error?.code === 'EADDRINUSE' || /Port 1455 is in use/.test(message)) return { errorCode: 'callback_port_busy', error: 'Sign-in callback port 1455 is occupied. Cancel the other sign-in and try again.' };
  if (/device ID/.test(message)) return { errorCode: 'installation_id', error: 'OpenAI requires a valid private installation identifier.' };
  if (/Owner lock|owns this state|Momentum is busy/.test(message)) return { errorCode: 'state_busy', error: 'Momentum account state is busy. Try again when the other operation finishes.' };
  if (['EACCES', 'EPERM', 'ELOOP'].includes(error?.code)) return { errorCode: 'private_storage', error: 'Private account storage is not accessible.' };
  if (/state mismatch|callback|authorization|OAuth grant/.test(message)) return { errorCode: 'authorization_failed', error: 'OpenAI authorization was not accepted. Reconnect and complete the current sign-in.' };
  if (/token|credential/i.test(message) || error instanceof SyntaxError) return { errorCode: 'credential_failed', error: 'OpenAI account credentials could not be read or exchanged. Reconnect your account.' };
  if (/fetch|network|ECONN|ENOTFOUND/.test(message) || ['ECONNREFUSED', 'ENOTFOUND'].includes(error?.code)) return { errorCode: 'network_failed', error: 'OpenAI could not be reached. Check your connection and try again.' };
  return { errorCode: 'provider_failed', error: 'OpenAI account operation failed. Retry or reconnect your account.' };
}

export async function runAuthSession({ mode, stateDir, models, credentials, signal, progress = () => {}, prompt = pendingManualPrompt, notify = () => {} }) {
  const configured = async () => (await credentials.read('openai'))?.type === 'oauth';
  const result = (present, extra = {}) => ({ ok: true, configured: present, model: MODEL, thinking: THINKING, ...extra });
  if (mode === 'status') return result(await configured(), { verified: false, support: { provider: 'openai', authentication: 'oauth', presenceOnly: true } });
  if (mode === 'disconnect') { await credentials.delete('openai'); return result(false, { verified: false }); }
  if (mode === 'connect') {
    progress('starting');
    const options = await installationLoginOptions(stateDir);
    let notificationError;
    await models.login('openai', 'oauth', {
      signal,
      prompt: p => notificationError ? Promise.reject(notificationError) : prompt(p),
      notify: event => {
        // SDK invokes auth_url before its cleanup try/finally. Do not throw here.
        try {
          if (event.type === 'auth_url') {
            const url = officialAuthorizationURL(event.url);
            if (!url) throw new AuthFailure('authorization_url', 'OpenAI supplied an unsupported authorization address.');
            progress('waiting_browser', { authorizationURL: url });
            notify({ type: 'auth_url', url });
          } else if (event.type === 'progress') progress('exchanging');
        } catch (error) { notificationError = error; }
      },
    }, options);
    if (notificationError) throw notificationError;
    const present = await configured();
    if (!present) throw new AuthFailure('credential_failed', 'OpenAI did not save a separate account credential.');
    progress('connected');
    return result(true, { verified: false });
  }
  if (mode === 'verify') {
    if (!await configured()) throw new AuthFailure('not_connected', 'Connect your OpenAI account before testing it.');
    const model = models.getModel('openai', MODEL);
    if (!model) throw new AuthFailure('model_unavailable', 'GPT-6.2 Sol is unavailable in the installed model catalogue.');
    const response = await models.complete(model, { messages: [{ role: 'user', content: 'Reply with OK.', timestamp: Date.now() }] }, {
      signal, reasoningEffort: THINKING, maxTokens: 16384, timeout: 180000, maxRetries: 0,
    });
    if (requiresOpenAIReconnect(response)) throw new AuthFailure('reauth_required', 'OpenAI rejected this saved sign-in. Use Connect / switch account to sign in again.');
    if (response.stopReason === 'error' || response.stopReason === 'aborted' || !response.content?.some(part => part.type === 'text' && part.text?.trim())) throw new AuthFailure('verification_failed', 'OpenAI did not complete the live model connection test.');
    return result(true, { verified: true });
  }
  throw invalid();
}

export function requiresOpenAIReconnect(response) {
  return response?.stopReason === 'error' && /\b(?:invalid_grant|refresh_token_reused)\b/i.test(response.errorMessage ?? '');
}
