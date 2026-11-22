import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, readFile, writeFile, stat, readdir, rm, chmod } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createServer } from 'node:net';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { randomUUID } from 'node:crypto';
import { openaiProvider } from '@earendil-works/pi-ai/providers/openai';
import { createModels } from '@earendil-works/pi-ai/models';
import { ownModels } from '../models.mjs';
import { installationLoginOptions, parseAuthInput, parseAuthArguments, pendingManualPrompt, safeAuthError, officialAuthorizationURL, createProgressWriter, runAuthSession } from '../auth-session.mjs';
const fixture = async t => { const dir = await mkdtemp(join(tmpdir(), 'vaulty-auth-test-')); await chmod(dir, 0o700); t.after(() => rm(dir, { recursive: true, force: true })); return dir; };

test('stable exclusive private installation UUID is passed as SDK fourth options', async t => {
  const dir = await fixture(t);
  const first = await installationLoginOptions(dir), second = await installationLoginOptions(dir);
  assert.equal(first.getDeviceId(), second.getDeviceId());
  assert.match(first.getDeviceId(), /^[0-9a-f-]{36}$/);
  assert.equal((await stat(join(dir, 'installation-id'))).mode & 0o777, 0o600);
  let saved;
  const credentials = { read: async () => saved, modify: async (id, fn) => { assert.equal(id, 'openai'); saved = await fn(saved); return saved; } };
  const models = createModels({ credentials, authContext: { env: async () => undefined, fileExists: async () => false } });
  const provider = openaiProvider();
  provider.auth.oauth = { ...provider.auth.oauth, login: async (interaction, options) => {
    assert.equal(options.agentName, 'Vaulty');
    assert.equal(options.getDeviceId(), first.getDeviceId());
    return { type: 'oauth' };
  } };
  models.setProvider(provider);
  const response = await runAuthSession({ mode: 'connect', stateDir: dir, models, credentials, signal: new AbortController().signal });
  assert.equal(response.configured, true); assert.equal(response.verified, false);
});

test('invalid inputs and unsafe authorization addresses are rejected without echoing paths', () => {
  for (const text of ['null', '[]', '{}', '{"mode":"status","path":"secret"}', '{"mode":"invalid"}', 'x'.repeat(4097)]) assert.throws(() => parseAuthInput(text), /Invalid account-helper input/);
  for (const args of [['--model', '/private/secret'], ['--fixture-root', '/secret'], ['--state-dir', 'relative'], ['--nonce', 'invalid'], ['--state-dir'], ['--state-dir', '/a', '--state-dir', '/b']]) assert.throws(() => parseAuthArguments(args, { native: true }), /Invalid account-helper input/);
  for (const url of ['http://auth.openai.com/api/accounts/authorize', 'https://auth.openai.com.evil/api/accounts/authorize', 'https://auth.openai.com/authorize', 'https://user@auth.openai.com/api/accounts/authorize']) assert.equal(officialAuthorizationURL(url), undefined);
});

test('non-TTY manual prompt stays pending until signal cancellation', async () => {
  const controller = new AbortController(); let settled = false;
  const pending = pendingManualPrompt({ signal: controller.signal });
  pending.catch(() => { settled = true; });
  await new Promise(resolve => setTimeout(resolve, 20)); assert.equal(settled, false);
  controller.abort(); await assert.rejects(pending, { name: 'AbortError' });
});

test('status is presence only; disconnect deletes only owned OpenAI OAuth and never copies credentials', async t => {
  const dir = await fixture(t);
  await writeFile(join(dir, 'openai-oauth.json'), JSON.stringify({ type: 'oauth', access: 'test-only-not-a-token', refresh: 'test-only' }), { mode: 0o600 });
  await writeFile(join(dir, 'other-account.json'), 'unchanged');
  const { credentials } = ownModels(dir);
  const models = new Proxy({}, { get: () => { throw new Error('Status must never use models or network'); } });
  const status = await runAuthSession({ mode: 'status', credentials, models });
  assert.equal(status.configured, true); assert.equal(status.support.presenceOnly, true); assert.equal(status.verified, false);
  assert.equal(JSON.stringify(status).includes('test-only'), false);
  const disconnected = await runAuthSession({ mode: 'disconnect', credentials, models });
  assert.equal(disconnected.configured, false);
  assert.equal(await readFile(join(dir, 'other-account.json'), 'utf8'), 'unchanged');
  assert.deepEqual(await readdir(dir), ['other-account.json']);
});

test('explicit verification uses default model and no user context or tools', async () => {
  let called = false;
  const models = {
    getModel: (provider, id) => { assert.equal(provider, 'openai'); assert.equal(id, 'gpt-6.2-sol'); return { id }; },
    complete: async (model, context, options) => {
      called = true; assert.deepEqual(Object.keys(context), ['messages']);
      assert.equal(context.messages.length, 1); assert.equal(context.messages[0].content, 'Reply with OK.');
      assert.equal(options.reasoningEffort, 'xhigh'); assert.equal(options.maxTokens, 16384); assert.equal(options.timeout, 180000); assert.equal(options.maxRetries, 0);
      assert.equal('tools' in context, false);
      return { stopReason: 'stop', content: [{ type: 'text', text: 'OK' }] };
    },
  };
  const response = await runAuthSession({ mode: 'verify', models, credentials: { read: async () => ({ type: 'oauth' }) }, signal: new AbortController().signal });
  assert.equal(called, true); assert.equal(response.verified, true);
  await assert.rejects(runAuthSession({ mode: 'verify', models: { getModel: () => undefined }, credentials: { read: async () => ({ type: 'oauth' }) } }), /unavailable/);
});

test('safe error classification never returns SDK secrets', () => {
  const secret = 'secret-token user@example.com https://auth.openai.com/?state=private';
  for (const prefix of ['token request failed', 'fetch failed', 'OAuth state mismatch', 'unknown']) {
    const result = safeAuthError(new Error(`${prefix} ${secret}`));
    assert.equal(JSON.stringify(result).includes(secret), false); assert.ok(result.error.length <= 240);
  }
  assert.equal(safeAuthError(new Error('Port 1455 is in use')).errorCode, 'callback_port_busy');
});

test('private atomic progress protocol preserves nonce and removes URL from terminal states', async t => {
  const dir = await fixture(t), path = join(dir, 'progress.json'), nonce = randomUUID();
  const progress = createProgressWriter(path, nonce);
  progress('starting'); assert.deepEqual(JSON.parse(await readFile(path)), { nonce, status: 'starting' });
  progress('waiting_browser', { authorizationURL: 'https://auth.openai.com/api/accounts/authorize?state=test-only' });
  assert.equal(JSON.parse(await readFile(path)).nonce, nonce); assert.equal((await stat(path)).mode & 0o777, 0o600);
  progress('exchanging'); assert.deepEqual(Object.keys(JSON.parse(await readFile(path))).sort(), ['nonce', 'status']);
  progress('connected'); progress('error', { error: 'Cancelled.' });
  assert.deepEqual(JSON.parse(await readFile(path)), { nonce, status: 'error', error: 'Cancelled.' });
  assert.throws(() => progress('waiting_browser', { authorizationURL: 'https://evil.example/' }));
});

test('real installed SDK previously rejects missing device ID', async () => {
  await assert.rejects(openaiProvider().auth.oauth.login({ signal: new AbortController().signal, notify: () => {}, prompt: pendingManualPrompt }, {}), /device ID/);
});

async function bindCallbackPort() {
  const server = createServer();
  await new Promise((resolve, reject) => { server.once('error', reject); server.listen(1455, '127.0.0.1', resolve); });
  return server;
}
const close = server => new Promise(resolve => server.close(resolve));
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));

test('real native helper reaches SDK authorization progress with EOF, then SIGTERM cleans port 1455', { timeout: 12000 }, async t => {
  let probe;
  try { probe = await bindCallbackPort(); } catch (error) { if (error.code === 'EADDRINUSE') return t.skip('Existing callback login owns port 1455; left untouched.'); throw error; }
  await close(probe);
  const dir = await fixture(t), progressFile = join(dir, 'progress.json'), nonce = randomUUID();
  const child = spawn(process.execPath, [fileURLToPath(new URL('../auth-ui.mjs', import.meta.url)), '--state-dir', dir, '--progress-file', progressFile, '--nonce', nonce], { stdio: ['pipe', 'pipe', 'pipe'] });
  t.after(() => { if (child.exitCode === null) child.kill('SIGTERM'); });
  let stdout = '', stderr = '';
  child.stdout.on('data', chunk => { stdout += chunk; }); child.stderr.on('data', chunk => { stderr += chunk; });
  const exited = new Promise(resolve => child.once('exit', (code, signal) => resolve({ code, signal })));
  child.stdin.end(JSON.stringify({ mode: 'connect' }));
  let ready = false;
  for (let i = 0; i < 160; i++) {
    try {
      const progress = JSON.parse(await readFile(progressFile));
      if (progress.status === 'waiting_browser') {
        assert.equal(progress.nonce, nonce);
        const url = new URL(progress.authorizationURL);
        assert.equal(url.origin, 'https://auth.openai.com'); assert.equal(url.pathname, '/api/accounts/authorize');
        assert.equal(url.searchParams.get('agent_name_hint'), 'Vaulty');
        const id = (await installationLoginOptions(dir)).getDeviceId();
        assert.equal(url.searchParams.get('ext_agent_host_id'), `urn:uuid:${id}`);
        ready = true; break;
      }
      if (progress.status === 'error') break;
    } catch (error) { if (error.code !== 'ENOENT') throw error; }
    await delay(40);
  }
  assert.equal(ready, true, 'Installed SDK authorization URL reached without browser or token exchange');
  await delay(100); assert.equal(child.exitCode, null, 'stdin EOF did not cancel manual prompt');
  child.kill('SIGTERM');
  const outcome = await exited; assert.equal(outcome.code, 1); assert.equal(outcome.signal, null);
  const result = JSON.parse(stdout.trim()); assert.equal(result.errorCode, 'cancelled'); assert.equal(result.configured, false);
  assert.equal(stderr, ''); assert.equal(stdout.includes('https://'), false); assert.equal(stdout.includes('state='), false);
  const final = JSON.parse(await readFile(progressFile)); assert.equal(final.status, 'error'); assert.equal('authorizationURL' in final, false);
  assert.equal((await readdir(dir)).includes('openai-oauth.json'), false);
  const released = await bindCallbackPort(); await close(released);
});

test('occupied callback port is classified and existing listener is never killed', { timeout: 5000 }, async t => {
  let server;
  try { server = await bindCallbackPort(); } catch (error) { if (error.code === 'EADDRINUSE') return t.skip('Existing callback listener untouched.'); throw error; }
  t.after(() => close(server));
  const dir = await fixture(t), { models, credentials } = ownModels(dir);
  try {
    await runAuthSession({ mode: 'connect', stateDir: dir, models, credentials, signal: new AbortController().signal });
    assert.fail('Expected occupied port rejection');
  } catch (error) { assert.equal(safeAuthError(error).errorCode, 'callback_port_busy'); }
  assert.equal(server.listening, true);
});

test('native status, malformed-credential disconnect and invalid input emit bounded final protocol', async t => {
  const dir = await fixture(t);
  async function invoke(input, extra = []) {
    const child = spawn(process.execPath, [fileURLToPath(new URL('../auth-ui.mjs', import.meta.url)), '--state-dir', dir, ...extra], { stdio: ['pipe', 'pipe', 'pipe'] });
    let stdout = '', stderr = '';
    child.stdout.on('data', chunk => { stdout += chunk; }); child.stderr.on('data', chunk => { stderr += chunk; });
    const exited = new Promise(resolve => child.once('exit', code => resolve(code)));
    child.stdin.end(input);
    const code = await exited;
    assert.equal(stderr, ''); assert.equal(stdout.trim().split('\n').length, 1);
    return { code, result: JSON.parse(stdout) };
  }
  const status = await invoke('{"mode":"status"}');
  assert.equal(status.code, 0); assert.equal(status.result.configured, false); assert.equal(status.result.model, 'gpt-6.2-sol'); assert.equal(status.result.thinking, 'xhigh');
  assert.equal((await readdir(dir)).includes('installation-id'), false);
  await writeFile(join(dir, 'openai-oauth.json'), 'invalid credential test');
  const disconnected = await invoke('{"mode":"disconnect"}');
  assert.equal(disconnected.code, 0); assert.equal(disconnected.result.configured, false);
  const bad = await invoke('{"mode":"status","context":"private"}');
  assert.equal(bad.code, 1); assert.equal(bad.result.errorCode, 'invalid_input');
  const unknown = await invoke('{"mode":"status"}', ['--model', '/private/secret']);
  assert.equal(unknown.code, 1); assert.equal(unknown.result.errorCode, 'invalid_input');
  assert.equal(JSON.stringify(unknown.result).includes('/private/secret'), false);
});
