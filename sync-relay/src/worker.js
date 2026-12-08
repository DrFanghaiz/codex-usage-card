import { createRelayHandler } from './handler.mjs';
import { createD1Store } from './d1-store.mjs';

export default {
  async fetch(request, env) {
    return createRelayHandler({ store: createD1Store(env.DB), adminSecret: env.ADMIN_SECRET })(request);
  },
};
