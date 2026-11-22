import webPush from 'web-push';
import https from 'node:https';
import { subscription } from './security.mjs';
export function defaultPushSender(sub, payload, vapid) {
  subscription(sub);
  const details=webPush.generateRequestDetails(sub,JSON.stringify(payload),{TTL:60,vapidDetails:{subject:vapid.subject,publicKey:vapid.publicKey,privateKey:vapid.privateKey}});
  // Raw HTTPS never follows Location; provider credentials stay at the validated host.
  return new Promise((resolve,reject)=>{
    const req=https.request(details.endpoint,{method:details.method,headers:details.headers,timeout:10000},res=>{res.resume();res.on('end',()=>resolve({statusCode:res.statusCode}));});
    req.on('timeout',()=>req.destroy(Error('Push timeout')));req.on('error',reject);req.end(details.body);
  });
}
export const generateVapid = () => webPush.generateVAPIDKeys();
