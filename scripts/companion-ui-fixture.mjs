// Isolated browser QA only. Never used by the production CLI or native runtime.
import { mkdtemp, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';
import { startCompanion } from '../Companion/server.mjs';
import { control } from '../Companion/control.mjs';
const stateDir = await mkdtemp(join(tmpdir(), 'vaulty-phone-browser-'));
const messages = [];
const adapter = {
  agentOnline: true, configured: true,
  history: async () => ({ok:true,configured:true,messages,toolRuns:[]}),
  chat: async ({requestId,text}) => {
    messages.push({id:randomUUID(),role:'user',text,createdAt:new Date().toISOString(),kind:'chat'},
      {id:randomUUID(),role:'assistant',text:'Fixture — not live AI. Pick the next small move. You can fix the rest after that.',createdAt:new Date().toISOString(),kind:'chat'});
    return {ok:true,configured:true,requestId,messages,toolRuns:[]};
  },
  close:async()=>{},
};
const app = await startCompanion({stateDir,origin:'http://127.0.0.1:48762',port:48762,adapter,pushSender:async()=>({statusCode:201})});
const pair = await control({action:'pair',stateDir});
await writeFile(join(stateDir,'browser-pair.json'), JSON.stringify({code:pair.code}), {mode:0o600});
console.log(JSON.stringify({event:'qa_ready',port:app.port,stateDir,fixture:true}));
for(const signal of ['SIGINT','SIGTERM']) process.once(signal,async()=>{await app.close();await rm(stateDir,{recursive:true,force:true});process.exit(0);});
