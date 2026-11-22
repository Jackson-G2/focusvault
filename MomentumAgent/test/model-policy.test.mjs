import test from 'node:test';
import assert from 'node:assert/strict';
import { ownModels } from '../models.mjs';
import { argumentsFor } from '../options.mjs';
import { runChatLoop } from '../chat-backend.mjs';
import { stream } from '@earendil-works/pi-ai/api/openai-responses';

const model = ownModels('/unused-offline-vaulty-model-test').models.getModel('openai', 'gpt-6.2-sol');

test('default and installed catalog support literal GPT-6.2 Sol xhigh effort', () => {
  assert.equal(argumentsFor([]).modelId, 'gpt-6.2-sol');
  assert.equal(model.id, 'gpt-6.2-sol');
  assert.equal(model.api, 'openai-responses');
  assert.equal(model.thinkingLevelMap.xhigh, 'xhigh');
});

test('chat/tool continuation turns use xhigh, not a provider default', async () => {
  const optionsSeen = [];
  const models = { complete: async (_model, _context, options) => {
    assert.equal(_model.id, 'gpt-6.2-sol'); optionsSeen.push(options);
    return { stopReason: 'stop', content: [{ type: 'text', text: 'Checked.' }] };
  } };
  const text = await runChatLoop({ models, model, history: [], request: { mode: 'chat', text: 'Hello' }, tools: { definitions: [], execute: async () => ({}) }, signal: new AbortController().signal, onReceipt: () => {} });
  assert.equal(text, 'Checked.'); assert.equal(optionsSeen.length, 1);
  assert.equal(optionsSeen[0].reasoningEffort, 'xhigh');
  assert.ok(optionsSeen[0].maxTokens >= 16384);
  assert.ok(optionsSeen[0].timeoutMs >= 180000);
});

test('actual SDK encodes gpt-6.2-sol and reasoning.effort xhigh in HTTP payload (offline fetch)', async () => {
  let payload;
  const result = await stream(model, { messages: [{ role: 'user', content: 'Hello', timestamp: Date.now() }] }, {
    apiKey: 'offline-fixture-not-a-key', reasoningEffort: 'xhigh', maxTokens: 16384,
    maxRetries: 0,
    fetch: async (_input, options) => {
      payload = JSON.parse(options.body);
      return new Response('event: response.completed\ndata: '+JSON.stringify({ type: 'response.completed', response: { id: 'fixture', status: 'completed', model: model.id, output: [], usage: { input_tokens: 1, output_tokens: 0, total_tokens: 1 } } })+'\n\n', { status: 200, headers: { 'content-type': 'text/event-stream' } });
    },
  }).result();
  assert.ok(result);
  assert.equal(payload.model, 'gpt-6.2-sol');
  assert.equal(payload.reasoning.effort, 'xhigh');
  // This SDK/catalog intentionally omits unsupported output-budget fields for ChatGPT sign-in.
  assert.equal(payload.max_output_tokens, undefined);
});
