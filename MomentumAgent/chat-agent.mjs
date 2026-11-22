#!/usr/bin/env node
import { resolve } from 'node:path';
import { DEFAULT_STATE } from './options.mjs';
import { chatRequest } from './chat-backend.mjs';
import { modelSelection } from './model-selection.mjs';

export function chatArguments(argv) {
  const options = { stateDir: DEFAULT_STATE };
  const seen = new Set();
  for (let i = 0; i < argv.length; i += 2) {
    const flag = argv[i], value = argv[i + 1];
    if (seen.has(flag) || typeof value !== 'string' || !value || value.startsWith('--')) throw new Error('Invalid CLI arguments');
    seen.add(flag);
    if (flag === '--state-dir') options.stateDir = resolve(value);
    else if (flag === '--fixture-root') options.fixtureRoot = resolve(value);
    else if (flag === '--subscription') options.subscription = value;
    else if (flag === '--model' && /^[A-Za-z0-9._-]{1,80}$/.test(value)) options.modelId = value;
    else throw new Error('Invalid CLI arguments');
  }
  return { ...options, ...modelSelection(options.subscription, options.modelId) };
}
export async function main() {
  let requestId = '', input;
  try {
    const options = chatArguments(process.argv.slice(2));
    let data = '';
    for await (const chunk of process.stdin) {
      data += chunk.toString();
      if (Buffer.byteLength(data) > 16000) throw new Error('Request exceeds input bound');
    }
    try { input = JSON.parse(data); } catch { throw new Error('Invalid JSON request'); }
    requestId = typeof input?.requestId === 'string' && input.requestId.length <= 100 ? input.requestId : '';
    const response = await chatRequest(input, options);
    process.stdout.write(JSON.stringify(response) + '\n');
  } catch (error) {
    // Never print provider exception bodies, paths, credential material or private context.
    const validation = ['Invalid CLI arguments','Invalid JSON request','Request exceeds input bound'].includes(error.message) || error.message.startsWith('Invalid request:');
    process.stdout.write(JSON.stringify({ ok: false, requestId, configured: false, messages: [], toolRuns: [], error: validation ? error.message : 'Conversation state is busy, unavailable or interrupted. Retry without changing the request ID.' }) + '\n');
    process.exitCode = 1;
  }
}
if (process.argv[1] && resolve(process.argv[1]) === resolve(new URL(import.meta.url).pathname)) await main();
