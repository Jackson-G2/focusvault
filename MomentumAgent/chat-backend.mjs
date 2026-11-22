import { DatabaseSync } from 'node:sqlite';
import { mkdir, chmod } from 'node:fs/promises';
import { join } from 'node:path';
import { randomUUID, createHash } from 'node:crypto';
import { ownerLock } from './platform.mjs';
import { ownModels } from './models.mjs';
import { createChatTools, validateToolCall } from './chat-tools.mjs';
import { CHAT_SYSTEM, PROACTIVE_PROMPT } from './prompts.mjs';
import { modelSelection, DEFAULT_EFFORT } from './model-selection.mjs';
import { claudeModels } from './claude-models.mjs';
import { requiresOpenAIReconnect } from './auth-session.mjs';

export const SETUP_ERROR = 'Connect OpenAI in account settings to chat.';
export const GENERATION_ERROR = 'OpenAI couldn’t finish. Check your account connection and retry.';
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
export function validateChatRequest(value) {
  if (!value || typeof value !== 'object' || Array.isArray(value) || Object.keys(value).some(k => !['requestId','mode','text'].includes(k)) ||
      typeof value.requestId !== 'string' || !UUID.test(value.requestId) || !['status','history','chat','proactive'].includes(value.mode) ||
      (value.text !== undefined && (typeof value.text !== 'string' || value.text.length > 2000 || value.text.includes('\0'))) ||
      (value.mode === 'chat' && !value.text?.trim()) || (['status','history'].includes(value.mode) && value.text !== undefined)) throw new Error('Invalid request: UUID requestId, supported mode and chat text of 1..2000 characters required');
  return { requestId: value.requestId.toLowerCase(), mode: value.mode, ...(value.text !== undefined ? { text: value.text.trim() } : {}) };
}

export class ChatLedger {
  constructor(path) {
    this.db = new DatabaseSync(path);
    this.db.exec(`PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL; PRAGMA secure_delete=ON; PRAGMA busy_timeout=1000;
      CREATE TABLE IF NOT EXISTS requests (id TEXT PRIMARY KEY, fingerprint TEXT NOT NULL, completed INTEGER NOT NULL DEFAULT 0, receipts TEXT NOT NULL DEFAULT '[]');
      CREATE TABLE IF NOT EXISTS messages (seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE, request_id TEXT NOT NULL, role TEXT NOT NULL, text TEXT NOT NULL, created_at TEXT NOT NULL, kind TEXT NOT NULL, UNIQUE(request_id,role));`);
  }
  transaction(fn) {
    this.db.exec('BEGIN IMMEDIATE');
    try { const result = fn(); this.db.exec('COMMIT'); return result; } catch (e) { this.db.exec('ROLLBACK'); throw e; }
  }
  admit(request) {
    const fingerprint = createHash('sha256').update(JSON.stringify({ mode: request.mode, text: request.text ?? '' })).digest('hex');
    return this.transaction(() => {
      const prior = this.db.prepare('SELECT * FROM requests WHERE id=?').get(request.requestId);
      if (prior && prior.fingerprint !== fingerprint) throw new Error('Request ID already used for different content');
      if (prior) return prior;
      this.db.prepare('INSERT INTO requests(id,fingerprint) VALUES(?,?)').run(request.requestId, fingerprint);
      if (request.text) this.append(request.requestId, 'user', request.text, request.mode);
      this.prune();
      return { completed: 0, receipts: '[]' };
    });
  }
  append(requestId, role, text, kind) {
    this.db.prepare('INSERT INTO messages(id,request_id,role,text,created_at,kind) VALUES(?,?,?,?,?,?)').run(randomUUID(), requestId, role, text, new Date().toISOString(), kind);
  }
  prune() { this.db.exec('DELETE FROM messages WHERE seq NOT IN (SELECT seq FROM messages ORDER BY seq DESC LIMIT 60)'); }
  history() {
    return this.db.prepare('SELECT id,role,text,created_at AS createdAt,kind FROM (SELECT * FROM messages ORDER BY seq DESC LIMIT 60) ORDER BY seq').all().map(x => ({ ...x }));
  }
  receipt(requestId, receipt) {
    const items = JSON.parse(this.db.prepare('SELECT receipts FROM requests WHERE id=?').get(requestId).receipts);
    items.push(receipt);
    this.db.prepare('UPDATE requests SET receipts=? WHERE id=?').run(JSON.stringify(items.slice(-24)), requestId);
  }
  receipts(requestId) { return JSON.parse(this.db.prepare('SELECT receipts FROM requests WHERE id=?').get(requestId)?.receipts ?? '[]'); }
  complete(request, text) {
    this.transaction(() => {
      if (this.db.prepare('SELECT completed FROM requests WHERE id=?').get(request.requestId).completed) return;
      this.append(request.requestId, 'assistant', text, request.mode);
      this.db.prepare('UPDATE requests SET completed=1 WHERE id=?').run(request.requestId);
      this.prune();
    });
  }
  close() { this.db.close(); }
}

const SYSTEM = CHAT_SYSTEM;
const ZERO_USAGE = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };
function transcript(history, model) {
  let size = 0;
  const selected = [];
  for (const entry of [...history].reverse()) {
    if (size + entry.text.length > 22000) break;
    size += entry.text.length;
    if (entry.role === 'user') selected.push({ role: 'user', content: entry.text, timestamp: Date.parse(entry.createdAt) });
    if (entry.role === 'assistant') selected.push({ role: 'assistant', content: [{ type: 'text', text: entry.text }], timestamp: Date.parse(entry.createdAt), api: model.api, provider: model.provider ?? 'openai', model: model.id, usage: ZERO_USAGE, stopReason: 'stop' });
  }
  return selected.reverse();
}

class ProactiveHeld extends Error {}
class ReconnectRequired extends Error {}
const PROACTIVE_HOLD = 'Proactive message held: current interruption coverage is not verified.';
function requireProactiveEvidence(result) {
  let body;
  try { body = JSON.parse(result.content?.[0]?.text); } catch { throw new ProactiveHeld(PROACTIVE_HOLD); }
  if (body?.schemaVersion === 1) body = body.data;
  const age = Date.now() - Date.parse(body?.observedAt);
  if (body?.mayInterrupt !== true || body?.status !== 'verified' || !Array.isArray(body.reasons) || body.reasons.length || !Number.isFinite(age) || age < 0 || age > 30000) throw new ProactiveHeld(PROACTIVE_HOLD);
}

export async function runChatLoop({ models, model, history, request, tools, signal, onReceipt, effort = DEFAULT_EFFORT }) {
  const priorHistory = request.text && history.at(-1)?.role === 'user' && history.at(-1)?.text === request.text ? history.slice(0, -1) : history;
  const messages = [{ role: 'system', content: SYSTEM, timestamp: Date.now() }, ...transcript(priorHistory, model)];
  // Retry an older logical request against current history, even if its original user row was pruned.
  if (request.text) messages.push({ role: 'user', content: request.text, timestamp: Date.now() });
  if (request.mode === 'proactive') {
    messages.push({ role: 'user', content: PROACTIVE_PROMPT, timestamp: Date.now() });
    // Evidence refreshed deterministically, not dependent on the model remembering to call tools.
    const refreshNames = ['read_context', ...(tools.definitions.some(t => t.name === 'calendar_context') ? ['calendar_context'] : []), 'interruption_context'];
    for (const name of refreshNames) {
      const call = { type: 'toolCall', id: `refresh_${name}`, name, arguments: {} };
      messages.push({ role: 'assistant', content: [call], timestamp: Date.now(), api: model.api, provider: model.provider ?? 'openai', model: model.id, usage: ZERO_USAGE, stopReason: 'toolUse' });
      const refreshed = await executeResult(call, tools, signal, onReceipt);
      messages.push(refreshed);
      if (name === 'interruption_context') requireProactiveEvidence(refreshed);
    }
  }
  for (let turn = 0; turn < 4; turn++) {
    signal?.throwIfAborted();
    const response = await models.complete(model, { messages, tools: tools.definitions }, { signal, reasoningEffort: effort, maxTokens: 16384, timeoutMs: 180000, maxRetries: 0 });
    if (model.provider === 'openai' && requiresOpenAIReconnect(response)) throw new ReconnectRequired();
    if (!response || ['error','aborted','length','pending','deferred'].includes(response.stopReason) || !Array.isArray(response.content)) throw new Error(GENERATION_ERROR);
    const calls = response.content.filter(x => x.type === 'toolCall');
    if (!calls.length) {
      const text = response.content.filter(x => x.type === 'text').map(x => x.text).join('\n').trim();
      if (!text || text.length > 4000 || text.includes('\0') || /<\/?(?:think|analysis|reasoning)>/i.test(text)) throw new Error(GENERATION_ERROR);
      if (request.mode === 'proactive') {
        const latest = await executeResult({ type: 'toolCall', id: 'delivery_interruption_check', name: 'interruption_context', arguments: {} }, tools, signal, onReceipt);
        requireProactiveEvidence(latest);
      }
      return text;
    }
    if (calls.length > 6 || turn === 3) throw new Error(GENERATION_ERROR);
    // Keep provider signatures/ephemeral reasoning only in memory for the tool continuation.
    messages.push(response);
    const ids = new Set();
    for (const call of calls) {
      if (typeof call.id !== 'string' || !/^[\x21-\x7e]{1,1024}$/.test(call.id) || typeof call.name !== 'string' || !/^[A-Za-z0-9_]{1,100}$/.test(call.name)) throw new Error(GENERATION_ERROR);
      if (ids.has(call.id)) throw new Error(GENERATION_ERROR);
      ids.add(call.id);
      messages.push(await executeResult(call, tools, signal, onReceipt));
    }
  }
  throw new Error(GENERATION_ERROR);
}
async function executeResult(call, tools, signal, onReceipt) {
  let body, status = 'ok';
  try {
    validateToolCall(call, tools.definitions);
    body = await tools.execute(call, signal);
    if (Buffer.byteLength(JSON.stringify(body) ?? '') > 32000) throw new Error('Tool output bound');
    if (body?.schemaVersion === 1 && typeof body.status === 'string') status = body.status;
    else if (body?.ok === false || ['unavailable','unknown','not_collected','denied','error','hold','partial','not_connected'].includes(body?.status)) status = body.status ?? 'unavailable';
  } catch {
    // Invalid names cannot be reflected into receipt/UI as arbitrary model text.
    status = tools.definitions.some(t => t.name === call.name) ? 'error' : 'rejected';
    body = { status, error: 'Read tool unavailable or request rejected; no evidence inferred.' };
  }
  const known = tools.definitions.some(t => t.name === call.name);
  const name = known ? call.name : 'rejected_tool';
  onReceipt({ name, status, observedAt: new Date().toISOString() });
  return { role: 'toolResult', toolCallId: call.id, toolName: call.name, content: [{ type: 'text', text: JSON.stringify(body) }], isError: ['error','rejected'].includes(status), timestamp: Date.now() };
}

// Hooks are import-only offline test dependencies; the CLI never accepts model/tool overrides.
export async function chatRequest(input, options, hooks = {}) {
  const request = validateChatRequest(input);
  const route = modelSelection(options.subscription, options.modelId);
  const release = await (hooks.ownerLock ?? ownerLock)(options.stateDir);
  let ledger;
  let configured = false;
  try {
    await mkdir(options.stateDir, { recursive: true, mode: 0o700 });
    const path = join(options.stateDir, 'chat.sqlite');
    ledger = new ChatLedger(path);
    await chmod(path, 0o600);
    const result = error => ({ ok: !error, requestId: request.requestId, configured, messages: ledger.history(), toolRuns: ledger.receipts(request.requestId), ...(error ? { error } : {}) });
    let prior, admissionError;
    if (!['status','history'].includes(request.mode)) {
      try { prior = ledger.admit(request); } catch (error) {
        if (error.message !== 'Request ID already used for different content') throw error;
        admissionError = error.message;
      }
    }
    const isClaude = route.subscription === 'claude';
    const provider = isClaude ? 'claude' : 'openai';
    const models = isClaude ? (hooks.claudeModels ?? claudeModels)() : (hooks.ownModels ?? ownModels)(options.stateDir).models;
    const setupError = isClaude ? 'Sign into Claude Code with your subscription, then refresh Momentum.' : SETUP_ERROR;
    try { configured = (await models.checkAuth(provider, { signal: AbortSignal.any([AbortSignal.timeout(10000), ...(hooks.signal ? [hooks.signal] : [])]) }))?.type === 'oauth'; }
    catch { return result('Selected subscription credentials are unavailable. No fallback response was generated.'); }
    if (admissionError) return result(admissionError);
    if (['status','history'].includes(request.mode)) return result(configured ? undefined : setupError);
    if (prior.completed) return result();
    if (!configured) return result(setupError);
    const model = models.getModel(provider, route.modelId);
    if (!model) return result('Requested model is unavailable. No fallback response was generated.');
    const controller = new AbortController();
    const cancel = () => controller.abort();
    hooks.signal?.addEventListener('abort', cancel, { once: true });
    if (hooks.signal?.aborted) controller.abort();
    const timer = setTimeout(cancel, 240000);
    try {
      const tools = await (hooks.createChatTools ?? createChatTools)({ ...options, proactiveEventId: request.mode === 'proactive' ? request.requestId : undefined });
      const text = await runChatLoop({ models, model, history: ledger.history(), request, tools, effort: route.effort, signal: controller.signal, onReceipt: r => ledger.receipt(request.requestId, r) });
      ledger.complete(request, text);
      return result();
    } catch (error) {
      if (error instanceof ReconnectRequired) {
        configured = false;
        return result('OpenAI rejected this saved sign-in. Reconnect through account settings, then retry.');
      }
      return result(error instanceof ProactiveHeld ? PROACTIVE_HOLD : isClaude ? 'Claude couldn’t finish. Check your Claude Code subscription and retry.' : GENERATION_ERROR);
    }
    finally { clearTimeout(timer); hooks.signal?.removeEventListener('abort', cancel); }
  } finally { ledger?.close(); await release(); }
}
