import { webcrypto } from 'node:crypto';
import { createServer } from 'node:http';
import { pathToFileURL } from 'node:url';
import { createRelayHandler } from './handler.mjs';
import { createMemoryStore } from './memory-store.mjs';
import { createUpdateHint } from './update-hint.mjs';

// Node 18 exposes Web Crypto through node:crypto even without its experimental global flag.
globalThis.crypto ??= webcrypto;

export async function startRelayServer({
  port = process.env.PORT ?? 8787,
  host = process.env.HOST ?? '127.0.0.1',
  adminSecret = process.env.ADMIN_SECRET,
  dataFile = process.env.DATA_FILE,
  now,
  maxBlobBytes,
  updateHint = createUpdateHint(),
} = {}) {
  const handle = createRelayHandler({ store: createMemoryStore({ dataFile }), adminSecret, now, maxBlobBytes, updateHint });
  const server = createServer(async (incoming, outgoing) => {
    try {
      const options = { method: incoming.method, headers: incoming.headers };
      if (incoming.method !== 'GET' && incoming.method !== 'HEAD') {
        options.body = incoming;
        options.duplex = 'half';
      }
      const result = await handle(new Request('http://localhost' + incoming.url, options));
      const body = Buffer.from(await result.arrayBuffer());
      outgoing.writeHead(result.status, Object.fromEntries(result.headers));
      outgoing.end(body);
    } catch {
      outgoing.writeHead(500, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' });
      outgoing.end('{"ok":false,"errorCode":"INTERNAL_ERROR"}');
    }
  });
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(Number(port), host, () => {
      server.off('error', reject);
      resolve();
    });
  });
  return server;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const flags = new Map([
    ['--host', 'host'], ['--port', 'port'], ['--admin-secret', 'adminSecret'], ['--data-file', 'dataFile'],
  ]);
  const options = {};
  for (let i = 2; i < process.argv.length; i += 2) {
    const key = flags.get(process.argv[i]);
    if (!key || process.argv[i + 1] === undefined) {
      throw new Error('Expected --host, --port, --data-file or --admin-secret followed by a value');
    }
    options[key] = process.argv[i + 1];
  }
  const server = await startRelayServer(options);
  const { address, port } = server.address();
  console.log(`Relay listening on ${address} port ${port}`);
}
