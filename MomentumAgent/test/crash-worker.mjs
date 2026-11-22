import { checkin, validateRequest } from '../backend.mjs';
import { ownerLock } from '../platform.mjs';
const [stateDir, fixtureRoot, requestId] = process.argv.slice(2);
const release = await ownerLock(stateDir);
try {
  await checkin(validateRequest({ requestId, mode: 'checkin', limit: 8 }), { stateDir, fixtureRoot,
    afterRead: async (_context, signal) => {
      console.error('CONTEXT_READ');
      await new Promise(resolve => signal.addEventListener('abort', resolve, { once: true }));
    },
  });
} finally { await release(); }
