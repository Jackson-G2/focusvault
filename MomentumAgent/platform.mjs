import { spawn } from 'node:child_process';
import { mkdir, chmod } from 'node:fs/promises';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
export const PYTHON = '/usr/bin/python3';
export const resource = name => fileURLToPath(new URL(name, import.meta.url));

export async function ownerLock(dir) {
  await mkdir(dir, { recursive: true, mode: 0o700 });
  await chmod(dir, 0o700);
  const child = spawn(PYTHON, [resource('lock.py'), join(dir, 'owner.lock')], { stdio: ['pipe', 'pipe', 'ignore'] });
  let released = false;
  await new Promise((resolve, reject) => {
    child.once('error', () => reject(new Error('Owner lock unavailable')));
    child.stdout.once('data', b => b.toString().trim() === 'READY' ? resolve() : reject(new Error('Momentum is busy; another process owns this state')));
    child.once('exit', () => reject(new Error('Owner lock unavailable')));
  });
  const lost = () => { if (!released) process.exit(1); };
  child.on('exit', lost);
  return async () => {
    released = true;
    child.stdin.end();
    if (child.exitCode === null) await new Promise(resolve => child.once('exit', resolve));
  };
}

export function readContext(input, signal) {
  return new Promise((resolve, reject) => {
    const child = spawn(PYTHON, [resource('context.py')], { stdio: ['pipe', 'pipe', 'ignore'], signal });
    let output = '';
    child.stdout.on('data', b => { output += b; if (output.length > 32000) child.kill(); });
    child.once('error', () => reject(new Error('Context read interrupted')));
    child.once('close', code => {
      if (code !== 0 || output.length > 32000) return reject(new Error('Context unavailable'));
      try { resolve(JSON.parse(output)); } catch { reject(new Error('Invalid context result')); }
    });
    child.stdin.end(JSON.stringify(input));
  });
}
