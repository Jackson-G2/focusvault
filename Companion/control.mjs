import http from 'node:http';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { defaultStateDir,parseArgs } from './server.mjs';
import { paths,readJSON,privatePath,validateOrigin } from './security.mjs';
export async function control({action,stateDir=defaultStateDir,origin,deviceId}) {
  if(!['status','pair','revoke','push-test'].includes(action))throw Error('Invalid action');
  const p=paths(stateDir),config=readJSON(p.config);if(origin && validateOrigin(origin)!==config.origin)throw Error('Origin mismatch');
  if(!Number.isInteger(config.port)||config.port<1||config.port>65535)throw Error('Invalid configuration');
  privatePath(p.secret);const secret=readFileSync(p.secret,'utf8');if(!/^[A-Za-z0-9_-]{43}$/.test(secret))throw Error('Invalid secret');
  const write=action!=='status',data=JSON.stringify(['revoke','push-test'].includes(action)?{deviceId}:{});
  if(['revoke','push-test'].includes(action) && typeof deviceId!=='string')throw Error('Device ID required');
  return new Promise((resolve,reject)=>{
    const req=http.request({hostname:'127.0.0.1',port:config.port,path:'/control/'+action,method:write?'POST':'GET',timeout:10000,headers:{Authorization:'Bearer '+secret,...(write?{'Content-Type':'application/json','Content-Length':Buffer.byteLength(data)}:{})}},res=>{
      let length=0,chunks=[];res.on('data',chunk=>{length+=chunk.length;if(length>16384)req.destroy(Error('Response too large'));else chunks.push(chunk);});
      res.on('end',()=>{try{if(res.statusCode!==200)throw Error('Control unavailable');resolve(JSON.parse(Buffer.concat(chunks).toString('utf8')));}catch(e){reject(e);}});res.on('error',reject);
    });req.on('timeout',()=>req.destroy(Error('Control timeout')));req.on('error',reject);req.end(write?data:undefined);
  });
}
if(process.argv[1] && fileURLToPath(import.meta.url)===process.argv[1]){
  try{const args=parseArgs(process.argv.slice(2),['--action','--state-dir','--origin','--device-id']);const result=await control({action:args['--action'],stateDir:args['--state-dir'],origin:args['--origin'],deviceId:args['--device-id']});process.stdout.write(JSON.stringify(result)+'\n');}
  catch{process.stdout.write(JSON.stringify({ok:false,running:false,error:'Control unavailable'})+'\n');process.exitCode=1;}
}
