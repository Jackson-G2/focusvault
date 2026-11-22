import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { randomUUID } from 'node:crypto';
import { chatArguments } from '../chat-agent.mjs';
import { chatRequest } from '../chat-backend.mjs';
import { claudeModels } from '../claude-models.mjs';

test('chat CLI accepts only valid explicit pairs and defaults to Codex GPT-6.2 Sol', () => {
  assert.equal(chatArguments([]).subscription, 'codex');
  assert.equal(chatArguments([]).modelId, 'gpt-6.2-sol');
  assert.equal(chatArguments([]).effort, 'xhigh');
  assert.equal(chatArguments(['--model', 'gpt-6.1-sol']).effort, 'max');
  assert.equal(chatArguments(['--subscription', 'claude', '--model', 'opus']).effort, 'high');
  assert.throws(() => chatArguments(['--subscription', 'claude', '--model', 'gpt-6.2-sol']), /unsupported/);
  assert.throws(() => chatArguments(['--subscription', 'arbitrary']), /unsupported/);
});

test('Claude subscription is used for a bounded continuation without forwarding unmanaged tools', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'vaulty-selection-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const requestId = randomUUID();
  const selected = chatArguments(['--state-dir', dir, '--subscription', 'claude', '--model', 'opus']);
  let turns = 0;
  const reply = result => ({ type: 'result', subtype: 'success', is_error: false, result: JSON.stringify(result) });
  const adapter = claudeModels(async (args, stdin) => {
    if (args[0] === 'auth') return { loggedIn: true, authMethod: 'claude.ai', apiProvider: 'firstParty', subscriptionType: 'pro' };
    assert.equal(args[args.indexOf('--model') + 1], 'opus');
    assert.equal(args[args.indexOf('--effort') + 1], 'high');
    assert.equal(args[args.indexOf('--tools') + 1], '');
    assert.ok(args.includes('--safe-mode') && args.includes('--strict-mcp-config') && args.includes('--no-session-persistence'));
    const message = JSON.parse(stdin);
    assert.equal(message.conversation[0].content, 'Check my activity');
    if (++turns === 1) return reply({ calls: [{ name: 'activity_now', arguments: {} }] });
    assert.ok(message.conversation.some(m => m.role === 'toolResult' && m.toolName === 'activity_now'));
    return reply({ text: 'Fixture: Activity checked.' });
  });
  const response = await chatRequest({ requestId, mode: 'chat', text: 'Check my activity' }, selected, {
    claudeModels: () => adapter,
    ownModels: () => assert.fail('Codex must not be used for a Claude selection'),
    createChatTools: async () => ({ definitions: [{ name: 'activity_now', parameters: { type: 'object', properties: {} } }], execute: async () => ({ status: 'ready' }) }),
  });
  assert.equal(response.ok, true);
  assert.equal(turns, 2);
  assert.equal(response.messages.at(-1).text, 'Fixture: Activity checked.');
  assert.equal(response.toolRuns[0].name, 'activity_now');
});

test('Claude console login cannot be used as a paid fallback', async () => {
  const models = claudeModels(async () => ({ loggedIn: true, authMethod: 'apiKey', apiProvider: 'firstParty' }));
  assert.equal(await models.checkAuth('claude'), undefined);
});
