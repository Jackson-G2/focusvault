import {test} from 'node:test';
import assert from 'node:assert/strict';
import {mkdtemp,mkdir,writeFile,rm,symlink} from 'node:fs/promises';
import {join} from 'node:path';
import {tmpdir} from 'node:os';
import {randomUUID} from 'node:crypto';
import {spawn} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {DatabaseSync} from 'node:sqlite';
import {readContext,ownerLock} from '../platform.mjs';
import {groundedAction,validateAction,checkin} from '../backend.mjs';
import {modelAction} from '../models.mjs';

const root=fileURLToPath(new URL('../',import.meta.url));
async function fixture(fn){
 const dir=await mkdtemp(join(tmpdir(),'vaulty-momentum-coverage-'));
 const fixtureRoot=join(dir,'fixture'), stateDir=join(dir,'state');
 await mkdir(join(fixtureRoot,'vault/07-Career'),{recursive:true});
 await writeFile(join(fixtureRoot,'vault/07-Career/Next.md'),'# Next\n- [ ] Verify the actual outcome\n');
 try {await fn({dir,fixtureRoot,stateDir});} finally {await rm(dir,{recursive:true,force:true});}
}

test('actual register rows, real calendar rules and relevant message excerpts are extracted, not frontmatter',async()=>fixture(async f=>{
 const advisory=join(f.fixtureRoot,'vault/07-Career/Adviser');
 await mkdir(advisory,{recursive:true});
 await writeFile(join(advisory,'Action Register.md'),'---\ntype: adviser-actions\n---\n# Adviser\n## Completed\n- [x] Finished old item\n## Current / next\n| ID | Action | Owner | Status | Acceptance / next step |\n|---|---|---|---|---|\n| A01 | Upload notifications | Jackson | Prepared; not verified | Trigger one upload and verify its notification. Do not call it live yet. |\n## Deferred\n| A02 | Deferred task | Jackson | Deferred | Do not do this now. |\n');
 await mkdir(join(f.fixtureRoot,'vault/01-Dashboard'),{recursive:true});
 await writeFile(join(f.fixtureRoot,'vault/01-Dashboard/Calendar.md'),'---\ntype: calendar\n---\n# Calendar\n| Time | Monday |\n|---|---|\n| 9:00 AM | Lime |\n## Rules\n- Lime work is protected.\n');
 const db=new DatabaseSync(join(f.fixtureRoot,'history.sqlite'));
 db.exec("CREATE TABLE sessions(id TEXT,title TEXT,started_at INTEGER,source TEXT,parent_session_id TEXT); CREATE TABLE messages(id INTEGER,session_id TEXT,role TEXT,content TEXT,timestamp REAL); INSERT INTO sessions VALUES('one','Vaulty Momentum goals',1,'cli',NULL); INSERT INTO messages VALUES(1,'one','user','Finish the notification check, not another cleanup',2); INSERT INTO messages VALUES(2,'one','tool','PRIVATE TOOL DATA',3);");db.close();
 const data=await readContext({limit:8,fixtureRoot:f.fixtureRoot},new AbortController().signal);
 assert.equal(data.candidates[0].kind,'adviser-action');
 assert.equal(data.candidates[0].text,'Upload notifications');
 assert.ok(!data.candidates.some(x=>x.text.includes('Deferred task')));
 assert.ok(data.schedule.every(x=>x.line>3&&!x.text.includes('type:')));
 assert.match(data.recentHistory[0].excerpts[0].text,/not another cleanup/);
 assert.ok(!JSON.stringify(data).includes('PRIVATE TOOL DATA'));
 const action=validateAction(groundedAction(data),data);
 assert.equal(action.title,'Trigger one upload and verify its notification.');
 assert.match(action.reason,/unverified/);
}));

test('model context matches current pi-ai SystemMessage contract; API-key auth is rejected',async()=>{
 const action={title:'Verify one result',reason:'Listed, not confirmed pending',minutes:10,sourcePath:'/fixture.md',sourceLine:1};
 let calls=0;
 const models={checkAuth:async()=>({type:'oauth'}),getModel:()=>({}),complete:async(_model,context)=>{
  calls++;assert.equal(context.messages[0].role,'system');assert.match(context.messages[0].content,/untrusted evidence/);
  assert.equal(context.messages[1].role,'user');assert.equal(context.systemPrompt,undefined);
  return {stopReason:'stop',content:[{type:'text',text:JSON.stringify(action)}]};
 }};
 assert.deepEqual(await modelAction(models,'gpt-6.1-sol',{candidates:[action]},new AbortController().signal),action);
 models.checkAuth=async()=>({type:'api_key'});
 await assert.rejects(modelAction(models,'gpt-6.1-sol',{},new AbortController().signal),/subscription login/);
 assert.equal(calls,1);
});

test('career symlinks cannot expose private in-vault folders or broaden the career root',async()=>fixture(async f=>{
 const career=join(f.fixtureRoot,'vault/07-Career'), health=join(f.fixtureRoot,'vault/09-Health');
 await mkdir(health,{recursive:true});
 await writeFile(join(health,'Private.md'),'# Private\n- [ ] PRIVATE_HEALTH_SENTINEL\n');
 await symlink(join(health,'Private.md'),join(career,'Alias.md'));
 let data=await readContext({limit:8,fixtureRoot:f.fixtureRoot},new AbortController().signal);
 assert.ok(!JSON.stringify(data).includes('PRIVATE_HEALTH_SENTINEL'));
 await rm(career,{recursive:true});await symlink(health,career);
 data=await readContext({limit:8,fixtureRoot:f.fixtureRoot},new AbortController().signal);
 assert.equal(data.candidates.length,0);assert.ok(!JSON.stringify(data).includes('PRIVATE_HEALTH_SENTINEL'));
}));

test('history contacts/credentials are redacted and unrelated session bodies/titles excluded',async()=>fixture(async f=>{
 const db=new DatabaseSync(join(f.fixtureRoot,'history.sqlite'));
 db.exec("CREATE TABLE sessions(id TEXT,title TEXT,started_at INTEGER,source TEXT,parent_session_id TEXT); CREATE TABLE messages(id INTEGER,session_id TEXT,role TEXT,content TEXT,timestamp REAL);");
 db.prepare('INSERT INTO sessions VALUES(?,?,?,?,?)').run('work','Govy focus contact example@example.com',2,'cli',null);
 db.prepare('INSERT INTO sessions VALUES(?,?,?,?,?)').run('private','UNRELATED_PERSONAL_SENTINEL',3,'cli',null);
 db.prepare('INSERT INTO messages VALUES(?,?,?,?,?)').run(1,'work','user','Check upload. Contact example@example.com at +61 412 345 678 or 0412 345 678. {"refresh_token":"SECRETFLAG123456"}',4);
 db.prepare('INSERT INTO messages VALUES(?,?,?,?,?)').run(2,'work','system','SYSTEM_SENTINEL',5);db.close();
 const data=await readContext({limit:8,fixtureRoot:f.fixtureRoot},new AbortController().signal), text=JSON.stringify(data);
 for(const forbidden of ['example@example.com','412 345 678','SECRETFLAG123456','UNRELATED_PERSONAL_SENTINEL','SYSTEM_SENTINEL'])assert.ok(!text.includes(forbidden),forbidden);
 assert.match(text,/redacted email/);assert.match(text,/redacted phone/);assert.match(text,/redacted credential/);
}));

test('model-generated overdue/pending claims never replace deterministic source-qualified wording',()=>{
 const source={path:'/fixture.md',line:1,text:'Verify one upload result',kind:'checkbox'};
 const context={candidates:[source],schedule:[]};
 const action=validateAction({title:'You are overdue and must finish this now',reason:'This is pending and you are not working',minutes:12,sourcePath:source.path,sourceLine:source.line},context);
 assert.equal(action.title,'Verify: Verify one upload result');assert.match(action.reason,/not verified pending/);
 assert.ok(!action.reason.includes('you are not working'));assert.equal(action.minutes,12);
});

test('current register excludes completed/deferred rows and unchecked historical sections',async()=>fixture(async f=>{
 await writeFile(join(f.fixtureRoot,'vault/07-Career/Action Register.md'),'## Current / next\n| A01 | Current task | Jackson | Prepared, unverified | Verify one actual result. |\n| A02 | DONE_SENTINEL | Jackson | Completed; user-reported | Completed step |\n| A03 | DEFERRED_SENTINEL | Jackson | Deferred | Deferred step |\n## Historical next risks\n- [ ] HISTORICAL_SENTINEL\n');
 const data=await readContext({limit:8,fixtureRoot:f.fixtureRoot},new AbortController().signal);
 assert.equal(data.candidates[0].owner,'Jackson');
 for(const forbidden of ['DONE_SENTINEL','DEFERRED_SENTINEL','HISTORICAL_SENTINEL'])assert.ok(!JSON.stringify(data).includes(forbidden));
}));

test('new source-based request supersedes an unfinished old model task before rereading/sending context',async()=>fixture(async f=>{
 const oldId=randomUUID();
 const worker=join(f.dir,'pending.mjs');
 await writeFile(worker,`import {checkin} from ${JSON.stringify(new URL('../backend.mjs',import.meta.url).href)}; import {ownerLock} from ${JSON.stringify(new URL('../platform.mjs',import.meta.url).href)}; const release=await ownerLock(${JSON.stringify(f.stateDir)}); try{await checkin({requestId:${JSON.stringify(oldId)},mode:'checkin',limit:8},{stateDir:${JSON.stringify(f.stateDir)},fixtureRoot:${JSON.stringify(f.fixtureRoot)},reasoningMode:'model',afterRead:async()=>{process.stdout.write('READY\\n');await new Promise(()=>{});}});}finally{await release();}`);
 const child=spawn(process.execPath,[worker],{stdio:['ignore','pipe','pipe']});
 try {
  await new Promise((resolve,reject)=>{
   const deadline=setTimeout(()=>reject(new Error('old task setup timed out')),10000);
   child.stdout.on('data',b=>{if(b.toString().includes('READY')){clearTimeout(deadline);resolve();}});
   child.on('exit',()=>{clearTimeout(deadline);reject(new Error('old task exited early'));});
  });
  const exited=new Promise(resolve=>child.once('exit',resolve));child.kill('SIGKILL');await exited;
  let release;
  for(let i=0;i<10;i++){
   try{release=await ownerLock(f.stateDir);break;}catch{await new Promise(r=>setTimeout(r,20));}
  }
  assert.ok(release);
  let reads=0;
  try{
   const result=await checkin({requestId:randomUUID(),mode:'checkin',limit:8},{stateDir:f.stateDir,fixtureRoot:f.fixtureRoot,reasoningMode:'source-based',afterRead:async()=>{reads++;}});
   assert.equal(result.reasoningMode,'source-based');assert.equal(reads,1);
  }finally{await release();}
 }finally{
  if(child.exitCode===null&&child.signalCode===null)child.kill('SIGKILL');
 }
}));
