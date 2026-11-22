import { readFile, open, rename, unlink } from 'node:fs/promises';
import { join } from 'node:path';
import { createModels } from '@earendil-works/pi-ai/models';
import { openaiProvider } from '@earendil-works/pi-ai/providers/openai';
import { ACTION_SYSTEM } from './prompts.mjs';
import { modelSelection } from './model-selection.mjs';

// Caller MUST hold owner.lock for the whole Models lifetime. This store never reads Pi/Hermes credentials.
export function ownModels(stateDir) {
  const path = join(stateDir, 'openai-oauth.json');
  let chain = Promise.resolve();
  async function read(id) {
    if (id !== 'openai') return undefined;
    try {
      const value = JSON.parse(await readFile(path, 'utf8'));
      if (value.type !== 'oauth') throw new Error('Only separate OpenAI OAuth credentials are supported');
      return value;
    } catch (error) { if (error.code === 'ENOENT') return undefined; throw error; }
  }
  const serialize = fn => { const result = chain.then(fn); chain = result.catch(() => {}); return result; };
  const credentials = {
    read,
    list: async () => await read('openai') ? [{ providerId: 'openai', type: 'oauth' }] : [],
    modify: (id, fn, options) => serialize(async () => {
      options?.signal?.throwIfAborted();
      if (id !== 'openai') throw new Error('OpenAI only');
      const current = await read(id);
      const next = await fn(current);
      if (next !== undefined) {
        if (next.type !== 'oauth') throw new Error('API keys are not supported');
        const temp = `${path}.${process.pid}.tmp`;
        const file = await open(temp, 'w', 0o600);
        try { await file.writeFile(JSON.stringify(next)); await file.sync(); } finally { await file.close(); }
        await rename(temp, path);
      }
      return next ?? current;
    }),
    delete: id => serialize(async () => { if (id === 'openai') await unlink(path).catch(e => { if (e.code !== 'ENOENT') throw e; }); }),
  };
  const models = createModels({ credentials, authContext: { env: async () => undefined, fileExists: async () => false } });
  models.setProvider(openaiProvider());
  return { models, credentials };
}

export async function modelAction(models, modelId, context, signal) {
  const auth = await models.checkAuth('openai', { signal });
  if (auth?.type !== 'oauth') throw new Error('OpenAI subscription login required; run auth.mjs --login');
  const route = modelSelection('codex', modelId);
  const model = models.getModel('openai', route.modelId);
  if (!model) throw new Error('Unsupported OpenAI model');
  const response = await models.complete(model, { messages: [
    { role: 'system', content: ACTION_SYSTEM, timestamp: Date.now() },
    { role: 'user', content: JSON.stringify(context), timestamp: Date.now() },
  ] }, { signal, reasoningEffort: route.effort, maxTokens: 16384, timeoutMs: 180000, maxRetries: 0 });
  if (response.stopReason === 'error') throw new Error('OpenAI generation failed');
  const text = response.content.filter(x => x.type === 'text').map(x => x.text).join('');
  try { return JSON.parse(text); } catch { throw new Error('Model returned invalid action'); }
}
