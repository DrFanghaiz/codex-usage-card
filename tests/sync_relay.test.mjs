import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createRelayHandler } from '../sync-relay/src/handler.mjs';
import { createMemoryStore } from '../sync-relay/src/memory-store.mjs';
import { createD1Store } from '../sync-relay/src/d1-store.mjs';
import { startRelayServer } from '../sync-relay/src/node-server.mjs';
import worker from '../sync-relay/src/worker.js';

const admin = 'test-admin';
const accountHash = 'account_hash_for_tests';
const sha256 = value => createHash('sha256').update(value).digest('hex');
const envelope = seed => ['e1', ...[16, 32, 32].map(n => Buffer.alloc(n, seed).toString('base64url'))].join('.');

function tempDir(t) {
  const dir = mkdtempSync(join(tmpdir(), 'codex-relay-'));
  t.after(() => rmSync(dir, { force: true, recursive: true }));
  return dir;
}

// The mock translates the D1 API only. SQLite evaluates the production SQL, including transactions.
function mockD1(dir, schemaSql = readFileSync(new URL('../sync-relay/schema.sql', import.meta.url), 'utf8')) {
  const program = `
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.row_factory = sqlite3.Row
job = json.load(sys.stdin)
results = []
with db:
    if "schema" in job:
        db.executescript(job["schema"])
    else:
        db.execute("BEGIN")
        for sql, args in job["queries"]:
            before = db.total_changes
            rows = [dict(row) for row in db.execute(sql, args)]
            results.append({"results": rows, "meta": {"changes": db.total_changes - before}})
print(json.dumps(results))
`;
  function execute(job) {
    const result = spawnSync(process.platform === 'win32' ? 'python' : 'python3',
      ['-c', program, join(dir, 'd1.sqlite')], { input: JSON.stringify(job), encoding: 'utf8' });
    if (result.error) throw result.error;
    if (result.status !== 0) throw new Error(result.stderr || 'sqlite error');
    return JSON.parse(result.stdout);
  }
  execute({ schema: schemaSql });
  return {
    prepare(sql) {
      return {
        bind(...args) {
          const query = [sql, args];
          const run = () => execute({ queries: [query] })[0];
          return { query, run, all: run, first: () => run().results[0] ?? null };
        },
      };
    },
    batch: statements => execute({ queries: statements.map(s => s.query) }),
  };
}

function client(fetcher, origin = 'https://relay.test') {
  return async (method, path, token, body, headers = {}) => {
    if (token) headers = { ...headers, Authorization: 'Bearer ' + token };
    const request = new Request(origin + path, {
      method, headers, body: body === undefined ? undefined : JSON.stringify(body),
    });
    const response = await fetcher(request);
    assert.equal(response.headers.get('cache-control'), 'no-store');
    if (response.status === 304) {
      assert.equal(await response.text(), '');
      return { status: 304, headers: response.headers };
    }
    assert.equal(response.headers.get('content-type'), 'application/json; charset=utf-8');
    return { status: response.status, headers: response.headers, data: await response.json() };
  };
}

function status(result, expected) {
  assert.equal(result.status, expected, 'expected HTTP ' + expected + ', got ' + result.status);
  if (expected >= 400) {
    assert.deepEqual(Object.keys(result.data).sort(), ['errorCode', 'ok']);
    assert.equal(result.data.ok, false);
    assert.equal(typeof result.data.errorCode, 'string');
  }
  return result.data;
}

async function newGroup(call, options = {}) {
  return status(await call('POST', '/v1/groups', admin, { accountHash, ...options }), 201);
}

test('health, missing admin config, and invalid or missing administrator credentials', async () => {
  for (const adminSecret of [undefined, ' \t ']) {
    const call = client(createRelayHandler({ store: createMemoryStore(), adminSecret }));
    assert.deepEqual(status(await call('GET', '/v1/health'), 200), { ok: true, version: 1 });
    assert.deepEqual(status(await call('POST', '/v1/groups', admin, { accountHash }), 503),
      { ok: false, errorCode: 'RELAY_NOT_CONFIGURED' });
  }
  const call = client(createRelayHandler({ store: createMemoryStore(), adminSecret: admin }));
  for (const token of [undefined, 'wrong', admin + 'x']) {
    status(await call('POST', '/v1/groups', token, { accountHash }), 401);
  }
  for (const bad of [null, [], 'short', 'a'.repeat(81), 'x/'.repeat(10)]) {
    status(await call('POST', '/v1/groups', admin, { accountHash: bad }), 400);
  }
  status(await call('GET', '/v1/groups/unknown/members', admin), 404);
  status(await call('POST', '/v1/groups/unknown/members', admin, {}), 404);
  status(await call('DELETE', '/v1/groups/unknown/members/unknown', admin), 404);
});

for (const backend of ['memory', 'D1']) {
  function setup(t, overrides = {}) {
    const dir = tempDir(t);
    const dataFile = join(dir, 'relay.json');
    const db = backend === 'D1' && mockD1(dir);
    const store = db ? createD1Store(db) : createMemoryStore({ dataFile });
    let time = 1700000000000;
    const call = client(createRelayHandler({ store, adminSecret: admin, now: () => ++time, ...overrides }));
    const savedMembers = () => db
      ? db.prepare('SELECT * FROM members').bind().all().results
      : JSON.parse(readFileSync(dataFile, 'utf8')).members;
    return { call, savedMembers, store };
  }

  test(backend + ' stores only token hashes and applies label and credential formats', async t => {
    const { call, savedMembers } = setup(t);
    const owner = await newGroup(call);
    const base = '/v1/groups/' + owner.groupId;
    assert.equal(owner.label, 'Owner');
    assert.equal(owner.accountHash, accountHash);
    assert.match(owner.groupId, /^[\w-]{24}$/);
    const user = status(await call('POST', base + '/members', admin, { label: '\u0001' + '🚉'.repeat(33) }), 201);
    assert.equal(user.label, '🚉'.repeat(32));
    const saved = savedMembers();
    for (const receipt of [owner, user]) {
      assert.match(receipt.memberId, /^[\w-]{16}$/);
      assert.match(receipt.memberToken, /^[\w-]{43}$/);
      assert.equal(Buffer.from(receipt.memberToken, 'base64url').length, 32);
      assert.ok(saved.some(m => m.token_hash === sha256(receipt.memberToken)));
      assert.ok(!JSON.stringify(saved).includes(receipt.memberToken));
    }
    status(await call('GET', base + '/members', owner.memberToken), 401);
    const { members } = status(await call('GET', base + '/members', admin), 200);
    assert.equal(members.length, 2);
    for (const { memberId, label, createdAt } of [owner, user]) {
      assert.deepEqual(members.find(m => m.memberId === memberId), {
        memberId, label, createdAt, revokedAt: null, lastSyncedAt: null, lastSeenAt: null, activity: null,
      });
    }
  });

  test(backend + ' enforces 32 active members, including concurrent invites, and reuses a revoked slot', async t => {
    const { call } = setup(t);
    const owner = await newGroup(call);
    const members = '/v1/groups/' + owner.groupId + '/members';
    const invites = await Promise.all(Array.from({ length: 32 }, () => call('POST', members, admin, {})));
    assert.equal(invites.filter(r => r.status === 201).length, 31);
    assert.equal(invites.filter(r => r.status === 409).length, 1);
    status(await call('DELETE', members + '/' + invites.find(r => r.status === 201).data.memberId, admin), 200);
    status(await call('POST', members, admin, {}), 201);
  });

  test(backend + ' returns encrypted paid ranges alongside the unchanged legacy snapshot and clears them on replacement', async t => {
    const { call } = setup(t);
    const owner = await newGroup(call);
    const base = '/v1/groups/' + owner.groupId;
    const peer = status(await call('POST', base + '/members', admin, {}), 201);
    const put = data => call('PUT', base + '/snapshot', owner.memberToken, data);
    const get = etag => call('GET', base + '/snapshots', peer.memberToken, undefined, etag ? { 'If-None-Match': etag } : {});
    const payload = { contentHash: 'paired_hash', blob: envelope(1), paidBlob: envelope(2) };
    const receipt = status(await put(payload), 200);
    assert.equal(receipt.contentHash, payload.contentHash);
    const first = status(await get(), 200);
    assert.deepEqual(first.snapshots, [{ ...payload, memberId: owner.memberId, updatedAt: receipt.updatedAt }]);
    assert.equal(first.etag, '"' + sha256([owner.memberId, receipt.updatedAt, payload.contentHash].join(':')).slice(0, 32) + '"');
    status(await get(first.etag), 304);
    status(await put({ ...payload, paidBlob: 'plaintext' }), 400);
    status(await get(first.etag), 304);
    const legacy = { contentHash: 'legacy_hash', blob: payload.paidBlob + ':' + payload.blob };
    const replacement = status(await put(legacy), 200);
    const updated = status(await get(first.etag), 200);
    assert.deepEqual(updated.snapshots, [{ ...legacy, memberId: owner.memberId, updatedAt: replacement.updatedAt }]);
  });

  test(backend + ' isolates member writes, validates ETags, and removes revoked snapshots', async t => {
    const { call, store } = setup(t);
    const a = await newGroup(call);
    const base = '/v1/groups/' + a.groupId;
    const b = status(await call('POST', base + '/members', admin, { label: 'B' }), 201);
    const c = await newGroup(call);
    const content = { blob: 'opaque-A', contentHash: 'a'.repeat(16) };

    for (const [method, path, data] of [['GET', '/snapshots'], ['PUT', '/snapshot', content]]) {
      for (const token of [undefined, 'unknown', admin]) status(await call(method, base + path, token, data), 401);
      status(await call(method, base + path, c.memberToken, data), 403);
    }
    const empty = status(await call('GET', base + '/snapshots', a.memberToken), 200);
    assert.deepEqual(empty.snapshots, []);
    assert.equal(empty.etag, '"' + sha256('').slice(0, 32) + '"');

    const uploadA = status(await call('PUT', base + '/snapshot', a.memberToken, content), 200);
    status(await call('PUT', base + '/snapshot', b.memberToken, content), 200);
    const updateB = { blob: 'opaque-B', contentHash: 'content_B' };
    const uploadB = status(await call('PUT', base + '/snapshot', b.memberToken,
      { ...updateB, memberId: a.memberId, groupId: c.groupId }), 200);
    assert.equal(uploadB.memberId, b.memberId);
    const response = await call('GET', base + '/snapshots', b.memberToken);
    const { snapshots, etag, serverTime, groupId } = status(response, 200);
    assert.equal(groupId, a.groupId);
    assert.ok(serverTime >= uploadB.updatedAt);
    const ids = [a.memberId, b.memberId].sort();
    assert.deepEqual(snapshots.map(s => s.memberId), ids);
    assert.deepEqual(snapshots.find(s => s.memberId === a.memberId), { memberId: a.memberId, updatedAt: uploadA.updatedAt, ...content });
    assert.deepEqual(snapshots.find(s => s.memberId === b.memberId), { memberId: b.memberId, updatedAt: uploadB.updatedAt, ...updateB });
    assert.deepEqual(status(await call('GET', '/v1/groups/' + c.groupId + '/snapshots', c.memberToken), 200).snapshots, []);
    const lines = snapshots.map(s => [s.memberId, s.updatedAt, s.contentHash].join(':')).join('\n');
    assert.equal(etag, '"' + sha256(lines).slice(0, 32) + '"');
    assert.equal(response.headers.get('etag'), etag);
    const conditional = await call('GET', base + '/snapshots', a.memberToken, undefined, { 'If-None-Match': etag, 'X-Codex-Activity': 'active' });
    status(conditional, 304);
    assert.equal(conditional.headers.get('etag'), etag);
    const presencePayload = JSON.parse(Buffer.from(conditional.headers.get('x-codex-presence'), 'base64url').toString('utf8'));
    assert.ok(Array.isArray(presencePayload.presence));
    const presenceA = presencePayload.presence.find(row => row[0] === a.memberId);
    const presenceB = presencePayload.presence.find(row => row[0] === b.memberId);
    assert.equal(presenceA[2], 'a');
    assert.equal(presenceA[1], uploadA.updatedAt);
    assert.equal(presenceB[1], uploadB.updatedAt);
    const list = () => call('GET', base + '/members', admin);
    assert.equal(status(await list(), 200).members.find(m => m.memberId === b.memberId).lastSyncedAt, uploadB.updatedAt);

    const target = base + '/members/' + b.memberId;
    const revoked = status(await call('DELETE', target, admin), 200);
    assert.deepEqual(status(await call('DELETE', target, admin), 200), revoked);
    status(await call('DELETE', base + '/members/unknown', admin), 404);
    for (const [method, path, data] of [['GET', '/snapshots'], ['PUT', '/snapshot', content]]) {
      status(await call(method, base + path, b.memberToken, data), 403);
    }
    assert.equal(await store.putSnapshot(a.groupId, b.memberId, { ...content, updatedAt: 42 }), false);
    assert.equal(await store.listSnapshots(a.groupId, b.memberId), null);
    const remaining = status(await call('GET', base + '/snapshots', a.memberToken, undefined, { 'If-None-Match': etag }), 200);
    assert.deepEqual(remaining.snapshots, snapshots.filter(s => s.memberId === a.memberId));
    assert.notEqual(remaining.etag, etag);
    const member = status(await list(), 200).members.find(m => m.memberId === b.memberId);
    assert.equal(member.revokedAt, revoked.revokedAt);
    assert.equal(member.lastSyncedAt, null);
  });

  test(backend + ' throttles unchanged presence writes to 2 minutes while writing activity changes immediately', async t => {
    let clock = 1700000000000;
    const { call, savedMembers } = setup(t, { now: () => clock });
    const a = await newGroup(call);
    const base = '/v1/groups/' + a.groupId;
    const first = status(await call('GET', base + '/snapshots', a.memberToken, undefined, { 'X-Codex-Activity': 'idle' }), 200);
    const etag = first.etag;
    assert.equal(first.presence.find(p => p.memberId === a.memberId).lastSeenAt, clock);
    assert.equal(first.presence.find(p => p.memberId === a.memberId).activity, 'idle');
    const seen1 = clock;
    clock += 60000;
    const second = await call('GET', base + '/snapshots', a.memberToken, undefined, { 'If-None-Match': etag, 'X-Codex-Activity': 'idle' });
    status(second, 304);
    const rowAfterThrottle = savedMembers().find(m => (m.memberId ?? m.member_id) === a.memberId);
    assert.equal(rowAfterThrottle.lastSeenAt ?? rowAfterThrottle.last_seen_at, seen1,
      'Unchanged idle heartbeat within 2 minutes does not rewrite D1/store');
    clock += 1000;
    const activeResp = await call('GET', base + '/snapshots', a.memberToken, undefined, { 'If-None-Match': etag, 'X-Codex-Activity': 'active' });
    status(activeResp, 304);
    const activeHeader = JSON.parse(Buffer.from(activeResp.headers.get('x-codex-presence'), 'base64url').toString('utf8'));
    assert.deepEqual(activeHeader.presence.find(row => row[0] === a.memberId), [a.memberId, clock, 'a']);
    clock += 120000;
    const refreshed = await call('GET', base + '/snapshots', a.memberToken, undefined, { 'If-None-Match': etag, 'X-Codex-Activity': 'active' });
    status(refreshed, 304);
    const refreshedHeader = JSON.parse(Buffer.from(refreshed.headers.get('x-codex-presence'), 'base64url').toString('utf8'));
    assert.deepEqual(refreshedHeader.presence.find(row => row[0] === a.memberId), [a.memberId, clock, 'a']);
    clock += 300000;
    const idle = await call('GET', base + '/snapshots', a.memberToken, undefined, { 'If-None-Match': '*', 'X-Codex-Activity': 'idle' });
    status(idle, 304);
    const idleHeader = JSON.parse(Buffer.from(idle.headers.get('x-codex-presence'), 'base64url').toString('utf8'));
    assert.deepEqual(idleHeader.presence.find(row => row[0] === a.memberId), [a.memberId, clock, 'i']);
  });
}

test('D1 store auto-migrates legacy v1 members table missing presence columns without 500s', async t => {
  const legacySchema = `
    CREATE TABLE IF NOT EXISTS groups (
      group_id TEXT PRIMARY KEY,
      account_hash TEXT NOT NULL,
      created_at INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS members (
      group_id TEXT NOT NULL,
      member_id TEXT NOT NULL,
      label TEXT NOT NULL,
      token_hash TEXT NOT NULL UNIQUE,
      created_at INTEGER NOT NULL,
      revoked_at INTEGER,
      PRIMARY KEY (group_id, member_id)
    );
    CREATE TABLE IF NOT EXISTS snapshots (
      group_id TEXT NOT NULL,
      member_id TEXT NOT NULL,
      updated_at INTEGER NOT NULL,
      content_hash TEXT NOT NULL,
      blob TEXT NOT NULL,
      PRIMARY KEY (group_id, member_id)
    );
  `;
  let clock = 1700000000000;
  const db = mockD1(tempDir(t), legacySchema);
  const call = client(createRelayHandler({ store: createD1Store(db), adminSecret: admin, now: () => ++clock }));
  const owner = await newGroup(call);
  const base = '/v1/groups/' + owner.groupId;
  const uploaded = status(await call('PUT', base + '/snapshot', owner.memberToken,
    { contentHash: 'legacy_hash_1234', blob: 'opaque-legacy' }, { 'X-Codex-Activity': 'active' }), 200);
  const fetched = status(await call('GET', base + '/snapshots', owner.memberToken, undefined, { 'X-Codex-Activity': 'active' }), 200);
  assert.equal(fetched.presence.find(p => p.memberId === owner.memberId).activity, 'active');
  assert.equal(fetched.presence.find(p => p.memberId === owner.memberId).lastSeenAt, uploaded.updatedAt);
  const members = status(await call('GET', base + '/members', admin), 200).members;
  assert.equal(members[0].activity, 'active');
  assert.equal(members[0].lastSeenAt, uploaded.updatedAt);
});

test('snapshot validation counts UTF-8 bytes and caps the entire request including extra fields', async () => {
  const handle = createRelayHandler({ store: createMemoryStore(), adminSecret: admin, maxBlobBytes: 8 });
  const call = client(handle);
  const a = await newGroup(call);
  const path = '/v1/groups/' + a.groupId + '/snapshot';
  const put = body => call('PUT', path, a.memberToken, body);
  const content = { contentHash: '12345678', blob: '🚉🚉' };
  status(await put(content), 200);
  status(await put({ ...content, blob: content.blob + 'a' }), 413);
  status(await put({ ...content, extra: 'x'.repeat(4096) }), 413);
  for (const bad of [null, [], { ...content, blob: '' }, { ...content, blob: 1 },
    { ...content, contentHash: 'short' }, { ...content, contentHash: 'x'.repeat(129) }]) {
    status(await put(bad), 400);
  }
  const request = new Request('https://relay.test' + path,
    { method: 'PUT', headers: { Authorization: 'Bearer ' + a.memberToken }, body: '{broken' });
  assert.equal((await handle(request)).status, 400);
});

test('paid range envelope has an independent size limit and shares the existing snapshot byte budget', async () => {
  const store = createMemoryStore();
  const paidBlob = envelope(3);
  const options = { store, adminSecret: admin };
  const call = client(createRelayHandler({ ...options, maxBlobBytes: paidBlob.length + 4 }));
  const owner = await newGroup(call);
  const path = '/v1/groups/' + owner.groupId + '/snapshot';
  const content = { contentHash: 'test_hash', blob: '🚉', paidBlob };
  status(await call('PUT', path, owner.memberToken, content), 200);
  status(await call('PUT', path, owner.memberToken, { ...content, blob: '🚉x' }), 413);
  for (const bad of [null, [], 123, '', 'e1.a.b.c', paidBlob + ':suffix', paidBlob.replace('e1.', 'e2.')]) {
    status(await call('PUT', path, owner.memberToken, { ...content, paidBlob: bad }), 400);
  }
  const standard = client(createRelayHandler(options));
  status(await standard('PUT', path, owner.memberToken, { ...content, paidBlob: 'e1.' + 'a'.repeat(128 * 1024) }), 413);
});

test('JSON persistence restores tokens, revocation, and the latest opaque snapshot', async t => {
  const dataFile = join(tempDir(t), 'state.json');
  const load = () => client(createRelayHandler({ store: createMemoryStore({ dataFile }), adminSecret: admin }));
  const call = load();
  const owner = await newGroup(call);
  const base = '/v1/groups/' + owner.groupId;
  const member = status(await call('POST', base + '/members', admin, {}), 201);
  const payload = { contentHash: 'snapshot1', blob: 'ciphertext' };
  status(await call('PUT', base + '/snapshot', owner.memberToken, payload), 200);
  status(await call('DELETE', base + '/members/' + member.memberId, admin), 200);
  const restored = load();
  const entries = status(await restored('GET', base + '/snapshots', owner.memberToken), 200).snapshots;
  assert.equal(entries.length, 1);
  assert.equal(entries[0].blob, payload.blob);
  status(await restored('GET', base + '/snapshots', member.memberToken), 403);
  for (const { memberToken } of [owner, member]) assert.ok(!readFileSync(dataFile, 'utf8').includes(memberToken));
});

test('Worker entrypoint uses DB and ADMIN_SECRET bindings', async t => {
  const env = { DB: mockD1(tempDir(t)), ADMIN_SECRET: admin };
  const owner = await newGroup(client(request => worker.fetch(request, env)));
  assert.equal(owner.accountHash, accountHash);
});

test('Node server serves actual HTTP, including chunked upload limits and conditional GET', async t => {
  const server = await startRelayServer({ host: '127.0.0.1', port: 0, dataFile: '', adminSecret: admin, maxBlobBytes: 32 });
  t.after(() => new Promise(resolve => {
    server.close(resolve);
    server.closeAllConnections?.();
  }));
  const origin = 'http://127.0.0.1:' + server.address().port;
  const call = client(fetch, origin);
  assert.deepEqual(status(await call('GET', '/v1/health'), 200), { ok: true, version: 1 });
  const owner = await newGroup(call);
  const base = '/v1/groups/' + owner.groupId;
  const path = base + '/snapshot';
  const payload = { contentHash: 'snapshot1', blob: 'encrypted' };
  status(await call('PUT', path, owner.memberToken, payload), 200);
  const chunks = async function* () { yield '{"padding":"'; yield 'x'.repeat(8192); yield '"}'; };
  const oversized = await fetch(origin + path, {
    method: 'PUT', headers: { Authorization: 'Bearer ' + owner.memberToken }, body: chunks(), duplex: 'half',
  });
  assert.equal(oversized.status, 413);
  const { etag, snapshots } = status(await call('GET', base + '/snapshots', owner.memberToken), 200);
  assert.equal(snapshots[0].blob, payload.blob);
  status(await call('GET', base + '/snapshots', owner.memberToken, undefined, { 'If-None-Match': etag }), 304);
});
