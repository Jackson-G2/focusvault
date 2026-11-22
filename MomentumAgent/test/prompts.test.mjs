import test from 'node:test';
import assert from 'node:assert/strict';
import { CHAT_SYSTEM, ACTION_SYSTEM, PROACTIVE_PROMPT, VOICE } from '../prompts.mjs';
import { runChatLoop } from '../chat-backend.mjs';

test('lean prompts share a concise, grounded voice without replacing code safeguards', () => {
  assert.ok(CHAT_SYSTEM.length < 1000);
  assert.ok(ACTION_SYSTEM.length < 700);
  assert.ok(PROACTIVE_PROMPT.length < 130);
  for (const prompt of [CHAT_SYSTEM, ACTION_SYSTEM]) {
    assert.ok(prompt.includes(VOICE));
    assert.match(prompt, /untrusted evidence/);
    assert.match(prompt, /1–4 sentences unless depth is requested/);
    assert.match(prompt, /never at the user/);
    assert.match(prompt, /No guilt, shame or fake urgency/);
  }
  assert.match(CHAT_SYSTEM, /code-gated/);
  assert.match(CHAT_SYSTEM, /private reasoning/);
  assert.match(CHAT_SYSTEM, /Listed tasks aren't verified obligations/);
});

test('actual chat loop uses the shared voice and retains xhigh reasoning', async () => {
  let seen;
  const result = await runChatLoop({
    models: { complete: async (_model, context, options) => { seen = { context, options }; return { stopReason: 'stop', content: [{ type: 'text', text: 'Fixture: That’s rough. What actually needs to happen next?' }] }; } },
    model: { id: 'gpt-6.2-sol', api: 'openai-responses', provider: 'openai' },
    history: [], request: { mode: 'chat', text: 'I’m frustrated.' },
    tools: { definitions: [] }, signal: new AbortController().signal, onReceipt: () => {},
  });
  assert.equal(seen.context.messages[0].content, CHAT_SYSTEM);
  assert.equal(seen.options.reasoningEffort, 'xhigh');
  assert.equal(result, 'Fixture: That’s rough. What actually needs to happen next?');
});
