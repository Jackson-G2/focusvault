import http from 'node:http';
import { DatabaseSync } from 'node:sqlite';
import { readFileSync,writeFileSync } from 'node:fs';
import { join,dirname } from 'node:path';
import { homedir } from 'node:os';
import { fileURLToPath } from 'node:url';
import { randomUUID,randomInt } from 'node:crypto';
import { hash,token,equal,privatePath,privateJSON,paths,fields,validateOrigin,subscription } from './security.mjs';
import { defaultPushSender,generateVapid } from './push.mjs';
import { DEFAULT_MODEL, DEFAULT_EFFORT } from '../MomentumAgent/model-selection.mjs';
const HERE=dirname(fileURLToPath(import.meta.url));
export const defaultStateDir=join(homedir(),'Library/Application Support/Vaulty/Companion');
const ASSETS={'/':'index.html','/index.html':'index.html','/app.js':'app.js','/styles.css':'styles.css','/sw.js':'sw.js','/manifest.webmanifest':'manifest.webmanifest','/icon-192.png':'icons/icon-192.png','/icon-512.png':'icons/icon-512.png','/apple-touch-icon.png':'icons/apple-touch-icon.png','/icons/icon-192.png':'icons/icon-192.png','/icons/icon-512.png':'icons/icon-512.png','/icons/apple-touch-icon.png':'icons/apple-touch-icon.png'};
const TYPES={html:'text/html; charset=utf-8',js:'application/javascript; charset=utf-8',css:'text/css; charset=utf-8',webmanifest:'application/manifest+json',png:'image/png'};
const fail=(status=400)=>Object.assign(Error('Request rejected'),{status});
function metadata(type) { process.stdout.write(JSON.stringify({type})+'\n'); }
function canonical(result) {
  if(!result || typeof result!=='object')throw fail(503);
  const output={};
  for(const key of ['ok','configured','agentOnline','requestId','messages','toolRuns'])if(Object.hasOwn(result,key))output[key]=result[key];
  return {...output,model:DEFAULT_MODEL,thinking:DEFAULT_EFFORT,error:result.error?'Agent unavailable':null};
}
export async function startCompanion({stateDir=defaultStateDir,origin,port=48761,adapter,notificationGate=()=>false,pushSender=defaultPushSender}) {
  origin=validateOrigin(origin);
  if(!Number.isInteger(port)||port<0||port>65535 || !adapter?.history || !adapter?.chat) throw Error('Invalid configuration');
  privatePath(stateDir,true);const p=paths(stateDir);privatePath(p.db);
  const db=new DatabaseSync(p.db);privatePath(p.db);db.exec(`PRAGMA journal_mode=DELETE; PRAGMA foreign_keys=ON;
    CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY,value TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS devices(id TEXT PRIMARY KEY,name TEXT NOT NULL,subscription TEXT);
    CREATE TABLE IF NOT EXISTS sessions(hash TEXT PRIMARY KEY,device TEXT REFERENCES devices(id) ON DELETE CASCADE,csrf TEXT NOT NULL,expires INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS pairing(hash TEXT PRIMARY KEY,expires INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS attempts(at INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS requests(id TEXT PRIMARY KEY,device TEXT NOT NULL,textHash TEXT NOT NULL,state TEXT NOT NULL,response TEXT);
    CREATE TABLE IF NOT EXISTS receipts(message TEXT NOT NULL,device TEXT NOT NULL,PRIMARY KEY(message,device));`);
  const get=(sql,...args)=>db.prepare(sql).get(...args),all=(sql,...args)=>db.prepare(sql).all(...args),run=(sql,...args)=>db.prepare(sql).run(...args);
  run("UPDATE requests SET state='failed' WHERE state='pending'");
  let secret;
  try { privatePath(p.secret);secret=readFileSync(p.secret,'utf8');if(!/^[A-Za-z0-9_-]{43}$/.test(secret)) throw Error('Invalid control secret'); }
  catch(e) { if(e.code!=='ENOENT')throw e;secret=token();writeFileSync(p.secret,secret,{mode:0o600,flag:'wx'}); }
  let vapid=get("SELECT value FROM settings WHERE key='vapid'");
  if(!vapid){vapid=generateVapid();run("INSERT INTO settings VALUES('vapid',?)",JSON.stringify(vapid));}else vapid=JSON.parse(vapid.value);
  vapid={...vapid,subject:origin};
  let actualPort,active=null,closed=false,timer,watchBusy=false,cursor;
  const secure=origin.startsWith('https:');
  const devices=()=>all('SELECT id,name,subscription FROM devices').map(d=>({id:d.id,name:d.name,pushEnabled:!!d.subscription}));
  const status=()=>({ok:true,running:true,port:actualPort,origin,devices:devices(),httpsReady:secure});
  const sessionResult=d=>({paired:true,device:{id:d.id,name:d.name},csrf:d.csrf,...(typeof adapter.configured==='boolean'?{configured:adapter.configured}:{}),model:DEFAULT_MODEL,thinking:DEFAULT_EFFORT,pushEnabled:!!d.subscription,publicKey:vapid.publicKey,agentOnline:adapter.agentOnline??true});
  function revoke(id){run('DELETE FROM devices WHERE id=?',id);run('DELETE FROM requests WHERE device=?',id);run('DELETE FROM receipts WHERE device=?',id);metadata('devices_changed');}
  async function send(deviceId,messageId){
    const d=get('SELECT subscription FROM devices WHERE id=?',deviceId);if(!d?.subscription)return false;
    const receipt=run('INSERT OR IGNORE INTO receipts VALUES(?,?)',messageId,deviceId);if(!receipt.changes)return false;
    try { const r=await pushSender(JSON.parse(d.subscription),{type:'message'},vapid);if(r?.statusCode===410){run('UPDATE devices SET subscription=NULL WHERE id=?',deviceId);metadata('devices_changed');} return Number.isInteger(r?.statusCode) && r.statusCode>=200 && r.statusCode<300; }
    catch(e){if(e?.statusCode===410){run('UPDATE devices SET subscription=NULL WHERE id=?',deviceId);metadata('devices_changed');}return false;}
    return false;
  }
  async function body(req){
    if(!/^application\/json(?:\s*;\s*charset=utf-8)?$/i.test(req.headers['content-type']??''))throw fail(415);
    if(Number(req.headers['content-length'])>8192)throw fail(413);
    const chunks=[];let length=0;for await(const chunk of req){length+=chunk.length;if(length>8192)throw fail(413);chunks.push(chunk);}
    try{return JSON.parse(Buffer.concat(chunks).toString('utf8'));}catch{throw fail();}
  }
  const server=http.createServer(async(req,res)=>{
    res.setHeader('Cache-Control','no-store');res.setHeader('X-Content-Type-Options','nosniff');res.setHeader('X-Frame-Options','DENY');res.setHeader('Referrer-Policy','no-referrer');
    res.setHeader('Content-Security-Policy',"default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; worker-src 'self'; manifest-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'");
    const json=(value,status=200)=>{res.writeHead(status,{'Content-Type':'application/json; charset=utf-8'});res.end(JSON.stringify(value));};
    try{
      const path=req.url;const control=path?.startsWith('/control/');
      const remote=req.socket.remoteAddress;
      if(!['127.0.0.1','::ffff:127.0.0.1','::1'].includes(remote))throw fail(403);
      if(control){
        if(![`127.0.0.1:${actualPort}`,`localhost:${actualPort}`].includes(req.headers.host) || req.headers.origin || req.headers['x-forwarded-host'] || req.headers['x-forwarded-for'] || req.headers.forwarded || !equal(req.headers.authorization,`Bearer ${secret}`))throw fail(403);
        if(path==='/control/status' && req.method==='GET')return json(status());
        if(req.method!=='POST')throw fail(405);const b=await body(req);
        if(path==='/control/pair'){
          fields(b,[]);if(get('SELECT COUNT(*) n FROM devices').n>=8)throw fail(409);
          const code=Array.from({length:8},()=> 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'[randomInt(32)]).join('');const expiresAt=Date.now()+5*60e3;
          run('DELETE FROM pairing');run('INSERT INTO pairing VALUES(?,?)',hash(code),expiresAt);return json({...status(),code,expiresAt});
        }
        fields(b,['deviceId']);if(typeof b.deviceId!=='string'||!get('SELECT id FROM devices WHERE id=?',b.deviceId))throw fail(404);
        if(path==='/control/revoke'){revoke(b.deviceId);return json(status());}
        if(path==='/control/push-test'){const accepted=await send(b.deviceId,'test:'+randomUUID());return json({ok:accepted,accepted});}throw fail(404);
      }
      if(![new URL(origin).host,`127.0.0.1:${actualPort}`,`localhost:${actualPort}`].includes(req.headers.host))throw fail(403);
      if(req.headers.origin && req.headers.origin!==origin)throw fail(403);
      if(req.method==='GET' && ASSETS[path]){
        let contents;try{contents=readFileSync(join(HERE,'public',ASSETS[path]));}catch{throw fail(404);}
        res.writeHead(200,{'Content-Type':TYPES[ASSETS[path].split('.').pop()]});return res.end(contents);
      }
      if(path==='/api/pair' && req.method==='POST'){
        if(req.headers.origin!==origin)throw fail(403);const b=await body(req);fields(b,['code','name']);
        if(typeof b.code!=='string'||! /^[A-Z2-9]{8}$/.test(b.code) || typeof b.name!=='string'||b.name.trim().length<1||b.name.length>80)throw fail();
        const now=Date.now();run('DELETE FROM attempts WHERE at<?',now-10*60e3);if(get('SELECT COUNT(*) n FROM attempts').n>=5)throw fail(429);
        const pair=get('SELECT * FROM pairing WHERE hash=? AND expires>?',hash(b.code),now);
        if(!pair){run('INSERT INTO attempts VALUES(?)',now);throw fail(401);}if(get('SELECT COUNT(*) n FROM devices').n>=8)throw fail(409);
        const id=randomUUID(),cookie=token(),csrf=token();db.exec('BEGIN');
        try{run('DELETE FROM pairing WHERE hash=?',pair.hash);run('INSERT INTO devices(id,name) VALUES(?,?)',id,b.name.trim());run('INSERT INTO sessions VALUES(?,?,?,?)',hash(cookie),id,csrf,now+30*86400e3);db.exec('COMMIT');}catch(e){db.exec('ROLLBACK');throw e;}
        res.setHeader('Set-Cookie',`vaulty_session=${cookie}; HttpOnly; SameSite=Strict; Path=/; Max-Age=2592000${secure?'; Secure':''}`);metadata('devices_changed');return json(sessionResult({id,name:b.name.trim(),csrf}));
      }
      if(!path?.startsWith('/api/'))throw fail(404);
      const cookies=(req.headers.cookie??'').split(';').map(x=>x.trim()).filter(x=>x.startsWith('vaulty_session='));
      if(cookies.length!==1)throw fail(401);const cookie=cookies[0].slice(15);if(!/^[A-Za-z0-9_-]{43}$/.test(cookie))throw fail(401);
      const d=get('SELECT devices.*,sessions.csrf FROM sessions JOIN devices ON devices.id=sessions.device WHERE sessions.hash=? AND expires>?',hash(cookie),Date.now());if(!d)throw fail(401);
      if(path==='/api/session' && req.method==='GET')return json(sessionResult(d));
      if(path==='/api/history' && req.method==='GET')return json(canonical(await adapter.history()));
      if(req.method!=='POST')throw fail(405);
      if(req.headers.origin!==origin||!equal(req.headers['x-vaulty-csrf'],d.csrf))throw fail(403);
      const b=await body(req);
      if(path==='/api/logout'){fields(b,[]);revoke(d.id);res.setHeader('Set-Cookie',`vaulty_session=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0${secure?'; Secure':''}`);return json({ok:true});}
      if(path==='/api/push/subscribe'){fields(b,['subscription']);const sub=subscription(b.subscription);run('UPDATE devices SET subscription=? WHERE id=?',JSON.stringify(sub),d.id);metadata('devices_changed');return json({ok:true});}
      if(path==='/api/push/unsubscribe'){fields(b,[]);run('UPDATE devices SET subscription=NULL WHERE id=?',d.id);metadata('devices_changed');return json({ok:true});}
      if(path==='/api/push/test'){fields(b,[]);return json({accepted:await send(d.id,'test:'+randomUUID())});}
      if(path==='/api/chat'){
        fields(b,['requestId','text']);if(typeof b.requestId!=='string'||! /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(b.requestId)||typeof b.text!=='string'||!b.text.trim()||b.text.length>2000||b.text.includes('\0'))throw fail();
        b.requestId=b.requestId.toLowerCase();
        const old=get('SELECT * FROM requests WHERE id=?',b.requestId);
        if(old){if(old.device!==d.id||old.textHash!==hash(b.text))throw fail(409);if(old.state==='done')return json(old.response?JSON.parse(old.response):canonical(await adapter.history()));if(active?.id===b.requestId)return json(await active.promise);if(old.state!=='failed')throw fail(409);}
        if(active)throw fail(409);
        if(old)run("UPDATE requests SET state='pending',response=NULL WHERE id=?",b.requestId);else run('INSERT INTO requests VALUES(?,?,?,\'pending\',NULL)',b.requestId,d.id,hash(b.text));
        const promise=(async()=>{try{
          const result=await adapter.chat({requestId:b.requestId,text:b.text});const safe=canonical(result);
          run("UPDATE requests SET state=?,response=? WHERE id=?",safe.ok===true?'done':'failed',safe.ok===true?JSON.stringify(safe):null,b.requestId);run("UPDATE requests SET response=NULL WHERE state='done' AND id NOT IN (SELECT id FROM requests WHERE state='done' ORDER BY rowid DESC LIMIT 32)");metadata('conversation_changed');if(safe.ok===true)await send(d.id,'chat:'+b.requestId);return safe;
        }catch{run("UPDATE requests SET state='failed' WHERE id=?",b.requestId);throw fail(503);}finally{active=null;}})();active={id:b.requestId,promise};return json(await promise);
      }
      throw fail(404);
    }catch(e){if(!res.headersSent)json({ok:false,error:e.status===401?'Unauthorized':e.status===429?'Try again later':'Request unavailable'},e.status??400);else res.end();}
  });
  server.requestTimeout=15000;server.headersTimeout=10000;
  try{await new Promise((resolve,reject)=>{server.once('error',reject);server.listen(port,'127.0.0.1',resolve);});}catch(e){await adapter.close?.();db.close();throw e;}actualPort=server.address().port;
  // Ephemeral ports are for injected local development tests, never CLI production.
  if(port===0 && !secure){const u=new URL(origin);u.port=String(actualPort);origin=u.origin;}
  privateJSON(p.config,{origin,port:actualPort});
  if(adapter.newNotifications){
    try{cursor=(await adapter.newNotifications(null)).cursor;}catch{cursor=undefined;}
    timer=setInterval(async()=>{
      if(closed||watchBusy)return;watchBusy=true;
      try{const batch=await adapter.newNotifications(cursor??null);const seeded=cursor!==undefined;cursor=batch.cursor;if(!seeded)return;
        for(const message of batch.messages??[]){if(typeof message.id!=='string'||message.id.length>200||!(await notificationGate(message)))continue;
          for(const d of devices())if(d.pushEnabled && await notificationGate(message))await send(d.id,'watch:'+message.id);
        }
      }catch{}finally{watchBusy=false;}
    },1000);timer.unref();
  }
  metadata('ready');
  return {server,port:actualPort,origin,close:async()=>{if(closed)return;closed=true;clearInterval(timer);await adapter.close?.();await new Promise(resolve=>{server.close(resolve);server.closeIdleConnections();});if(active)await active.promise.catch(()=>{});while(watchBusy)await new Promise(r=>setTimeout(r,10));db.close();}};
}
export function parseArgs(argv,allowed){const result={};for(let i=0;i<argv.length;i+=2){const k=argv[i];if(!allowed.includes(k)||!argv[i+1]||argv[i+1].startsWith('--')||Object.hasOwn(result,k))throw Error('Invalid arguments');result[k]=argv[i+1];}return result;}
if(process.argv[1] && fileURLToPath(import.meta.url)===process.argv[1]){
  try{const args=parseArgs(process.argv.slice(2),['--origin','--port','--state-dir','--agent-state-dir']);if(!args['--origin'])throw Error('Origin required');
    const {createAdapter}=await import('./bridge.mjs');const adapter=await createAdapter({agentStateDir:args['--agent-state-dir']});
    const app=await startCompanion({stateDir:args['--state-dir'],origin:args['--origin'],port:args['--port']?Number(args['--port']):48761,adapter,notificationGate:adapter.notificationGate?.bind(adapter)});
    for(const signal of ['SIGINT','SIGTERM'])process.once(signal,()=>{app.close().then(()=>process.exit(0),()=>process.exit(1));});
  }catch{process.stderr.write('Companion startup failed\n');process.exitCode=1;}
}
