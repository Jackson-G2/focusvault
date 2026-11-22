import { createHash, randomBytes, timingSafeEqual } from 'node:crypto';
import { lstatSync, mkdirSync, chmodSync, readFileSync, writeFileSync, renameSync } from 'node:fs';
import { join } from 'node:path';
export const hash = value => createHash('sha256').update(value).digest('hex');
export const token = () => randomBytes(32).toString('base64url');
export const equal = (a,b) => typeof a === 'string' && typeof b === 'string' && timingSafeEqual(Buffer.from(hash(a)),Buffer.from(hash(b)));
export function privatePath(path, directory=false) {
  try { const s=lstatSync(path); if(s.isSymbolicLink() || (directory ? !s.isDirectory() : !s.isFile())) throw Error('Unsafe state path'); chmodSync(path,directory?0o700:0o600); }
  catch(e) { if(e.code !== 'ENOENT') throw e; if(directory) mkdirSync(path,{recursive:true,mode:0o700}); }
  return path;
}
export function privateJSON(path, value) {
  privatePath(path); const temp=path+'.'+token()+'.tmp';
  writeFileSync(temp,JSON.stringify(value),{mode:0o600,flag:'wx'}); renameSync(temp,path);
}
export function readJSON(path) { privatePath(path); return JSON.parse(readFileSync(path,'utf8')); }
export function validateOrigin(value) {
  const u=new URL(value);
  if(u.username || u.password || u.search || u.hash || u.pathname !== '/' || !['https:','http:'].includes(u.protocol)) throw Error('Invalid origin');
  if(u.protocol==='http:' && !['localhost','127.0.0.1','[::1]'].includes(u.hostname)) throw Error('HTTP requires localhost');
  return u.origin;
}
export function subscription(value) {
  fields(value,['endpoint','keys']); fields(value.keys,['p256dh','auth']);
  if(typeof value.endpoint !== 'string' || value.endpoint.length>2048) throw Error('Invalid subscription');
  const u=new URL(value.endpoint);
  // URL normalizes :443 away, so check the original authority as well.
  if(u.protocol!=='https:' || u.username || u.password || u.port || u.hash || !['web.push.apple.com','fcm.googleapis.com','updates.push.services.mozilla.com'].includes(u.hostname) || /:\d+(?:\/|$)/.test(value.endpoint.slice(8))) throw Error('Invalid subscription');
  for(const [key,size] of [['p256dh',65],['auth',16]]) {
    const s=value.keys[key]; if(typeof s!=='string' || !/^[A-Za-z0-9_-]+={0,2}$/.test(s) || Buffer.from(s,'base64url').length!==size || Buffer.from(s,'base64url').toString('base64url')!==s.replace(/=+$/,'')) throw Error('Invalid subscription');
  }
  if(Buffer.from(value.keys.p256dh,'base64url')[0]!==4) throw Error('Invalid subscription');
  return {endpoint:u.href,keys:{p256dh:value.keys.p256dh,auth:value.keys.auth}};
}
export function fields(value, allowed) { if(!value || typeof value!=='object' || Array.isArray(value) || Object.keys(value).some(k=>!allowed.includes(k)) || allowed.some(k=>!Object.hasOwn(value,k))) throw Error('Invalid fields'); }
export const paths = dir => ({secret:join(dir,'control-secret'),config:join(dir,'gateway.json'),db:join(dir,'companion.sqlite')});
