import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm, readFile, stat } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { randomUUID } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { chatRequest, ChatLedger, validateChatRequest, runChatLoop } from '../chat-backend.mjs';
import { createChatTools, validateToolCall } from '../chat-tools.mjs';
import { chatArguments } from '../chat-agent.mjs';

const model = { id: 'gpt-6.1-sol', api: 'openai-responses', provider: 'openai' };
const usage = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };
const assistant = (content, stopReason = 'stop') => ({ role: 'assistant', content, stopReason, timestamp: Date.now(), ...model, model: model.id, usage });
const answer = text => assistant([{ type: 'text', text }]);
const req = (text = 'Help me choose my next move') => ({ requestId: randomUUID(), mode: 'chat', text });
async function temporary(t) { const path = await mkdtemp(join(tmpdir(), 'momentum-chat-')); t.after(() => rm(path, { recursive: true, force: true })); return path; }
function mocked(complete, configured = true) {
  return { ownModels: () => ({ models: { checkAuth: async () => configured ? { type: 'oauth' } : undefined, getModel: () => model, complete } }) };
}

// Real SQLite and real existing owner.lock, no test-only in-memory persistence.
test('SQLite reopen: stable IDs, dedup, collision and atomic final turn', async t => {
  const stateDir = await temporary(t);
  let calls = 0;
  const hooks = mocked(async () => { calls++; return answer('Check which adviser step remains relevant, then choose a small move.'); });
  const request = req();
  const first = await chatRequest(request, { stateDir }, hooks);
  assert.equal(first.ok, true);
  assert.equal(first.messages.length, 2);
  const again = await chatRequest(request, { stateDir }, hooks);
  assert.deepEqual(again.messages, first.messages);
  assert.equal(calls, 1);
  const history = await chatRequest({ requestId: randomUUID(), mode: 'history' }, { stateDir }, hooks);
  assert.deepEqual(history.messages, first.messages);
  const collision = await chatRequest({ ...request, text: 'different' }, { stateDir }, hooks);
  assert.equal(collision.ok, false);
  assert.match(collision.error, /different content/);
  assert.equal(calls, 1);
  const ledger = new ChatLedger(join(stateDir, 'chat.sqlite'));
  assert.deepEqual(ledger.history(), first.messages);
  ledger.close();
  assert.equal((await stat(join(stateDir, 'chat.sqlite'))).mode & 0o777, 0o600);
});

test('missing auth persists user; retry same request after auth produces exactly one final', async t => {
  const stateDir = await temporary(t);
  let calls = 0;
  const complete = async () => { calls++; return answer('What result would you like to get today?'); };
  const request = req('What should I focus on today?');
  // Actual isolated ownModels with no credential file, not merely a fake missing check.
  const missing = await chatRequest(request, { stateDir });
  assert.equal(missing.configured, false);
  assert.equal(missing.ok, false);
  assert.match(missing.error, /Connect OpenAI.*account settings/);
  assert.deepEqual(missing.messages.map(m => m.role), ['user']);
  const retryMissing = await chatRequest(request, { stateDir }, mocked(complete, false));
  assert.equal(calls, 0);
  assert.deepEqual(retryMissing.messages, missing.messages);
  const retry = await chatRequest(request, { stateDir }, mocked(complete));
  assert.equal(retry.ok, true);
  assert.equal(retry.messages.length, 2);
  assert.equal(retry.messages[0].id, missing.messages[0].id);
  assert.equal(calls, 1);
});

test('status/history never generate; setup state is honest', async t => {
  const stateDir = await temporary(t);
  const hooks = mocked(() => { throw new Error('MUST NOT CALL'); }, false);
  for (const mode of ['status', 'history']) {
    const result = await chatRequest({ requestId: randomUUID(), mode }, { stateDir }, hooks);
    assert.equal(result.ok, false);
    assert.equal(result.configured, false);
    assert.deepEqual(result.messages, []);
    assert.deepEqual(result.toolRuns, []);
    assert.match(result.error, /Connect OpenAI.*account settings/);
  }
});

test('real installed tool result wire shape, pipe-separated provider IDs, ephemeral reasoning/raw bodies', async t => {
  const stateDir = await temporary(t);
  let executions = 0, calls = 0;
  const tools = await createChatTools({}, { readContext: async () => { executions++; return { status: 'observed', candidates: [{ text: 'PRIVATE_TOOL_BODY_SENTINEL', status: 'unverified' }] }; } });
  const providerId = 'call_123|fc_123+/=';
  const hooks = { ...mocked(async (_model, context) => {
    calls++;
    assert.equal(context.tools.some(x => x.name === 'read_context'), true);
    if (calls === 1) return assistant([{ type: 'thinking', thinking: 'PRIVATE_REASONING_SENTINEL' }, { type: 'toolCall', id: providerId, name: 'read_context', arguments: { limit: 4 } }], 'toolUse');
    const result = context.messages.at(-1);
    assert.equal(result.role, 'toolResult');
    assert.equal(result.toolCallId, providerId);
    assert.equal(result.toolName, 'read_context');
    assert.equal(result.isError, false);
    assert.equal(typeof result.timestamp, 'number');
    assert.deepEqual(Object.keys(result).sort(), ['role','toolCallId','toolName','content','isError','timestamp'].sort());
    assert.match(result.content[0].text, /PRIVATE_TOOL_BODY/);
    return answer('The register lists a step, but completion is unverified. Is it still relevant?');
  }), createChatTools: async () => tools };
  const request = req();
  const result = await chatRequest(request, { stateDir }, hooks);
  assert.equal(result.ok, true);
  assert.equal(executions, 1);
  assert.deepEqual(result.toolRuns.map(x => [x.name, x.status]), [['read_context', 'ok']]);
  assert.equal(JSON.stringify(result).includes('PRIVATE_'), false);
  const disk = (await readFile(join(stateDir, 'chat.sqlite'))).toString('utf8');
  assert.equal(disk.includes('PRIVATE_REASONING_SENTINEL'), false);
  assert.equal(disk.includes('PRIVATE_TOOL_BODY_SENTINEL'), false);
  const again = await chatRequest(request, { stateDir }, hooks);
  assert.deepEqual(again.toolRuns, result.toolRuns);
  assert.equal(calls, 2);
});

test('invalid tool names/args are rejected before execution, bounded receipts only', async t => {
  const stateDir = await temporary(t);
  const base = await createChatTools();
  let executions = 0, turns = 0;
  const tools = { definitions: base.definitions, execute: async () => { executions++; return {}; } };
  const hooks = { ...mocked(async (_model, context) => {
    turns++;
    if (turns === 1) return assistant([
      { type: 'toolCall', id: 'a', name: 'shell', arguments: { command: 'rm -rf /' } },
      { type: 'toolCall', id: 'b', name: 'activity_window', arguments: { minutes: 1441 } },
      { type: 'toolCall', id: 'c', name: 'read_context', arguments: { path: '/private' } },
    ], 'toolUse');
    for (const result of context.messages.slice(-3)) assert.equal(result.isError, true);
    return answer('Those tools were rejected; I cannot infer activity from missing evidence.');
  }), createChatTools: async () => tools };
  const result = await chatRequest(req(), { stateDir }, hooks);
  assert.equal(result.ok, true);
  assert.equal(executions, 0);
  assert.deepEqual(result.toolRuns.map(r => r.name), ['rejected_tool', 'activity_window', 'read_context']);
  assert.equal(JSON.stringify(result).includes('rm -rf'), false);
  for (const args of [{ minutes: true }, { minutes: 0 }, { minutes: 1.1 }, { minutes: '4' }, { minutes: 1, path: '/tmp' }]) assert.throws(() => validateToolCall({ type: 'toolCall', id: 'x', name: 'activity_window', arguments: args }, base.definitions));
});

test('four model turns maximum, no canned fallback on failure, request remains retryable', async t => {
  const stateDir = await temporary(t);
  const base = await createChatTools();
  let turns = 0;
  const hooks = { ...mocked(async () => { turns++; return assistant([{ type: 'toolCall', id: `call_${turns}`, name: 'read_context', arguments: {} }], 'toolUse'); }), createChatTools: async () => ({ definitions: base.definitions, execute: async () => ({ status: 'unknown' }) }) };
  const request = req();
  const result = await chatRequest(request, { stateDir }, hooks);
  assert.equal(turns, 4);
  assert.equal(result.ok, false);
  assert.deepEqual(result.messages.map(x => x.role), ['user']);
  assert.match(result.error, /couldn’t finish.*retry/);
  const retried = await chatRequest(request, { stateDir }, mocked(async () => answer('I need more context. What would help right now?')));
  assert.equal(retried.ok, true);
  assert.equal(retried.messages.length, 2);
});

test('last 60 messages retained and prompt bounded to 24000 chars', async t => {
  const stateDir = await temporary(t);
  const ledger = new ChatLedger(join(stateDir, 'chat.sqlite'));
  for (let i = 0; i < 45; i++) {
    const request = validateChatRequest(req(String(i) + 'x'.repeat(1900)));
    ledger.admit(request);
    ledger.complete(request, 'a'.repeat(3900));
  }
  const history = ledger.history();
  assert.equal(history.length, 60);
  ledger.close();
  const reopened = new ChatLedger(join(stateDir, 'chat.sqlite'));
  assert.deepEqual(reopened.history(), history);
  reopened.close();
  await runChatLoop({ models: { complete: async (_, context) => {
    const chars = context.messages.slice(1).reduce((n, m) => n + (typeof m.content === 'string' ? m.content.length : m.content[0].text.length), 0);
    assert.ok(chars <= 24000);
    return answer('A bounded reply');
  } }, model, history, request: req(), tools: { definitions: [], execute: async () => {} }, onReceipt: () => {} });
});

test('proactive refreshes evidence and FAILS CLOSED on unknown/hold without model inference', async t => {
  const stateDir = await temporary(t);
  const base = await createChatTools();
  const names = [];
  const tools = { definitions: base.definitions, execute: async call => { names.push(call.name); return call.name === 'interruption_context' ? { status: 'hold', mayInterrupt: false, reasons: ['unknown'] } : { candidates: [] }; } };
  const hooks = { ...mocked(async () => { assert.fail('No model inference allowed on held evidence'); }), createChatTools: async () => tools };
  const result = await chatRequest({ requestId: randomUUID(), mode: 'proactive' }, { stateDir }, hooks);
  assert.equal(result.ok, false);
  assert.match(result.error, /held/);
  assert.deepEqual(names, ['read_context', ...(base.definitions.some(t => t.name === 'calendar_context') ? ['calendar_context'] : []), 'interruption_context']);
  assert.equal(result.messages.length, 0);
  assert.equal(result.toolRuns.at(-1).status, 'hold');
});

test('proactive draft is persisted only after a second fresh verified delivery check', async t => {
  for (const deliveryAllowed of [true, false]) {
    const stateDir = await temporary(t);
    const base = await createChatTools();
    let checks = 0;
    const tools = { definitions: base.definitions, execute: async call => {
      if (call.name !== 'interruption_context') return {};
      const free = ++checks === 1 || deliveryAllowed;
      return { status: free ? 'verified' : 'hold', mayInterrupt: free, reasons: free ? [] : ['call_active'], observedAt: new Date().toISOString() };
    } };
    const hooks = { ...mocked(async () => answer('Fixture verified proactive reply')), createChatTools: async () => tools };
    const result = await chatRequest({ requestId: randomUUID(), mode: 'proactive' }, { stateDir }, hooks);
    assert.equal(checks, 2);
    assert.equal(result.ok, deliveryAllowed);
    assert.equal(result.messages.length, deliveryAllowed ? 1 : 0);
  }
});

test('request and CLI boundaries; no request fixture/tool path injection', () => {
  const id = randomUUID();
  for (const value of [null, [], {}, { requestId: 'bad', mode: 'chat', text: 'x' }, { requestId: id, mode: 'chat' }, { requestId: id, mode: 'chat', text: 'x'.repeat(2001) }, { requestId: id, mode: 'status', text: 'x' }, { requestId: id, mode: 'chat', text: 'x', fixtureRoot: '/tmp' }, { requestId: id, mode: 'checkin', text: 'x' }]) assert.throws(() => validateChatRequest(value));
  assert.equal(chatArguments(['--fixture-root', './test/fixtures', '--model', 'gpt-6.1-sol']).fixtureRoot, resolve('test/fixtures'));
  for (const args of [['--shell','x'], ['--model','evil/path'], ['--state-dir'], ['--model','x','--model','y']]) assert.throws(() => chatArguments(args));
});

test('CLI JSON wire contract with explicit fixture root and fresh isolated missing auth', async t => {
  const stateDir = await temporary(t);
  const request = req('A real top-level chat message');
  const result = spawnSync(process.execPath, [resolve('chat-agent.mjs'), '--state-dir', stateDir, '--model', 'gpt-6.1-sol', '--fixture-root', resolve('test/fixtures')], { input: JSON.stringify(request), encoding: 'utf8', timeout: 15000 });
  assert.equal(result.status, 0, result.stderr);
  const wire = JSON.parse(result.stdout);
  assert.deepEqual(Object.keys(wire).sort(), ['ok','requestId','configured','messages','toolRuns','error'].sort());
  assert.equal(wire.requestId, request.requestId);
  assert.equal(wire.configured, false);
  assert.equal(wire.messages[0].text, request.text);
  assert.deepEqual(Object.keys(wire.messages[0]).sort(), ['id','role','text','createdAt','kind'].sort());
  const invalid = spawnSync(process.execPath, [resolve('chat-agent.mjs'), '--state-dir', stateDir], { input: JSON.stringify({ ...request, tool: 'shell' }), encoding: 'utf8', timeout: 15000 });
  assert.equal(invalid.status, 1);
  assert.equal(JSON.parse(invalid.stdout).ok, false);
});
