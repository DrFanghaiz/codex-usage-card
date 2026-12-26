import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createRelayHandler } from '../sync-relay/src/handler.mjs';
import { createUpdateHint } from '../sync-relay/src/update-hint.mjs';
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
    const reopen = () => client(createRelayHandler({
      store: db ? createD1Store(db) : createMemoryStore({ dataFile }), adminSecret: admin, ...overrides,
    }));
    return { call, savedMembers, store, reopen };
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
    const binding = sha256(payload.paidBlob + ':' + payload.blob);
    assert.equal(first.etag, '"' + sha256("owner:" + owner.memberId + "\n" + [owner.memberId, receipt.updatedAt, payload.contentHash, binding].join(':')).slice(0, 32) + '"');
    status(await get(first.etag), 304);
    status(await put({ ...payload, paidBlob: 'plaintext' }), 400);
    status(await get(first.etag), 304);
    const legacy = { contentHash: 'legacy_hash', blob: payload.paidBlob + ':' + payload.blob };
    const replacement = status(await put(legacy), 200);
    const updated = status(await get(first.etag), 200);
    assert.deepEqual(updated.snapshots, [{ ...legacy, memberId: owner.memberId, updatedAt: replacement.updatedAt }]);
  });

  test(backend + ' same-millisecond retransmission changes the validator for each new encrypted payload', async t => {
    const now = 1700000000000;
    const { call } = setup(t, { now: () => now });
    const owner = await newGroup(call);
    const base = '/v1/groups/' + owner.groupId;
    const peer = status(await call('POST', base + '/members', admin, {}), 201);
    let prior;
    for (const [blob, paidBlob] of [[envelope(1), envelope(2)], [envelope(3), envelope(2)], [envelope(3), envelope(4)]]) {
      const contentHash = 'same_content';
      const saved = status(await call('PUT', base + '/snapshot', owner.memberToken,
        { blob, paidBlob, contentHash, expectedHash: prior ? contentHash : null }), 200);
      assert.equal(saved.updatedAt, now);
      const current = status(await call('GET', base + '/snapshots', peer.memberToken,
        undefined, prior ? { 'If-None-Match': prior } : {}), 200);
      assert.notEqual(current.etag, prior);
      assert.deepEqual(current.snapshots, [{ memberId: owner.memberId, updatedAt: now, blob, paidBlob, contentHash }]);
      prior = current.etag;
      status(await call('GET', base + '/snapshots', peer.memberToken, undefined, { 'If-None-Match': prior }), 304);
    }
  });

  test(backend + ' conditional uploads reject stale writers without touching presence or receipts', async t => {
    const { call, savedMembers } = setup(t);
    const owner = await newGroup(call);
    const base = '/v1/groups/' + owner.groupId;
    const put = data => call('PUT', base + '/snapshot', owner.memberToken, data, { 'X-Codex-Activity': 'active' });
    const get = async headers => status(await call('GET', base + '/snapshots', owner.memberToken, undefined, headers), 200);
    const original = { contentHash: 'original_hash', blob: envelope(1), paidBlob: envelope(2) };
    assert.equal((await get()).conditionalWrites, true);
    for (const expectedHash of [false, [], 'short', 'p1.original_hash']) {
      status(await put({ ...original, expectedHash }), 400);
    }
    status(await put({ ...original, expectedHash: 'missing_hash' }), 412);
    status(await put({ ...original, expectedHash: null }), 200);
    const scan = '1700000000.' + 'a'.repeat(43);
    const before = await get({ 'X-Codex-Scan': scan, 'X-Codex-Activity': 'idle' });
    assert.equal(before.presence[0].scan, scan);
    const members = savedMembers();
    const stale = { blob: envelope(3), contentHash: 'stale_hash' };
    for (const expectedHash of [null, 'replaced_hash']) {
      assert.equal(status(await put({ ...stale, expectedHash }), 412).errorCode, 'SNAPSHOT_CHANGED');
    }
    assert.deepEqual(savedMembers(), members);
    const after = await get();
    assert.equal(after.etag, before.etag);
    assert.deepEqual(after.snapshots, before.snapshots);
    const writes = [4, 5].map(i => ({ contentHash: 'revision_' + i, blob: envelope(i) }));
    const results = await Promise.all(writes.map(w => put({ ...w, expectedHash: original.contentHash })));
    assert.deepEqual(results.map(r => r.status).sort(), [200, 412]);
    const winner = writes[results.findIndex(r => r.status === 200)];
    const current = await get();
    assert.equal(current.snapshots[0].contentHash, winner.contentHash);
    assert.equal(current.snapshots[0].blob, winner.blob);
    assert.ok(!current.presence[0].scan);
    status(await put({ ...original, expectedHash: winner.contentHash }), 200);
    status(await put(stale), 200);
    assert.equal((await get()).snapshots[0].contentHash, stale.contentHash);
  });

  test(backend + ' binds snapshots to the creator even with same-time invites and invalidates ETag on revocation', async t => {
    const { call } = setup(t, { now: () => 1700000000000 });
    const owner = await newGroup(call);
    const base = '/v1/groups/' + owner.groupId;
    const member = status(await call('POST', base + '/members', admin, { label: 'Owner' }), 201);
    const before = status(await call('GET', base + '/snapshots', member.memberToken), 200);
    assert.equal(before.ownerMemberId, owner.memberId);
    status(await call('DELETE', base + '/members/' + owner.memberId, admin), 200);
    const after = status(await call('GET', base + '/snapshots', member.memberToken, undefined,
      { 'If-None-Match': before.etag }), 200);
    assert.ok(!('ownerMemberId' in after));
    assert.notEqual(before.etag, after.etag);
  });

  test(backend + ' legacy ownership requires a unique group timestamp match including revoked ties', async t => {
    const dir = tempDir(t);
    const schema = readFileSync(new URL('../sync-relay/schema.sql', import.meta.url), 'utf8').replace('owner_member_id TEXT,', '');
    const dataFile = join(dir, 'legacy.json');
    const db = backend === 'D1' && mockD1(dir, schema);
    if (db) await db.prepare("INSERT INTO groups (group_id,account_hash,created_at) VALUES ('G','A',100)").bind().run();
    else writeFileSync(dataFile, JSON.stringify({groups:[{groupId:'G',accountHash:'A',createdAt:100}], members:[], snapshots:[]}));
    const store = db ? createD1Store(db) : createMemoryStore({ dataFile });
    const add = (memberId, createdAt) => store.addMember({ groupId:'G', memberId, createdAt, label:'', tokenHash:memberId });
    await add('a', 101);
    await add('z', 100);
    assert.equal((await store.listSnapshots('G','a')).ownerMemberId,'z');
    await add('b', 100);
    await store.revokeMember('G','b',102);
    assert.equal((await store.listSnapshots('G','a')).ownerMemberId,undefined);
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
    assert.equal(empty.etag, '"' + sha256('owner:' + a.memberId + '\n').slice(0, 32) + '"');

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
    const lines = snapshots.map(s => [s.memberId, s.updatedAt, s.contentHash, sha256(':' + s.blob)].join(':')).join('\n');
    assert.equal(etag, '"' + sha256('owner:' + a.memberId + '\n' + lines).slice(0, 32) + '"');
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

  test(backend + ' restores a private interrupted join once and clears it on upload or revocation', async t => {
    let clock = 1700000000000;
    const { call, savedMembers, reopen } = setup(t, { now: () => clock });
    const a = await newGroup(call);
    const base = '/v1/groups/' + a.groupId;
    const b = status(await call('POST', base + '/members', admin, {}), 201);
    const scan = '0000000000.' + 'a'.repeat(43);
    const marker = { 'X-Codex-Scan': scan, 'X-Codex-Join': envelope(3) };
    const pull = (token, headers) => call('GET', base + '/snapshots', token, undefined, headers);
    const put = expectedHash => call('PUT', base + '/snapshot', b.memberToken,
      { expectedHash, contentHash: 'first_content', blob: 'opaque' });
    status(await pull(b.memberToken, { ...marker, 'X-Codex-Join': 'e1.bad' }), 400);
    status(await pull(b.memberToken, { ...marker, 'X-Codex-Join': 'x'.repeat(8193) }), 413);
    status(await pull(b.memberToken, { ...marker, 'X-Codex-Scan': '1700000000.' + 'x'.repeat(43) }), 400);
    const joined = status(await pull(b.memberToken, marker), 200);
    assert.equal(joined.joinBlob, envelope(3));
    const stamp = clock;
    clock += 130000;
    const rival = { 'X-Codex-Scan': '0000000000.' + 'b'.repeat(43), 'X-Codex-Join': envelope(4) };
    const retried = status(await pull(b.memberToken, rival), 200);
    assert.equal(retried.joinBlob, envelope(3));
    assert.equal(retried.presence.find(m => m.memberId === b.memberId).scan, scan);
    const idle = await pull(b.memberToken, { 'X-Codex-Activity': 'idle',
      'X-Codex-Scan': '1700000001.' + 'c'.repeat(43), 'If-None-Match': '*' });
    status(idle, 304);
    assert.ok(!Buffer.from(idle.headers.get('x-codex-presence'), 'base64url').toString().includes(envelope(3)));
    const peer = status(await pull(a.memberToken), 200);
    assert.ok(!JSON.stringify(peer).includes(envelope(3)));
    assert.equal(peer.presence.find(m => m.memberId === b.memberId).scanReceivedAt, stamp);
    assert.ok(!JSON.stringify(status(await call('GET', base + '/members', admin), 200)).includes(envelope(3)));
    status(await put('missing_hash'), 412);
    const restored = status(await reopen()('GET', base + '/snapshots', b.memberToken), 200);
    assert.equal(restored.joinBlob, envelope(3));
    assert.equal(restored.presence.find(m => m.memberId === b.memberId).scan, scan);
    status(await put(null), 200);
    const complete = status(await pull(b.memberToken, rival), 200);
    assert.ok(!('joinBlob' in complete));
    assert.ok(!complete.presence.find(m => m.memberId === b.memberId).scan);
    assert.ok(!JSON.stringify(savedMembers()).includes(envelope(3)));
    assert.equal(status(await pull(a.memberToken, rival), 200).joinBlob, envelope(4));
    status(await call('DELETE', base + '/members/' + a.memberId, admin), 200);
    assert.ok(!JSON.stringify(savedMembers()).includes(envelope(4)));
  });

  test(backend + ' returns scan receipts on 304 without advancing them on idle heartbeats', async t => {
    let clock = 1700000000000;
    const { call } = setup(t, { now: () => clock });
    const a = await newGroup(call);
    const base = '/v1/groups/' + a.groupId + '/snapshots';
    const receipt = '1700000000.' + 'a'.repeat(43);
    const first = status(await call('GET', base, a.memberToken, undefined, {'X-Codex-Scan': receipt}), 200);
    assert.equal(first.presence[0].scan, receipt);
    assert.equal(first.presence[0].scanReceivedAt, clock);
    for (const scan of [null, 'invalid', receipt]) {
      clock += 130000;
      const res = await call('GET', base, a.memberToken, undefined, {'If-None-Match': first.etag, ...(scan ? {'X-Codex-Scan': scan} : {})});
      status(res, 304);
      const row = JSON.parse(Buffer.from(res.headers.get('x-codex-presence'), 'base64url')).presence[0];
      assert.equal(row[3], receipt);
      assert.equal(row[4], 1700000000000);
    }
    clock += 130000;
    const changed = status(await call('GET', base, a.memberToken, undefined, {'X-Codex-Scan': '1700000520.' + 'b'.repeat(43)}), 200);
    assert.equal(changed.presence[0].scanReceivedAt, clock);
  });

  test(backend + ' a new receipt inside the presence throttle keeps its actual first arrival on 304', async t => {
    let clock = 1700000000000;
    const { call } = setup(t, { now: () => clock });
    const a = await newGroup(call);
    const base = '/v1/groups/' + a.groupId + '/snapshots';
    const first = status(await call('GET', base, a.memberToken, undefined, { 'X-Codex-Scan': '1700000000.' + 'a'.repeat(43) }), 200);
    const receipt = '1700000060.' + 'b'.repeat(43);
    clock += 60000;
    const arrival = clock;
    for (const delay of [0, 70000, 130000]) {
      clock = arrival + delay;
      const res = await call('GET', base, a.memberToken, undefined, { 'X-Codex-Scan': receipt, 'If-None-Match': first.etag });
      status(res, 304);
      const row = JSON.parse(Buffer.from(res.headers.get('x-codex-presence'), 'base64url')).presence[0];
      assert.deepEqual(row.slice(3), [receipt, arrival]);
      assert.equal(row[1], delay < 120000 ? arrival : clock);
    }
  });

  test(backend + ' pending join saves the latest diagnostic timestamp with the first claim', async t => {
    const { call } = setup(t, { now: () => 1700000000000 });
    const a = await newGroup(call);
    const base = '/v1/groups/' + a.groupId;
    const pull = headers => call('GET', base + '/snapshots', a.memberToken, undefined, headers);
    status(await pull({ 'X-Codex-Sync': '3.7.11:HISTORY:0' }), 200);
    const latest = '3.7.11:HISTORY:1700000000';
    const marker = { 'X-Codex-Scan': '0000000000.' + 'p'.repeat(43), 'X-Codex-Join': envelope(1) };
    const joined = status(await pull({ ...marker, 'X-Codex-Activity': 'idle', 'X-Codex-Sync': latest }), 200);
    assert.equal(joined.presence[0].status, latest);
    assert.equal(status(await call('GET', base + '/members', admin), 200).members[0].status, latest);
    const repeated = status(await pull({ 'X-Codex-Scan': '1700000000.' + 'q'.repeat(43) }), 200);
    assert.equal(repeated.presence[0].scan, marker['X-Codex-Scan']);
    assert.equal(repeated.joinBlob, marker['X-Codex-Join']);
  });

  test(backend + ' reports sync failures independently of presence and verified scan coverage', async t => {
    const { call } = setup(t);
    const a = await newGroup(call);
    const pull = headers => call('GET', '/v1/groups/' + a.groupId + '/snapshots', a.memberToken, undefined, headers);
    const fault = '3.4.1:HISTORY:1700000000';
    const first = status(await pull({ 'X-Codex-Sync': fault }), 200);
    assert.equal(first.presence[0].status, fault);
    assert.ok(!first.presence[0].scan);
    const recovered = await pull({ 'X-Codex-Sync': '3.4.1:OK:1700000060', 'If-None-Match': first.etag });
    status(recovered, 304);
    const row = JSON.parse(Buffer.from(recovered.headers.get('x-codex-presence'), 'base64url')).presence[0];
    assert.deepEqual(row.slice(3), [null, null, '3.4.1:OK:1700000060']);
    const adminList = status(await call('GET', '/v1/groups/' + a.groupId + '/members', admin), 200);
    assert.equal(adminList.members[0].status, row[5]);
    const bad = status(await pull({ 'X-Codex-Sync': 'private path' }), 200);
    assert.equal(bad.presence[0].status, row[5]);
  });

  test(backend + ' legacy heartbeat clears status immediately and preserves verified scan receipt', async t => {
    let clock = 1700000000000;
    const { call } = setup(t, { now: () => clock });
    const a = await newGroup(call);
    const base = '/v1/groups/' + a.groupId;
    const pull = headers => call('GET', base + '/snapshots', a.memberToken, undefined, headers);
    const scan = '1700000000.' + 'a'.repeat(43);
    const fault = '3.4.1:HISTORY:1700000000';
    const first = status(await pull({ 'X-Codex-Activity': 'idle', 'X-Codex-Scan': scan, 'X-Codex-Sync': fault }), 200);
    const scannedAt = clock;
    clock += 120000;
    assert.equal(status(await pull({}), 200).presence[0].status, fault);
    clock += 1000;
    const heartbeat = await pull({ 'X-Codex-Activity': 'idle', 'If-None-Match': first.etag });
    status(heartbeat, 304);
    const row = JSON.parse(Buffer.from(heartbeat.headers.get('x-codex-presence'), 'base64url')).presence[0];
    assert.deepEqual(row, [a.memberId, clock, 'i', scan, scannedAt]);
    assert.ok(!status(await call('GET', base + '/members', admin), 200).members[0].status);
    clock += 86400000;
    assert.ok(!status(await pull({ 'X-Codex-Activity': 'active' }), 200).presence[0].status);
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

test('a populated D1 store upgrades on the first conditional read without changing existing receipts', async t => {
  const oldSchema = readFileSync(new URL('../sync-relay/schema.sql', import.meta.url), 'utf8').replace('snapshot_digest TEXT,', '');
  const db = mockD1(tempDir(t), oldSchema);
  const clock = 1700000000000;
  const open = () => client(createRelayHandler({ store: createD1Store(db), adminSecret: admin, now: () => clock }));
  const owner = await newGroup(open());
  const base = '/v1/groups/' + owner.groupId;
  const receipt = '1700000000.' + 'a'.repeat(43);
  db.prepare('INSERT INTO snapshots VALUES (?,?,?,?,?)').bind(owner.groupId, owner.memberId, clock, 'old_hash', envelope(1)).run();
  db.prepare('UPDATE members SET scan_receipt=?,scan_received_at=?,last_seen_at=?').bind(receipt, clock, clock).run();
  const oldTag = '"' + sha256('owner:' + owner.memberId + '\n' + owner.memberId + ':' + clock + ':old_hash').slice(0,32) + '"';
  const pull = etag => open()('GET', base + '/snapshots', owner.memberToken, undefined, { 'If-None-Match': etag });
  const unchanged = await pull(oldTag);
  status(unchanged, 304);
  assert.deepEqual(JSON.parse(Buffer.from(unchanged.headers.get('x-codex-presence'), 'base64url')).presence[0].slice(3), [receipt, clock]);
  status(await open()('PUT', base + '/snapshot', owner.memberToken,
    { expectedHash: 'old_hash', contentHash: 'old_hash', blob: envelope(2) }), 200);
  const latest = status(await pull(oldTag), 200);
  assert.deepEqual(latest.snapshots, [{ memberId: owner.memberId, updatedAt: clock, blob: envelope(2), contentHash: 'old_hash' }]);
  assert.ok(!latest.presence[0].scan);
  status(await pull(latest.etag), 304);
});

test('a delayed D1 read retries if a concurrent request already upgraded the same store', async t => {
  const schema = readFileSync(new URL('../sync-relay/schema.sql', import.meta.url), 'utf8').replace('snapshot_digest TEXT,', '');
  const db = mockD1(tempDir(t), schema);
  const store = createD1Store(db);
  const owner = await newGroup(client(createRelayHandler({ store, adminSecret: admin })));
  // Both queries hit the old schema. Deliver the first error only after the second has migrated it.
  const batch = db.batch;
  let resume;
  db.batch = async statements => {
    db.batch = batch;
    try { return batch(statements); }
    catch (error) {
      await new Promise(resolve => { resume = resolve; });
      throw error;
    }
  };
  const read = () => store.listSnapshots(owner.groupId, owner.memberId);
  const delayed = read();
  assert.equal(typeof resume, 'function');
  const upgraded = await read();
  resume();
  assert.equal(upgraded.ownerMemberId, owner.memberId);
  assert.deepEqual(await delayed, upgraded);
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
  const original = status(await call('GET', base + '/snapshots', owner.memberToken), 200);
  const restored = load();
  status(await restored('GET', base + '/snapshots', owner.memberToken, undefined, { 'If-None-Match': original.etag }), 304);
  const entries = status(await restored('GET', base + '/snapshots', owner.memberToken), 200).snapshots;
  assert.equal(entries.length, 1);
  assert.equal(entries[0].blob, payload.blob);
  status(await restored('GET', base + '/snapshots', member.memberToken), 403);
  for (const { memberToken } of [owner, member]) assert.ok(!readFileSync(dataFile, 'utf8').includes(memberToken));
});

test('authenticated pulls and wildcard heartbeats share a short, anonymous required-version lookup', async () => {
  let time = 0, body = 'v99.0.1\n';
  const calls = [];
  const updateHint = createUpdateHint({now: () => time, fetchMarker: async (url, init) => {
    calls.push([url, Object.keys(init)]);
    return body === null ? new Response(null, {status:404}) : new Response(body);
  }});
  const call = client(createRelayHandler({ store:createMemoryStore(), adminSecret:admin, updateHint }));
  const owner = await newGroup(call);
  const path = '/v1/groups/' + owner.groupId + '/snapshots';
  const ask = {'X-Codex-Update-Hint':'1'};
  const header = 'X-Codex-Required-Version';
  const pull = etag => call('GET',path,owner.memberToken,undefined,etag ? {...ask,'If-None-Match':etag} : ask);
  status(await call('GET',path,'invalid',undefined,ask),401);
  const legacy = await call('GET',path,owner.memberToken);
  assert.equal(legacy.headers.has(header),false);
  assert.equal(calls.length,0);
  const [fresh, idle] = await Promise.all([pull(), pull('*')]);
  status(idle,304);
  assert.equal(idle.headers.get(header),'99.0.1');
  const {etag} = status(fresh,200);
  assert.equal(etag,legacy.data.etag);
  assert.equal(fresh.headers.get(header),'99.0.1');
  for (const validator of [etag,'*']) {
    const heartbeat = await pull(validator);
    status(heartbeat,304);
    assert.equal(heartbeat.headers.get(header),'99.0.1');
    assert.ok(heartbeat.headers.has('X-Codex-Presence'));
  }
  assert.deepEqual(calls,[['https://github.com/DrFanghaiz/codex-usage-card/releases/latest/download/codex-usage-card.required-update.txt',['signal']]]);
  for (body of [null,'v01.2.3','v3.2.1-beta','v1.2.3\nurl','x'.repeat(37)]) {
    time+=60000;
    const heartbeat=await pull('*');
    status(heartbeat,304);
    assert.equal(heartbeat.headers.has(header),false);
  }
  body='v99.0.2';
  time+=60000;
  assert.equal((await pull(etag)).headers.get(header),'99.0.2');
});

test('slow or offline marker lookup leaves sync working and avoids a request per member', async () => {
  let count=0, time=0;
  const updateHint=createUpdateHint({now:()=>time,timeoutMs:20,fetchMarker:async (_, {signal})=>{
    if(++count>1) throw new Error('offline');
    return new Promise((_,reject)=>signal.addEventListener('abort',()=>reject(signal.reason)));
  }});
  const call=client(createRelayHandler({store:createMemoryStore(), adminSecret:admin,updateHint}));
  const owner=await newGroup(call);
  const get=()=>call('GET','/v1/groups/'+owner.groupId+'/snapshots',owner.memberToken,undefined,{'X-Codex-Update-Hint':'1'});
  for (const response of await Promise.all([get(),get(),get()])) {
    status(response,200);
    assert.equal(response.headers.has('X-Codex-Required-Version'),false);
  }
  assert.equal(count,1);
  time+=60000;
  status(await get(),200);
  status(await get(),200);
  assert.equal(count,2);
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

test('public version check needs no group, credentials or database', async () => {
  for (const requiredVersion of ['3.5.1', null]) {
    const handle = createRelayHandler({updateHint: async () => requiredVersion});
    const response = await handle(new Request('https://relay.test/v1/update'));
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), {requiredVersion});
  }
});
