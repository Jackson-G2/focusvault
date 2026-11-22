import { DatabaseSync } from 'node:sqlite';
import { spawn } from 'node:child_process';
import { lstat } from 'node:fs/promises';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { DEFAULT_STATE } from '../MomentumAgent/options.mjs';
import { DEFAULT_MODEL, DEFAULT_EFFORT } from '../MomentumAgent/model-selection.mjs';

const resources = fileURLToPath(new URL('../MomentumAgent/', import.meta.url));
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

// The only remote write is a normal chat turn. Credentials, modes, tools and paths
// are never accepted from a phone; existing backend validation and locks still apply.
export function createAdapter({ agentStateDir = DEFAULT_STATE, run } = {}) {
  let closed = false;
  const children = new Set();
  const stopping = new Map();
  function stopChild(child) {
    if (!children.has(child) || stopping.has(child)) return;
    try { process.kill(-child.pid, 'SIGTERM'); } catch {}
    const escalation = setTimeout(() => {
      if (!children.has(child)) return;
      try { process.kill(-child.pid, 'SIGKILL'); } catch {}
    }, 750);
    stopping.set(child, escalation);
  }
  function forget(child) { clearTimeout(stopping.get(child)); stopping.delete(child); children.delete(child); }


  async function execute(script, args, payload, timeout = 270000) {
    if (closed) throw new Error('Companion stopped.');
    if (run) return run(script, args, payload);
    const node = script.endsWith('.mjs');
    const executable = node ? process.execPath : '/usr/bin/python3';
    const child = spawn(executable, [join(resources, script), ...args], {
      detached: true, stdio: ['pipe', 'pipe', 'ignore'],
      env: { ...process.env, OPENAI_API_KEY: '', PYTHONDONTWRITEBYTECODE: '1', NO_COLOR: '1' },
      cwd: resources,
    });
    children.add(child);
    return new Promise((resolve, reject) => {
      let output = '', overflow = false, timedOut = false;
      const terminate = () => stopChild(child);
      const timer = setTimeout(() => { timedOut = true; terminate(); }, timeout);
      child.stdout.on('data', bytes => {
        if (overflow) return;
        output += bytes.toString('utf8');
        if (Buffer.byteLength(output) > 512 * 1024) { overflow = true; output = ''; terminate(); }
      });
      child.stdin.on('error', () => {});
      child.once('error', () => { clearTimeout(timer); forget(child); reject(new Error('Mac chat helper unavailable.')); });
      child.once('close', () => {
        clearTimeout(timer); forget(child);
        if (overflow || timedOut || closed) return reject(new Error('Mac chat interrupted. Retry the same message.'));
        try { resolve(JSON.parse(output)); } catch { reject(new Error('Mac chat unavailable. Retry the same message.')); }
      });
      child.stdin.end(JSON.stringify(payload));
    });
  }

  function readLedger(fn, fallback) {
    if (closed) throw new Error('Companion stopped.');
    let db;
    try {
      db = new DatabaseSync(join(agentStateDir, 'chat.sqlite'), { readOnly: true });
      db.exec('PRAGMA busy_timeout=250');
      return fn(db);
    } catch (error) {
      // Fresh installs legitimately have no conversation yet. Corruption/lock
      // errors are not presented as empty history.
      if (String(error.message).includes('unable to open database file')) return fallback;
      throw new Error('Mac conversation is busy or unavailable.');
    } finally { db?.close(); }
  }

  async function configured() {
    try { const entry = await lstat(join(agentStateDir, 'openai-oauth.json')); return entry.isFile() && !entry.isSymbolicLink(); }
    catch { return false; }
  }

  return {
    async history() {
      const messages = readLedger(db => db.prepare(`SELECT id,role,substr(text,1,12000) AS text,created_at AS createdAt,kind FROM
        (SELECT * FROM messages ORDER BY seq DESC LIMIT 60) ORDER BY seq`).all().map(row => ({ ...row })), []);
      return { ok: true, configured: await configured(), agentOnline: true, messages, toolRuns: [], model: DEFAULT_MODEL, thinking: DEFAULT_EFFORT };
    },
    async chat(input) {
      if (!input || Object.keys(input).some(k => !['requestId', 'text'].includes(k)) || !UUID.test(input.requestId) || typeof input.text !== 'string' || !input.text.trim() || input.text.length > 2000 || input.text.includes('\0')) throw new Error('Invalid chat message.');
      const response = await execute('chat-agent.mjs', ['--state-dir', agentStateDir], { requestId: input.requestId, mode: 'chat', text: input.text });
      if (response.requestId !== input.requestId.toLowerCase() || typeof response.ok !== 'boolean' || !Array.isArray(response.messages) || response.messages.length > 60) throw new Error('Invalid Mac chat response.');
      return response;
    },
    async newNotifications(cursor) {
      return readLedger(db => {
        const latest = Number(db.prepare('SELECT COALESCE(MAX(seq),0) AS n FROM messages').get().n);
        if (cursor === undefined || cursor === null) return { cursor: latest, messages: [] };
        if (!Number.isSafeInteger(cursor) || cursor < 0) throw new Error('Invalid notification cursor.');
        const rows = db.prepare("SELECT id,kind,created_at AS createdAt,request_id AS requestId FROM messages WHERE seq>? AND role='assistant' AND kind='proactive' ORDER BY seq DESC LIMIT 1").all(cursor);
        return { cursor: latest, messages: rows.filter(row => { const age = Date.now() - Date.parse(row.createdAt); return age >= 0 && age < 90000; }).map(row => ({ ...row })) };
      }, { cursor: cursor ?? 0, messages: [] });
    },
    async notificationGate(message) {
      // Delivery gets another fresh policy check. GUI pause/rule expiry, unknown
      // activity and already-acknowledged episodes fail closed, never get bypassed.
      if (message?.kind !== 'proactive' || !UUID.test(message.requestId)) return false;
      try {
        const value = await execute('tool_service.py', ['--state-dir', agentStateDir], { mode: 'tool', tool: 'interruption_context', input: {}, eventId: message.requestId }, 28000);
        const data = value.schemaVersion === 1 ? value.data : value;
        const age = Date.now() - Date.parse(data.observedAt);
        return data.status === 'verified' && data.mayInterrupt === true && Array.isArray(data.reasons) && !data.reasons.length && age >= 0 && age <= 30000;
      } catch { return false; }
    },
    async close() {
      closed = true;
      for (const child of children) stopChild(child);
      await Promise.all([...children].map(child => new Promise(resolve => { if (child.exitCode !== null || child.signalCode !== null) resolve(); else child.once('close', resolve); })));
    },
  };
}
