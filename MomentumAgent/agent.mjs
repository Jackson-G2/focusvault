import { validateRequest, checkin } from './backend.mjs';
import { ownerLock } from './platform.mjs';
import { argumentsFor } from './options.mjs';

async function readRequest() {
  return new Promise((resolve, reject) => {
    let input = '';
    const timer = setTimeout(() => { process.stdin.destroy(); reject(new Error('Input timeout')); }, 5000);
    process.stdin.setEncoding('utf8');
    process.stdin.on('data', data => {
      input += data;
      if (Buffer.byteLength(input) > 8192) { clearTimeout(timer); process.stdin.destroy(); reject(new Error('Request exceeds 8192 bytes')); }
    });
    process.stdin.on('error', () => { clearTimeout(timer); reject(new Error('Input unavailable')); });
    process.stdin.on('end', () => {
      clearTimeout(timer);
      try { resolve(validateRequest(JSON.parse(input))); } catch { reject(new Error('Invalid JSON/request: UUID requestId, mode checkin, limit 1..8 required')); }
    });
  });
}
let release;
try {
  const options = argumentsFor(process.argv.slice(2));
  const request = await readRequest();
  release = await ownerLock(options.stateDir);
  const response = await checkin(request, options);
  process.stdout.write(JSON.stringify(response) + '\n');
} catch (error) {
  // No exception stacks, tokens, model traces or raw context on either output channel.
  const safe = /^(Invalid|Unknown|Request|Input|Momentum is busy|Owner lock|OpenAI model|Check-in|Career\/schedule)/.test(error.message) ? error.message : 'Momentum backend failed; no action inferred';
  process.stdout.write(JSON.stringify({ ok: false, error: safe }) + '\n');
  process.exitCode = 1;
} finally {
  if (release) await release();
}
