import test from 'node:test';
import assert from 'node:assert/strict';
import https from 'node:https';
import { EventEmitter } from 'node:events';
import { createECDH,randomBytes } from 'node:crypto';
import { defaultPushSender,generateVapid } from '../push.mjs';
test('real web-push encryption uses TTL 60 and never follows provider redirects',async t=>{
  const original=https.request;let count=0;
  t.after(()=>{https.request=original;});
  https.request=(endpoint,options,callback)=>{
    count++;assert.equal(new URL(endpoint).hostname,'web.push.apple.com');assert.equal(options.headers.TTL,60);assert.equal(options.method,'POST');
    const req=new EventEmitter();req.end=body=>{assert.ok(Buffer.isBuffer(body));const res=new EventEmitter();res.statusCode=302;res.headers={location:'https://127.0.0.1/private'};res.resume=()=>{};callback(res);queueMicrotask(()=>res.emit('end'));};req.destroy=error=>req.emit('error',error);return req;
  };
  const e=createECDH('prime256v1');e.generateKeys();const sub={endpoint:'https://web.push.apple.com/test',keys:{p256dh:e.getPublicKey().toString('base64url'),auth:randomBytes(16).toString('base64url')}};
  assert.equal((await defaultPushSender(sub,{type:'message'},{...generateVapid(),subject:'https://fixture.example.ts.net'})).statusCode,302);assert.equal(count,1);
  await assert.rejects(async()=>defaultPushSender({...sub,endpoint:'https://127.0.0.1/private'},{type:'message'},generateVapid()));assert.equal(count,1);
});
