import { readFile, access } from 'node:fs/promises';
import { spawn } from 'node:child_process';
import { PYTHON, resource, readContext } from './platform.mjs';

const ACTIVITY = new Set(['activity_now', 'browser_active_tab', 'activity_window', 'vaulty_productivity', 'interruption_context']);
const object = x => x !== null && typeof x === 'object' && !Array.isArray(x);
const empty = { type: 'object', properties: {}, additionalProperties: false };

// Validate independently of the model/provider; never accept executable commands or paths.
export function validateToolCall(call, definitions) {
  if (!object(call) || call.type !== 'toolCall' || typeof call.id !== 'string' || !/^[\x21-\x7e]{1,1024}$/.test(call.id)) throw new Error('Invalid tool call');
  const tool = definitions.find(x => x.name === call.name);
  if (!tool || !object(call.arguments) || Buffer.byteLength(JSON.stringify(call.arguments)) > 1024) throw new Error('Tool not allowed');
  const schema = tool.parameters;
  for (const key of Object.keys(call.arguments)) {
    if (!Object.hasOwn(schema.properties, key)) throw new Error('Unsupported tool argument');
    const rule = schema.properties[key], value = call.arguments[key];
    if (rule.type === 'integer' && (!Number.isInteger(value) || value < rule.minimum || value > rule.maximum)) throw new Error('Tool argument out of bounds');
    if (rule.type === 'string' && (typeof value !== 'string' || !rule.enum?.includes(value))) throw new Error('Unsupported tool argument');
  }
  for (const key of schema.required ?? []) if (!Object.hasOwn(call.arguments, key)) throw new Error('Missing tool argument');
  return tool;
}

export function pythonJSON(script, input, signal, fixtureRoot) {
  return new Promise((resolve, reject) => {
    const args = [resource(script)];
    if (script === 'calendar_probe.py' && fixtureRoot) args.push('--fixture-root', fixtureRoot);
    const child = spawn(PYTHON, args, { stdio: ['pipe', 'pipe', 'ignore'], signal });
    let output = '', overflow = false;
    const timer = setTimeout(() => child.kill(), script === 'tool_service.py' ? 25000 : 15000);
    child.stdout.on('data', data => {
      if (overflow) return;
      output += data.toString();
      if (Buffer.byteLength(output) > 32000) { overflow = true; output = ''; child.kill(); }
    });
    child.stdin.on('error', () => {});
    child.once('error', () => { clearTimeout(timer); reject(new Error('Read tool unavailable')); });
    child.once('close', code => {
      clearTimeout(timer);
      if (code !== 0 || overflow) return reject(new Error('Read tool unavailable'));
      try { resolve(JSON.parse(output)); } catch { reject(new Error('Invalid read tool output')); }
    });
    child.stdin.end(JSON.stringify(input));
  });
}

export async function createChatTools(options = {}, hooks = {}) {
  const catalog = JSON.parse(await readFile(resource('activity_tool_catalog.json'), 'utf8'));
  // Pin both names AND bounded schemas. A changed catalog cannot widen the executable surface.
  const expected = {
    activity_now: empty,
    browser_active_tab: { ...empty, properties: { browser: { type: 'string', enum: ['com.google.Chrome','com.apple.Safari','com.brave.Browser','com.microsoft.edgemac'], default: 'com.google.Chrome' } } },
    activity_window: { ...empty, properties: { minutes: { type: 'integer', minimum: 1, maximum: 1440, default: 30 } } },
    vaulty_productivity: { ...empty, properties: { days: { type: 'integer', minimum: 1, maximum: 30, default: 7 } } },
    interruption_context: empty,
  };
  const definitions = catalog.tools.filter(t => ACTIVITY.has(t.name)).map(t => ({ name: t.name, description: String(t.description).slice(0, 800), parameters: expected[t.name] }));
  definitions.push({ name: 'read_context', description: 'Read scoped career, adviser, schedule and recent Hermes references. Task status unverified; no arbitrary paths.', parameters: { ...empty, properties: { limit: { type: 'integer', minimum: 1, maximum: 8, default: 6 } } } });
  // Optional fixed read-only calendar protocol. Only added when the worker's script exists.
  let calendar = false;
  try { await access(resource('calendar_probe.py')); calendar = true; } catch {}
  if (calendar) definitions.push({ name: 'calendar_context', description: 'Read upcoming calendar availability. Incomplete coverage means unknown, not free.', parameters: empty });
  const invoke = hooks.pythonJSON ?? pythonJSON;
  return {
    definitions,
    async execute(call, signal) {
      validateToolCall(call, definitions);
      let value;
      if (hooks.pythonJSON || hooks.readContext || options.fixtureRoot) {
        // Explicit offline fixtures preserve legacy tests; never enabled by model input.
        if (call.name === 'read_context') value = await (hooks.readContext ?? readContext)({ limit: call.arguments.limit ?? 6, ...(options.fixtureRoot ? { fixtureRoot: options.fixtureRoot } : {}) }, signal);
        else if (call.name === 'calendar_context') value = await invoke('calendar_probe.py', {}, signal, options.fixtureRoot);
        else value = await invoke('activity_tools.py', { tool: call.name, input: call.arguments }, signal);
      } else {
        const input = { mode: 'tool', tool: call.name, input: call.arguments };
        if (call.name === 'interruption_context' && options.proactiveEventId) input.eventId = options.proactiveEventId;
        value = await invoke('tool_service.py', input, signal);
      }
      const text = JSON.stringify(value);
      if (typeof text !== 'string' || Buffer.byteLength(text) > 32000) throw new Error('Read tool output exceeds bound');
      return value;
    },
  };
}
