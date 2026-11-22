import test from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { mkdtemp, mkdir, rm, writeFile, readFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';
import { createAdapter } from '../Companion/bridge.mjs';

async function fixture(t) {
  const root = await mkdtemp(join(tmpdir(), 'vaulty-phone-bridge-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const db = new DatabaseSync(join(root, 'chat.sqlite'));
  db.exec('CREATE TABLE messages(seq INTEGER PRIMARY KEY,id TEXT,request_id TEXT,role TEXT,text TEXT,created_at TEXT,kind TEXT)');
  const insert = (seq, role = 'assistant', kind = 'proactive', text = 'PRIVATE_SENTINEL') => db.prepare('INSERT INTO messages VALUES(?,?,?,?,?,?,?)').run(seq, randomUUID(), randomUUID(), role, text, new Date().toISOString(), kind);
  t.after(() => db.close());
  return { root, db, insert };
}

test('phone history reads canonical ledger, never token contents or another store', async t => {
  const { root, insert } = await fixture(t); insert(1, 'user', 'chat', 'Hello'); insert(2, 'assistant', 'chat', 'Fixture response');
  const tokenPath = join(root, 'openai-oauth.json'); await writeFile(tokenPath, 'UNREADABLE_INVALID_SECRET');
  const adapter = createAdapter({ agentStateDir: root });
  const history = await adapter.history();
  assert.deepEqual(history.messages.map(x => x.text), ['Hello','Fixture response']);
  assert.equal(history.configured, true); assert.equal(JSON.stringify(history).includes('UNREADABLE'), false);
  assert.equal(await readFile(tokenPath, 'utf8'), 'UNREADABLE_INVALID_SECRET'); await adapter.close();
});

test('remote chat pins normal chat mode, same UUID and model; rejects extra authority', async t => {
  const { root } = await fixture(t); const id = randomUUID(); let seen;
  const adapter = createAdapter({ agentStateDir: root, run: async (script, args, payload) => { seen = {script,args,payload}; return {ok:true,requestId:id,messages:[]}; } });
  await adapter.chat({ requestId: id, text: 'Hello' });
  assert.equal(seen.script, 'chat-agent.mjs'); assert.equal(seen.payload.mode, 'chat'); assert.equal(seen.payload.requestId,id);
  assert.deepEqual(seen.args, ['--state-dir',root]);
  for (const extra of [{mode:'proactive'},{path:'/etc/hosts'},{model:'other'},{tools:[]}]) await assert.rejects(adapter.chat({requestId:id,text:'Hello',...extra}));
  await adapter.close();
});

test('notification cursor skips history; new candidates contain no private message text', async t => {
  const { root, insert } = await fixture(t); insert(1);
  const adapter = createAdapter({agentStateDir:root});
  const first = await adapter.newNotifications(); assert.deepEqual(first,{cursor:1,messages:[]});
  insert(2,'assistant','chat'); insert(3);
  const next = await adapter.newNotifications(first.cursor);
  assert.equal(next.cursor,3); assert.equal(next.messages.length,1); assert.equal(next.messages[0].kind,'proactive');
  assert.equal(JSON.stringify(next).includes('PRIVATE_SENTINEL'),false);
  assert.deepEqual((await adapter.newNotifications(next.cursor)).messages,[]);
  await adapter.close();
});

test('fresh notification delivery checks same episode and holds on unknown or stale evidence', async t => {
  const {root} = await fixture(t); let captured; let current;
  const adapter = createAdapter({agentStateDir:root,run: async (script,args,payload) => { captured = {script,args,payload}; return {schemaVersion:1,data:current}; }});
  const requestId=randomUUID(), message={kind:'proactive',requestId};
  current={status:'verified',mayInterrupt:true,reasons:[],observedAt:new Date().toISOString()};
  assert.equal(await adapter.notificationGate(message),true);
  assert.equal(captured.payload.eventId,requestId); assert.deepEqual(captured.args,['--state-dir',root]);
  current={...current,status:'hold',mayInterrupt:false,reasons:['paused']}; assert.equal(await adapter.notificationGate(message),false);
  current={...current,status:'verified',mayInterrupt:true,reasons:[],observedAt:'2000-01-01T00:00:00Z'}; assert.equal(await adapter.notificationGate(message),false);
  assert.equal(await adapter.notificationGate({kind:'chat',requestId}),false);
  await adapter.close();
});
