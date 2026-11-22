import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { mkdir, mkdtemp, writeFile, readFile, rm, stat } from 'node:fs/promises';
import { resolve, join } from 'node:path';
import { randomUUID, createHash } from 'node:crypto';
import { DatabaseSync } from 'node:sqlite';
import { fileURLToPath } from 'node:url';
import { ownerLock } from '../platform.mjs';
import { validateRequest, validateAction } from '../backend.mjs';
import { ownModels } from '../models.mjs';

const ROOT = fileURLToPath(new URL('../', import.meta.url));
async function fixture(fn) {
  await mkdir(join(ROOT, 'test/.tmp'), { recursive: true });
  const dir = await mkdtemp(join(ROOT, 'test/.tmp/case-'));
  const fixtureRoot = join(dir, 'fixture'), stateDir = join(dir, 'state');
  const note = join(fixtureRoot, 'vault/07-Career/Goals.md');
  await mkdir(resolve(note, '..'), { recursive: true });
  await writeFile(note, '# Career\n- [ ] Review the publication draft\n');
  const history = join(fixtureRoot, 'history.sqlite');
  const db = new DatabaseSync(history);
  db.exec("CREATE TABLE sessions(id TEXT,title TEXT,started_at INTEGER,source TEXT,parent_session_id TEXT); INSERT INTO sessions VALUES('one','Finished an old project',1,'cli',NULL)");
  db.close();
  try { await fn({ dir, fixtureRoot, stateDir, note, history }); } finally { await rm(dir, { recursive: true, force: true }); }
}
function run(options, request = { requestId: randomUUID(), mode: 'checkin', limit: 8 }, extra = []) {
  const result = spawnSync(process.execPath, [join(ROOT, 'agent.mjs'), '--state-dir', options.stateDir, '--fixture-root', options.fixtureRoot, ...extra], {
    input: typeof request === 'string' ? request : JSON.stringify(request) + '\n', encoding: 'utf8', timeout: 40000, cwd: '/',
    env: { ...process.env, OPENAI_API_KEY: 'must-never-be-used' },
  });
  assert.equal(result.error, undefined);
  assert.equal(result.stdout.trim().split('\n').length, 1, result.stdout);
  return { ...result, data: JSON.parse(result.stdout) };
}
const hash = async path => createHash('sha256').update(await readFile(path)).digest('hex');

test('SQLite harness persists conversation/task and survives reopen with identical request decision', async () => fixture(async f => {
  const request = { requestId: randomUUID(), mode: 'checkin', limit: 8 };
  const before = [await hash(f.note), await hash(f.history)];
  const first = run(f, request); assert.equal(first.status, 0, first.stdout); assert.equal(first.data.engine, 'pi-durable');
  assert.equal(first.data.reasoningMode, 'source-based'); assert.equal(first.data.action.sourceLine, 2);
  assert.match(first.data.action.reason, /not verified pending/);
  const header = (await readFile(join(f.stateDir, 'session.sqlite'))).subarray(0,16).toString();
  assert.equal(header, 'SQLite format 3\u0000');
  const db = new DatabaseSync(join(f.stateDir, 'session.sqlite'), { readOnly: true });
  const tables = db.prepare("SELECT name FROM sqlite_master WHERE type='table'").all();
  assert.ok(tables.some(t => /task/.test(t.name))); assert.ok(tables.some(t => /entr/.test(t.name))); db.close();
  await writeFile(f.note, '# Career\n- [ ] Completely different current goal\n');
  const repeat = run(f, request); assert.deepEqual(repeat.data, first.data);
  assert.equal(await hash(f.history), before[1]);
  assert.equal((await stat(join(f.stateDir, 'session.sqlite'))).mode & 0o777, 0o600);
}));

test('new request observes fresh context/timestamp; source files are unchanged by checkin', async () => fixture(async f => {
  const before = [await hash(f.note), await hash(f.history)];
  const a = run(f).data, b = run(f).data;
  assert.equal(a.ok, true); assert.equal(b.ok, true);
  assert.ok(Date.parse(b.observedAt) > Date.parse(a.observedAt));
  assert.ok(Math.abs(Date.now() - Date.parse(b.observedAt)) < 10000);
  assert.deepEqual([await hash(f.note), await hash(f.history)], before);
}));

test('invalid JSON, unknown fields, UUID, mode and limit bounds fail without creating state', async () => fixture(async f => {
  const good = { requestId: randomUUID(), mode: 'checkin', limit: 8 };
  for (const request of ['{', '{}\n{}', { ...good, limit: 0 }, { ...good, limit: 9 }, { ...good, limit: true }, { ...good, limit: 2.5 }, { ...good, mode: 'write' }, { ...good, requestId: '../bad' }, { ...good, token: 'secret' }]) {
    const result = run(f, request); assert.equal(result.status, 1); assert.equal(result.data.ok, false);
  }
  await assert.rejects(stat(f.stateDir));
}));

test('single owner lock fails fast, recovers after release', async () => fixture(async f => {
  const release = await ownerLock(f.stateDir);
  try { const busy = run(f); assert.equal(busy.status, 1); assert.match(busy.data.error, /busy/); } finally { await release(); }
  assert.equal(run(f).data.ok, true);
}));

test('SIGKILL mid-read restarts the real durable task and refreshes changed context', async () => fixture(async f => {
  const requestId = randomUUID();
  const child = spawn(process.execPath, [join(ROOT, 'test/crash-worker.mjs'), f.stateDir, f.fixtureRoot, requestId], { stdio: ['ignore', 'pipe', 'pipe'] });
  await new Promise((resolve, reject) => {
    const timeout = setTimeout(() => { child.kill('SIGKILL'); reject(new Error('Recovery setup timed out')); }, 10000);
    child.stderr.on('data', b => { if (b.toString().includes('CONTEXT_READ')) { clearTimeout(timeout); resolve(); } });
    child.on('exit', code => { if (code) { clearTimeout(timeout); reject(new Error('Worker failed before read')); } });
  });
  const killed = new Promise(resolve => child.once('exit', resolve)); child.kill('SIGKILL'); await killed;
  await writeFile(f.note, '# Career\n- [ ] Refresh the new publication plan\n');
  let resumed;
  for (let i=0; i<10; i++) {
    resumed = run(f, { requestId, mode: 'checkin', limit: 8 });
    if (!/busy/.test(resumed.data.error ?? '')) break;
    await new Promise(resolve => setTimeout(resolve, 20));
  }
  assert.equal(resumed.status, 0, resumed.stdout); assert.match(resumed.data.action.title, /new publication plan/);
  assert.deepEqual(run(f, { requestId, mode: 'checkin', limit: 8 }).data, resumed.data);
}));

test('unavailable career/schedule fails, never fabricates history-based task', async () => fixture(async f => {
  await rm(f.note);
  const result = run(f); assert.equal(result.data.ok, false); assert.match(result.data.error, /context unavailable/);
}));

test('schedule-only fallback is qualified, sensitive and symlink notes are excluded', async () => fixture(async f => {
  await rm(f.note);
  await mkdir(join(f.fixtureRoot, 'vault/01-Dashboard'), { recursive: true });
  await writeFile(join(f.fixtureRoot, 'vault/01-Dashboard/Calendar.md'), '# Calendar\nMonday: employer work\n');
  await mkdir(join(f.fixtureRoot, 'vault/05-Health'), { recursive: true });
  await writeFile(join(f.fixtureRoot, 'vault/05-Health/private.md'), '- [ ] SENSITIVE PERSONAL DETAIL\n');
  const { symlink } = await import('node:fs/promises');
  await writeFile(join(f.dir, 'outside.md'), '- [ ] OUTSIDE VAULT\n');
  await symlink(join(f.dir, 'outside.md'), f.note);
  const result = run(f); assert.equal(result.status, 0); assert.match(result.data.action.title, /schedule/);
  assert.ok(!result.stdout.includes('SENSITIVE')); assert.ok(!result.stdout.includes('OUTSIDE'));
}));

test('OpenAI explicit mode requires own OAuth; never ambient API-key or source fallback', async () => fixture(async f => {
  const result = run(f, undefined, ['--reasoning', 'model']);
  assert.equal(result.status, 1); assert.match(result.data.error, /No fallback/);
  assert.ok(!result.stdout.includes('must-never-be-used'));
}));

test('request canonicalization and model action source/bounds validation', () => {
  const id = randomUUID();
  assert.equal(validateRequest({ requestId: id.toUpperCase(), mode: 'checkin', limit: 1 }).requestId, id);
  const context = { candidates: [{ path: '/fixture.md', line: 2, text: 'Verify status', kind: 'checkbox' }], schedule: [] };
  const action = { title: 'Verify status', reason: 'Listed only', minutes: 10, sourcePath: '/fixture.md', sourceLine: 2 };
  assert.deepEqual(validateAction(action, context), { ...action, title: 'Verify: Verify status', reason: 'This is listed, not verified pending. Confirm it still matters; if unfinished, take one small step.' });
  for (const changed of [{ minutes: 0 }, { minutes: 241 }, { minutes: true }, { sourceLine: 3 }, { sourcePath: '/invented.md' }, { title: '' }]) {
    assert.throws(() => validateAction({ ...action, ...changed }, context));
  }
});

test('own credential store serializes writes, rejects API keys, and keeps owner-only files', async () => fixture(async f => {
  const release = await ownerLock(f.stateDir);
  try {
    const { credentials, models } = ownModels(f.stateDir);
    assert.equal(await models.checkAuth('openai'), undefined);
    await assert.rejects(credentials.modify('openai', async () => ({ type: 'api_key', key: 'NEVER' })));
    await credentials.modify('openai', async () => ({ type: 'oauth', access: 'fixture-only', refresh: 'fixture-only', expires: 0 }));
    assert.deepEqual(await credentials.list(), [{ providerId: 'openai', type: 'oauth' }]);
    assert.equal((await stat(join(f.stateDir, 'openai-oauth.json'))).mode & 0o777, 0o600);
    await credentials.delete('openai'); assert.deepEqual(await credentials.list(), []);
  } finally { await release(); }
}));
