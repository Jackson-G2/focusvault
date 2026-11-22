import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID, createECDH, randomBytes } from 'node:crypto';
import { startCompanion } from '../Companion/server.mjs';
import { control } from '../Companion/control.mjs';

async function setup(t, adapter, pushSender) {
  const stateDir=await mkdtemp(join(tmpdir(),'vaulty-phone-integration-'));
  const app=await startCompanion({stateDir,origin:'http://127.0.0.1:1',port:0,adapter,pushSender});
  t.after(async()=>{await app.close();await rm(stateDir,{recursive:true,force:true});});
  const pair=await control({stateDir,action:'pair'});
  const response=await fetch(app.origin+'/api/pair',{method:'POST',headers:{Origin:app.origin,'Content-Type':'application/json'},body:JSON.stringify({code:pair.code,name:'Integration fixture'})});
  const session=await response.json();const cookie=response.headers.get('set-cookie').split(';')[0];
  const post=async(path,body)=>fetch(app.origin+path,{method:'POST',headers:{Origin:app.origin,'Content-Type':'application/json',Cookie:cookie,'X-Vaulty-CSRF':session.csrf},body:JSON.stringify(body)});
  return {post};
}

test('phone retries the same request after a failed Mac turn without duplicate admission',async t=>{
  let calls=0;const adapter={history:async()=>({ok:true,messages:[],toolRuns:[]}),chat:async({requestId})=>{calls++;if(calls===1)throw Error('temporary unavailable');return {ok:true,configured:true,requestId,messages:[],toolRuns:[]};},close:async()=>{}};
  const {post}=await setup(t,adapter);const request={requestId:randomUUID(),text:'Fixture message'};
  assert.equal((await post('/api/chat',request)).status,503);
  const retried=await post('/api/chat',request);assert.equal(retried.status,200);assert.equal((await retried.json()).ok,true);assert.equal(calls,2);
});

test('saved missing-auth turn can be retried after Mac account connection',async t=>{
  let calls=0;const adapter={history:async()=>({ok:true,messages:[],toolRuns:[]}),chat:async({requestId})=>({ok:++calls>1,configured:calls>1,requestId,messages:[],toolRuns:[],...(calls===1?{error:'Connect on Mac'}:{})}),close:async()=>{}};
  const {post}=await setup(t,adapter);const request={requestId:randomUUID(),text:'Fixture message'};
  assert.equal((await (await post('/api/chat',request)).json()).ok,false);
  assert.equal((await (await post('/api/chat',request)).json()).ok,true);assert.equal(calls,2);
});

test('failed push transport must not claim provider acceptance',async t=>{
  const adapter={history:async()=>({ok:true,messages:[],toolRuns:[]}),chat:async()=>{},close:async()=>{}};
  const {post}=await setup(t,adapter,async()=>({statusCode:503}));
  const ecdh=createECDH('prime256v1');ecdh.generateKeys();
  const subscription={endpoint:'https://web.push.apple.com/fixture-only-no-network',keys:{p256dh:ecdh.getPublicKey().toString('base64url'),auth:randomBytes(16).toString('base64url')}};
  assert.equal((await post('/api/push/subscribe',{subscription})).status,200);
  const response=await post('/api/push/test',{});const value=await response.json();
  assert.notEqual(value.accepted,true);
});
