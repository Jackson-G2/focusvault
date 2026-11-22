import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { mkdtempSync,rmSync,readFileSync,statSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID,createECDH,randomBytes } from 'node:crypto';
import { DatabaseSync } from 'node:sqlite';
import { startCompanion } from '../server.mjs';
import { control } from '../control.mjs';
import { validateOrigin,subscription } from '../security.mjs';
function request(app,path,{method='GET',json,raw,headers={},cookie,csrf,origin=app.origin}={}) {
  return new Promise((resolve,reject)=>{
    const bytes=raw??(json!==undefined?JSON.stringify(json):undefined);
    const req=http.request({hostname:'127.0.0.1',port:app.port,path,method,headers:{Host:new URL(app.origin).host,...(method==='POST'?{Origin:origin}:{}),...(bytes!==undefined?{'Content-Type':'application/json'}:{}),...(cookie?{Cookie:cookie}:{}),...(csrf?{'X-Vaulty-CSRF':csrf}:{}),...headers}},res=>{
      let text='';res.on('data',c=>text+=c);res.on('end',()=>{let body;try{body=JSON.parse(text);}catch{body=text;}resolve({status:res.statusCode,body,headers:res.headers});});
    });req.on('error',reject);req.end(bytes);
  });
}
async function fixture(t,{adapter={},gate,pushSender}={}) {
  const stateDir=mkdtempSync(join(tmpdir(),'vaulty-companion-'));let calls=0,closes=0;
  const app=await startCompanion({stateDir,origin:'http://127.0.0.1',port:0,adapter:{history:async()=>({ok:true,configured:true,messages:[],toolRuns:[]}),chat:async()=>{calls++;return {ok:true,messages:[{role:'assistant',text:'done'}]};},close:()=>closes++,...adapter},notificationGate:gate,pushSender});
  t.after(async()=>{await app.close();assert.equal(closes,1);rmSync(stateDir,{recursive:true,force:true});});
  app.stateDir=stateDir;app.calls=()=>calls;
  app.pair=async(name='Phone')=>{const pair=await control({stateDir,action:'pair'});const r=await request(app,'/api/pair',{method:'POST',json:{code:pair.code,name}});assert.equal(r.status,200);return {cookie:r.headers['set-cookie'][0].split(';')[0],csrf:r.body.csrf,device:r.body.device,body:r.body,code:pair.code};};
  return app;
}
function goodSub(endpoint='https://web.push.apple.com/subscription/test') {const e=createECDH('prime256v1');e.generateKeys();return {endpoint,keys:{p256dh:e.getPublicKey().toString('base64url'),auth:randomBytes(16).toString('base64url')}};}
test('origin and subscription validation forbids remote HTTP, SSRF and noncanonical keys',()=>{
  for(const v of ['http://example.com','https://example.com/path','https://u:p@example.com','https://example.com#x'])assert.throws(()=>validateOrigin(v));
  assert.equal(validateOrigin('https://phone.example'), 'https://phone.example');
  for(const endpoint of ['http://web.push.apple.com/x','https://localhost/x','https://web.push.apple.com.evil/x','https://u:p@web.push.apple.com/x','https://web.push.apple.com:443/x','https://web.push.apple.com:444/x','https://web.push.apple.com/x#f'])assert.throws(()=>subscription(goodSub(endpoint)));
  for(const host of ['web.push.apple.com','fcm.googleapis.com','updates.push.services.mozilla.com'])assert.ok(subscription(goodSub(`https://${host}/x`)));
  const sub=goodSub();sub.keys.auth='x';assert.throws(()=>subscription(sub));
});
test('real SQLite private state, explicit single-use pairing, cookie, session and control separation',async t=>{
  const app=await fixture(t);assert.equal(app.server.address().address,'127.0.0.1');
  assert.equal((await request(app,'/api/session')).status,401);
  const auth=await app.pair();assert.match(auth.cookie,/^vaulty_session=[A-Za-z0-9_-]{43}$/);
  const session=await request(app,'/api/session',auth);assert.equal(session.status,200);assert.equal(session.body.model,'gpt-6.2-sol');assert.equal(session.body.thinking,'xhigh');
  assert.equal((await request(app,'/api/pair',{method:'POST',json:{code:auth.code,name:'Replay'}})).status,401);
  assert.equal((await request(app,'/control/status')).status,403);
  const secret=readFileSync(join(app.stateDir,'control-secret'),'utf8');
  for(const headers of [{Host:'phone.example',Authorization:'Bearer '+secret},{Authorization:'Bearer '+secret,Origin:app.origin},{Authorization:'Bearer '+secret,'X-Forwarded-For':'1.2.3.4'}])assert.equal((await request(app,'/control/status',{headers})).status,403);
  const status=await control({stateDir:app.stateDir,action:'status'});assert.equal(status.devices.length,1);assert.equal(status.httpsReady,false);assert.ok(!JSON.stringify(status).includes(secret));
  assert.equal(statSync(app.stateDir).mode&0o777,0o700);
  for(const file of ['control-secret','companion.sqlite','gateway.json'])assert.equal(statSync(join(app.stateDir,file)).mode&0o777,0o600);
  const db=new DatabaseSync(join(app.stateDir,'companion.sqlite'));assert.ok(!JSON.stringify(db.prepare('SELECT * FROM sessions').all()).includes(auth.cookie.split('=')[1]));assert.equal(db.prepare('SELECT COUNT(*) n FROM pairing').get().n,0);db.close();
});
test('host/origin, CSRF, content type, field and byte limits',async t=>{
  const app=await fixture(t);const auth=await app.pair();
  for(const headers of [{Host:'evil.example'},{Origin:'https://evil.example'}])assert.equal((await request(app,'/api/session',{...auth,headers})).status,403);
  for(const options of [{csrf:undefined},{csrf:'wrong'},{origin:'https://evil.example'},{headers:{Origin:''}}])assert.equal((await request(app,'/api/logout',{...auth,method:'POST',json:{},...options})).status,403);
  assert.equal((await request(app,'/api/chat',{...auth,method:'POST',json:{requestId:randomUUID(),text:'Hi',model:'remote'}})).status,400);
  assert.equal((await request(app,'/api/logout',{...auth,method:'POST',raw:'{}',headers:{'Content-Type':'text/plain'}})).status,415);
  assert.equal((await request(app,'/api/chat',{...auth,method:'POST',raw:'x'.repeat(8193)})).status,413);
  assert.equal((await request(app,'/api/chat',{...auth,method:'POST',json:{requestId:randomUUID(),text:'x'.repeat(2001)}})).status,400);
  const r=await request(app,'/api/history',auth);assert.equal(r.status,200);assert.equal(r.headers['cache-control'],'no-store');assert.equal(r.headers['x-frame-options'],'DENY');assert.equal(r.headers['x-content-type-options'],'nosniff');assert.equal(r.headers['referrer-policy'],'no-referrer');assert.ok(!r.headers['content-security-policy'].includes('unsafe-inline'));
  assert.equal((await request(app,'/../server.mjs')).status,404);
});
test('global five-attempt throttle, short expiry and maximum eight devices',async t=>{
  const app=await fixture(t);await control({stateDir:app.stateDir,action:'pair'});
  for(let i=0;i<5;i++)assert.equal((await request(app,'/api/pair',{method:'POST',json:{code:'AAAAAAAA',name:'Phone'}})).status,401);
  assert.equal((await request(app,'/api/pair',{method:'POST',json:{code:'AAAAAAAA',name:'Phone'}})).status,429);
  const db=new DatabaseSync(join(app.stateDir,'companion.sqlite'));db.exec('DELETE FROM attempts');db.prepare('UPDATE pairing SET expires=?').run(Date.now()-1);db.close();
  for(let i=0;i<8;i++)await app.pair('Phone '+i);
  await assert.rejects(control({stateDir:app.stateDir,action:'pair'}));
});
test('single flight, UUID retries, no store locks during model and generic errors',async t=>{
  let release,calls=0;const pending=new Promise(r=>release=r);
  const app=await fixture(t,{adapter:{chat:async()=>{calls++;await pending;return {ok:true,messages:[]};}}});const auth=await app.pair();const id=randomUUID();
  const first=request(app,'/api/chat',{...auth,method:'POST',json:{requestId:id,text:'Hi'}});
  while(!calls)await new Promise(r=>setTimeout(r,5));
  const retry=request(app,'/api/chat',{...auth,method:'POST',json:{requestId:id,text:'Hi'}});
  assert.equal((await request(app,'/api/session',auth)).status,200);
  assert.equal((await request(app,'/api/chat',{...auth,method:'POST',json:{requestId:randomUUID(),text:'Other'}})).status,409);
  assert.equal((await request(app,'/api/chat',{...auth,method:'POST',json:{requestId:id,text:'Changed'}})).status,409);
  release();assert.equal((await first).status,200);assert.equal((await retry).status,200);
  assert.equal((await request(app,'/api/chat',{...auth,method:'POST',json:{requestId:id,text:'Hi'}})).status,200);assert.equal(calls,1);
  const other=await app.pair('Other');assert.equal((await request(app,'/api/chat',{...other,method:'POST',json:{requestId:id,text:'Hi'}})).status,409);
  const broken=await fixture(t,{adapter:{chat:async()=>{throw Error('/root/token SECRET');},history:async()=>{throw Error('SDK SECRET');}}});const b=await broken.pair();
  for(const [path,options] of [['/api/history',{}],['/api/chat',{method:'POST',json:{requestId:randomUUID(),text:'Hi'}}]]){const r=await request(broken,path,{...b,...options});assert.ok(r.status>=400);assert.ok(!JSON.stringify(r.body).includes('SECRET'));}
});
test('push generic only, own-device tests, 410 removal, revoke and logout',async t=>{
  const sent=[];let gone=false;const app=await fixture(t,{pushSender:async(sub,payload)=>{sent.push({sub,payload});return {statusCode:gone?410:201};}});const auth=await app.pair(),other=await app.pair('Other');
  const subscribe=()=>request(app,'/api/push/subscribe',{...auth,method:'POST',json:{subscription:goodSub()}});
  assert.equal((await subscribe()).status,200);
  assert.equal((await request(app,'/api/push/subscribe',{...auth,method:'POST',json:{subscription:goodSub('https://127.0.0.1/private')}})).status,400);
  assert.deepEqual((await request(app,'/api/push/test',{...other,method:'POST',json:{}})).body,{accepted:false});assert.equal(sent.length,0);
  assert.equal((await request(app,'/api/push/test',{...auth,method:'POST',json:{deviceId:other.device.id}})).status,400);
  assert.deepEqual((await request(app,'/api/push/test',{...auth,method:'POST',json:{}})).body,{accepted:true});assert.deepEqual(sent[0].payload,{type:'message'});
  const id=randomUUID();for(let i=0;i<2;i++)await request(app,'/api/chat',{...auth,method:'POST',json:{requestId:id,text:'Private text'}});assert.equal(sent.length,2);
  gone=true;await request(app,'/api/push/test',{...auth,method:'POST',json:{}});assert.equal((await request(app,'/api/session',auth)).body.pushEnabled,false);
  await control({stateDir:app.stateDir,action:'revoke',deviceId:auth.device.id});assert.equal((await request(app,'/api/session',auth)).status,401);
  await request(app,'/api/logout',{...other,method:'POST',json:{}});assert.equal((await request(app,'/api/session',other)).status,401);
});
test('HTTPS cookie secure and no historical notifications; default gate denies proactive sends',async t=>{
  const stateDir=mkdtempSync(join(tmpdir(),'vaulty-https-'));const app=await startCompanion({stateDir,origin:'https://phone.example',port:0,adapter:{history:async()=>({ok:true}),chat:async()=>({ok:true})},pushSender:async()=>assert.fail('No push expected')});t.after(async()=>{await app.close();rmSync(stateDir,{recursive:true,force:true});});app.stateDir=stateDir;
  const minted=await control({stateDir,action:'pair'});const paired=await request(app,'/api/pair',{method:'POST',json:{code:minted.code,name:'Phone'}});assert.match(paired.headers['set-cookie'][0],/; Secure/);
  const sent=[];let poll=0;const watch=await fixture(t,{adapter:{newNotifications:async cursor=>{poll++;return {cursor:poll,messages:[{id:cursor===null?'historical':'new',kind:'reply',createdAt:Date.now()}]};}},pushSender:async()=>sent.push(1)});const auth=await watch.pair();await request(watch,'/api/push/subscribe',{...auth,method:'POST',json:{subscription:goodSub()}});await new Promise(r=>setTimeout(r,1150));assert.ok(poll>=2);assert.equal(sent.length,0);
});
test('consented watcher seeds latest, deduplicates repeated IDs and consults gate',async t=>{
  const sent=[],gated=[];const app=await fixture(t,{gate:async m=>{gated.push(m.id);return true;},adapter:{newNotifications:async cursor=>({cursor:'latest',messages:[{id:cursor===null?'historical':'fresh',kind:'reply',createdAt:Date.now()}]})},pushSender:async(_sub,payload)=>sent.push(payload)});const auth=await app.pair();await request(app,'/api/push/subscribe',{...auth,method:'POST',json:{subscription:goodSub()}});await new Promise(r=>setTimeout(r,2150));assert.deepEqual(sent,[{type:'message'}]);assert.ok(!gated.includes('historical'));assert.ok(gated.includes('fresh'));
});
