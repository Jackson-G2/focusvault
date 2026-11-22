// Desktop can choose a subscription/model. The phone and legacy action default to Codex.
export const DEFAULT_MODEL = 'gpt-6.2-sol';
export const DEFAULT_EFFORT = 'xhigh';
const openAI = new Map([[DEFAULT_MODEL, DEFAULT_EFFORT], ['gpt-6.2-astra', 'xhigh'], ['gpt-6.1-sol', 'max']]);
const claude = new Map([['sonnet', 'high'], ['opus', 'high']]);

export function modelSelection(subscription = 'codex', modelId) {
  const catalog = subscription === 'codex' ? openAI : subscription === 'claude' ? claude : undefined;
  const id = modelId ?? (subscription === 'claude' ? 'sonnet' : DEFAULT_MODEL);
  const effort = catalog?.get(id);
  if (!effort) throw new Error('Invalid request: unsupported subscription or model');
  return { subscription, modelId: id, effort };
}
