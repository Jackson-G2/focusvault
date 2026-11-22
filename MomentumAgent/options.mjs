import { homedir } from 'node:os';
import { join, resolve } from 'node:path';
import { DEFAULT_MODEL } from './model-selection.mjs';
export const DEFAULT_STATE = join(homedir(), 'Library/Application Support/Vaulty/Momentum');
export function argumentsFor(argv) {
  const options = { stateDir: DEFAULT_STATE, reasoningMode: 'source-based', modelId: DEFAULT_MODEL };
  for (let i = 0; i < argv.length; i++) {
    const flag = argv[i], value = argv[++i];
    if (!value || value.startsWith('--')) throw new Error('Invalid CLI arguments');
    if (flag === '--state-dir') options.stateDir = resolve(value);
    else if (flag === '--fixture-root') options.fixtureRoot = resolve(value);
    else if (flag === '--reasoning' && ['model', 'source-based'].includes(value)) options.reasoningMode = value;
    else if (flag === '--model' && /^[a-zA-Z0-9._-]{1,80}$/.test(value)) options.modelId = value;
    else throw new Error('Unknown CLI argument');
  }
  return options;
}
