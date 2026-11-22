import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync,rmSync,readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';
import { DatabaseSync } from 'node:sqlite';
import { startCompanion } from '../server.mjs';
import { control } from '../control.mjs';
import http from 'node:http';
function req(app,path,{body,cookie,csrf,headers={}}={}){return new Promise((resolve,reject)=>{const r=http.request({hostname:'127.0.0.1',port:app.port,path,method:body?'POST':'GET',headers:{Host:new URL(app.origin).host,...(body?{Origin:app.origin,'Content-Type':'application/json'}:{}),...(cookie?{Cookie:cookie}:{}),...(csrf?{'X-Vaulty-CSRF':csrf}:{}),...headers}},res=>{let text='';res.on('data',c=>text+=c);res.on('end',()=>{let value;try{value=JSON.parse(text);}catch{value=text;}resolve({status:res.statusCode,body:value,headers:res.headers});});});r.on('error',reject);r.end(body?JSON.stringify(body):undefined);});}
test('manifest, icons and service worker are served through exact allowlist',async t=>{
  const stateDir=mkdtempSync(join(tmpdir(),'vaulty-assets-'));const app=await startCompanion({stateDir,origin:'http://127.0.0.1',port:0,adapter:{history:async()=>({ok:true}),chat:async()=>({ok:true})},pushSender:async()=>assert.fail('No live push')});t.after(async()=>{await app.close();rmSync(stateDir,{recursive:true,force:true});});
  const manifest=await req(app,'/manifest.webmanifest');assert.equal(manifest.status,200);assert.match(manifest.headers['content-type'],/manifest/);
  for(const icon of manifest.body.icons)assert.equal((await req(app,icon.src)).status,200);
  for(const path of ['/','/app.js','/styles.css','/sw.js','/icons/apple-touch-icon.png'])assert.equal((await req(app,path)).status,200);
  for(const path of ['/server.mjs','/bridge.mjs','/package.json','/icons/../server.mjs','/app.js?secret=1'])assert.equal((await req(app,path)).status,404);
});
test('expired pairing/session denied; persisted safe retries survive restart, UUID case canonicalized',async t=>{
  const stateDir=mkdtempSync(join(tmpdir(),'vaulty-durable-'));let app,calls=0;
  const start=()=>startCompanion({stateDir,origin:'http://127.0.0.1',port:0,adapter:{history:async()=>({ok:true,messages:[],toolRuns:[],credential:'SECRET',error:'/root/private'}),chat:async({requestId})=>{calls++;return {ok:true,requestId,messages:[],toolRuns:[],credential:'SECRET'};}},pushSender:async()=>assert.fail('No live push')});
  app=await start();t.after(async()=>{await app.close();rmSync(stateDir,{recursive:true,force:true});});
  const expired=await control({stateDir,action:'pair'});let db=new DatabaseSync(join(stateDir,'companion.sqlite'));const pairing=db.prepare('SELECT * FROM pairing').get();assert.ok(!JSON.stringify(pairing).includes(expired.code));assert.ok(pairing.expires-Date.now()<=300000);db.prepare('UPDATE pairing SET expires=?').run(Date.now()-1);db.close();
  assert.equal((await req(app,'/api/pair',{body:{code:expired.code,name:'Phone'}})).status,401);
  const minted=await control({stateDir,action:'pair'});const paired=await req(app,'/api/pair',{body:{code:minted.code,name:'Phone'}});const auth={cookie:paired.headers['set-cookie'][0].split(';')[0],csrf:paired.body.csrf};
  assert.match(paired.headers['set-cookie'][0],/HttpOnly; SameSite=Strict; Path=\/; Max-Age=2592000/);
  const id=randomUUID();assert.equal((await req(app,'/api/chat',{...auth,body:{requestId:id.toUpperCase(),text:'Hi'}})).status,200);assert.equal((await req(app,'/api/chat',{...auth,body:{requestId:id,text:'Hi'}})).status,200);assert.equal(calls,1);
  const h=await req(app,'/api/history',auth);assert.ok(!JSON.stringify(h.body).includes('SECRET'));assert.equal(h.body.error,'Agent unavailable');
  await app.close();app=await start();const cached=await req(app,'/api/chat',{...auth,body:{requestId:id,text:'Hi'}});assert.equal(cached.status,200);assert.equal(calls,1);assert.ok(!JSON.stringify(cached.body).includes('SECRET'));
  db=new DatabaseSync(join(stateDir,'companion.sqlite'));db.prepare('UPDATE sessions SET expires=?').run(Date.now()-1);db.close();assert.equal((await req(app,'/api/session',auth)).status,401);
});
