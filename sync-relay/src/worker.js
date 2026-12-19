import { createRelayHandler } from './handler.mjs';
import { createD1Store } from './d1-store.mjs';
import { createUpdateHint } from './update-hint.mjs';

const updateHint = createUpdateHint();

export default {
  async fetch(request, env) {
    return createRelayHandler({ store: createD1Store(env.DB), adminSecret: env.ADMIN_SECRET, updateHint })(request);
  },
};
