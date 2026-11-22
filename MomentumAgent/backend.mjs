import { BACKGROUND_CONTEXT } from '@earendil-works/chord/context';
import { Harness, createRegistry, defineDoc, defineTask, defineExtension } from '@earendil-works/pi-durable';
import { openNodeSqliteStorage } from '@earendil-works/pi-durable/storage/sqlite/node';
import { join } from 'node:path';
import { chmod } from 'node:fs/promises';
import { readContext } from './platform.mjs';
import { ownModels, modelAction } from './models.mjs';

export const Requests = defineDoc({ kind: 'momentum.requests', version: 1, scope: 'conversation', history: 'latest', fork: 'initial', initial: () => ({ items: {} }) });
export function validateRequest(request) {
  if (!request || typeof request !== 'object' || Array.isArray(request) ||
      Object.keys(request).some(k => !['requestId','mode','limit'].includes(k)) ||
      typeof request.requestId !== 'string' || !/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(request.requestId) ||
      request.mode !== 'checkin' || !Number.isInteger(request.limit) || request.limit < 1 || request.limit > 8) {
    throw new Error('Invalid request: UUID requestId, mode checkin and integer limit 1..8 required');
  }
  return { ...request, requestId: request.requestId.toLowerCase() };
}
export function groundedAction(context) {
  const source = context.candidates[0] ?? context.schedule[0];
  if (!source) throw new Error('No career or schedule reference available; no action inferred');
  const candidate = context.candidates.length > 0;
  const text = (source.nextAction ?? source.text).split(/(?<=\.)\s/)[0].replace(/\[([^\]]+)\]\([^)]*\)/g, '$1').replace(/\[\[([^\]|]+)(?:\|([^\]]+))?\]\]/g, (_, path, label) => label ?? path).replace(/https?:\/\/\S+/g, '').replace(/[`*_<>]/g, '').trim();
  return {
    title: candidate ? (source.kind === 'adviser-action' ? text.slice(0, 100) : `Verify: ${text.slice(0, 80)}`) : "Check today's schedule before choosing work",
    reason: candidate ? (source.kind === 'adviser-action' ? 'Your adviser register lists this step. Current completion is unverified; check the real result before another build.' : 'This is listed, not verified pending. Confirm it still matters; if unfinished, take one small step.') : 'The schedule is available, but its entries may be stale. Confirm your next available work block.',
    minutes: candidate ? 10 : 5, sourcePath: source.path, sourceLine: source.line,
  };
}
export function validateAction(action, context) {
  const available = [...context.candidates, ...context.schedule];
  if (!action || typeof action.title !== 'string' || !action.title.trim() || action.title.length > 100 ||
      typeof action.reason !== 'string' || !action.reason.trim() || action.reason.length > 220 ||
      !Number.isInteger(action.minutes) || action.minutes < 1 || action.minutes > 240 ||
      !available.some(x => x.path === action.sourcePath && x.line === action.sourceLine)) throw new Error('Invalid or ungrounded action');
  // AI chooses a supplied reference and estimate, never invents task status.
  // Final wording comes from the same source-qualified verification wrapper as offline mode.
  const source = available.find(x => x.path === action.sourcePath && x.line === action.sourceLine);
  const candidate = context.candidates.includes(source);
  const canonical = groundedAction({ candidates: candidate ? [source] : [], schedule: candidate ? [] : [source] });
  return { ...canonical, minutes: action.minutes };
}

// Every invocation/recovery reads current sources anew; no raw private context is persisted in checkpoints.
export async function checkin(request, options) {
  const ctx = BACKGROUND_CONTEXT;
  const { models } = ownModels(options.stateDir);
  const task = defineTask({
    name: 'momentum.checkin', version: 1, initial: () => ({ phase: 'refresh' }),
    phases: { refresh: async (task, runtime, context) => {
      // A new interactive request supersedes cancelled/unfinished older work.
      // In particular, choosing source-based must never revive an old model call.
      if (task.input.requestId !== request.requestId || task.input.reasoningMode !== (options.reasoningMode ?? 'source-based') ||
          (task.input.reasoningMode === 'model' && task.input.modelId !== (options.modelId ?? 'gpt-6-sol'))) {
        await runtime.commit(() => ({ status: 'terminal', outcome: { status: 'aborted', reason: 'superseded' } }), context);
        return;
      }
      const abort = new AbortController();
      const stop = () => abort.abort();
      runtime.signal.addEventListener('abort', stop, { once: true });
      const timer = setTimeout(stop, 25000);
      try {
        const data = await readContext({ limit: task.input.limit, fixtureRoot: options.fixtureRoot }, abort.signal);
        // Explicit test hook, never enabled by a request. Kills here prove fresh reread on restart.
        if (options.afterRead) await options.afterRead(data, runtime.signal);
        const action = validateAction(task.input.reasoningMode === 'model' ? await modelAction(models, task.input.modelId, data, abort.signal) : groundedAction(data), data);
        const response = { ok: true, requestId: task.input.requestId, engine: 'pi-durable', reasoningMode: task.input.reasoningMode,
          action, sources: [{ path: action.sourcePath, line: action.sourceLine }], observedAt: data.observedAt };
        await runtime.commit(async tx => {
          const state = await tx.doc(Requests, runtime.conversationId);
          state.items[task.input.requestId].response = response;
          await tx.appendEntry(runtime.conversationId, { kind: 'momentum.decision', data: response });
          return { status: 'terminal', outcome: { status: 'completed', result: response } };
        }, context);
      } catch (error) {
        const message = task.input.reasoningMode === 'model' ? 'OpenAI model check-in failed; separate login, entitlement and valid grounded output are required. No fallback used.' : 'Career/schedule context unavailable or interrupted; no action inferred.';
        await runtime.commit(() => ({ status: 'terminal', outcome: { status: 'failed', error: { message } } }), context);
      } finally { clearTimeout(timer); runtime.signal.removeEventListener('abort', stop); }
    } },
    abort: async (_task, runtime, context) => runtime.commit(() => ({ status: 'terminal', outcome: { status: 'aborted', reason: 'cancelled' } }), context),
  });
  const registry = createRegistry();
  registry.install(defineExtension({ name: 'momentum', tasks: [task] }));
  const dbPath = join(options.stateDir, 'session.sqlite');
  const storage = await openNodeSqliteStorage(dbPath);
  await chmod(dbPath, 0o600);
  const harness = await Harness.open(storage, { models, registry, onReport: () => console.error('Momentum durable runtime report (details redacted)') }, ctx);
  try {
    const root = await harness.root(ctx);
    const previous = await harness.snapshot(Requests, root.id, ctx);
    if (previous?.items[request.requestId]?.response) return previous.items[request.requestId].response;
    // Pi's native requestId admission dedup persists the request transcript; our atomic document/task links the decision.
    const admission = await root.submit({ type: 'write', requestId: request.requestId, entry: { kind: 'momentum.checkin-request', data: request } }, ctx);
    await admission.wait(ctx);
    const id = await root.commit(async tx => {
      const state = await tx.doc(Requests, root.id);
      if (state.items[request.requestId]) return state.items[request.requestId].taskId;
      const taskId = await tx.createTask(task, { ...request, reasoningMode: options.reasoningMode ?? 'source-based', modelId: options.modelId ?? 'gpt-6-sol' }, { ownership: { kind: 'conversation' } });
      state.items[request.requestId] = { taskId };
      return taskId;
    }, ctx);
    harness.resume();
    const result = await harness.waitForTask(id, ctx);
    if (result.state.outcome.status !== 'completed') throw new Error(result.state.outcome.error?.message ?? 'Check-in cancelled');
    return result.state.outcome.result;
  } finally { await harness.close(ctx); }
}
