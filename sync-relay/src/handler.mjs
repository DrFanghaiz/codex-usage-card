const encoder = new TextEncoder();
const jsonHeaders = {
  'Content-Type': 'application/json; charset=utf-8',
  'Cache-Control': 'no-store',
};

function json(status, body, headers) {
  return new Response(JSON.stringify(body), { status, headers: { ...jsonHeaders, ...headers } });
}

function fail(status, errorCode) {
  return json(status, { ok: false, errorCode });
}

async function digest(text) {
  return new Uint8Array(await globalThis.crypto.subtle.digest('SHA-256', encoder.encode(text)));
}

async function hash(text) {
  return Array.from(await digest(text), byte => byte.toString(16).padStart(2, '0')).join('');
}

function randomId(bytes) {
  const values = globalThis.crypto.getRandomValues(new Uint8Array(bytes));
  return btoa(String.fromCharCode(...values)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function encodeBase64Url(text) {
  const bytes = encoder.encode(text);
  let binary = '';
  for (let i = 0; i < bytes.length; i++) binary += String.fromCharCode(bytes[i]);
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function parseActivityHeader(request) {
  const raw = request.headers.get('X-Codex-Activity')?.trim().toLowerCase();
  return raw === 'active' || raw === 'idle' ? raw : null;
}

function validEnvelope(blob) {
  const cipher = /^e1\.[\w-]{22}\.([\w-]+)\.[\w-]{43}$/.exec(blob)?.[1];
  return cipher && cipher.length >= 22 && cipher.length % 4 !== 1 && Math.floor(cipher.length * 3 / 4) % 16 === 0;
}

function encodePresenceHeader(serverTime, presence) {
  const compact = presence.map(p => [
    p.memberId,
    p.lastSeenAt ?? null,
    p.activity === 'active' ? 'a' : p.activity === 'idle' ? 'i' : '',
    ...(p.scan || p.status ? [p.scan ?? null, p.scanReceivedAt ?? null] : []),
    ...(p.status ? [p.status] : []),
  ]);
  return encodeBase64Url(JSON.stringify({ serverTime, presence: compact }));
}

function labelFor(input, fallback) {
  if (input === undefined) return fallback;
  if (typeof input !== 'string') throw fail(400, 'INVALID_LABEL');
  return Array.from(input.replace(/[\u0000-\u001f\u007f-\u009f]/gu, '')).slice(0, 32).join('');
}

async function readObject(request, limit) {
  if (limit !== undefined && Number(request.headers.get('Content-Length')) > limit) {
    throw fail(413, 'PAYLOAD_TOO_LARGE');
  }
  if (!request.body) throw fail(400, 'INVALID_JSON');
  const reader = request.body.getReader();
  const decoder = new TextDecoder('utf-8', { fatal: true });
  let size = 0;
  let text = '';
  try {
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (limit !== undefined && size > limit) {
        void reader.cancel().catch(() => {});
        throw fail(413, 'PAYLOAD_TOO_LARGE');
      }
      text += decoder.decode(value, { stream: true });
    }
    const parsed = JSON.parse(text + decoder.decode());
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) throw fail(400, 'INVALID_JSON');
    return parsed;
  } catch (error) {
    if (error instanceof Response) throw error;
    throw fail(400, 'INVALID_JSON');
  } finally {
    reader.releaseLock();
  }
}

async function issueMember(groupId, label, createdAt) {
  const memberId = randomId(12);
  const memberToken = randomId(32);
  const member = { groupId, memberId, label, createdAt, tokenHash: await hash(memberToken) };
  return { member, receipt: { ok: true, groupId, memberId, label, createdAt, memberToken } };
}

// A dot is forbidden in client hashes, so even arbitrary legacy blobs cannot
// collide with a paired snapshot. Keep the two ciphertexts in one atomic row.
function unpackSnapshot(row) {
  if (!row.contentHash.startsWith('p1.')) return row;
  const separator = row.blob.indexOf(':');
  return {
    ...row, contentHash: row.contentHash.slice(3),
    paidBlob: row.blob.slice(0, separator), blob: row.blob.slice(separator + 1),
  };
}

export function createRelayHandler({ store, adminSecret, now = Date.now, maxBlobBytes = 524288, updateHint }) {
  return async function handle(request) {
    try {
      const path = new URL(request.url).pathname;
      const method = request.method;
      if (method === 'GET' && path === '/v1/health') return json(200, { ok: true, version: 1 });

      if (method === 'GET' && path === '/v1/update') {
        return json(200, { requiredVersion: (await updateHint?.()) ?? null });
      }

      const match = /^\/v1\/groups\/([A-Za-z0-9_-]+)\/(members|snapshot|snapshots)(?:\/([A-Za-z0-9_-]+))?$/.exec(path);
      const [, groupId, resource, targetId] = match ?? [];
      const createGroup = path === '/v1/groups' && method === 'POST';
      const token = /^Bearer +([^\s]+)$/i.exec(request.headers.get('Authorization') ?? '')?.[1];
      if (createGroup || resource === 'members') {
        if (!adminSecret?.trim()) return fail(503, 'RELAY_NOT_CONFIGURED');
        if (!token) return fail(401, 'UNAUTHORIZED');
        const [expected, actual] = await Promise.all([digest(adminSecret), digest(token)]);
        let difference = 0;
        for (let i = 0; i < expected.length; i++) difference |= expected[i] ^ actual[i];
        if (difference !== 0) return fail(401, 'UNAUTHORIZED');

        if (createGroup) {
          const { accountHash, ownerLabel } = await readObject(request, 16384);
          if (typeof accountHash !== 'string' || !/^[A-Za-z0-9_-]{16,80}$/.test(accountHash)) {
            return fail(400, 'INVALID_ACCOUNT_HASH');
          }
          const { member, receipt } = await issueMember(randomId(18), labelFor(ownerLabel, 'Owner'), now());
          await store.createGroup(accountHash, member);
          return json(201, { ...receipt, accountHash });
        }
        if (!targetId && (method === 'GET' || method === 'POST')) {
          if (!await store.hasGroup(groupId)) return fail(404, 'GROUP_NOT_FOUND');
          if (method === 'GET') return json(200, { ok: true, groupId, members: await store.listMembers(groupId) });
          const { label } = await readObject(request, 16384);
          const { member, receipt } = await issueMember(groupId, labelFor(label, ''), now());
          if (!await store.addMember(member)) return fail(409, 'MEMBER_LIMIT');
          return json(201, receipt);
        }
        if (method === 'DELETE' && targetId) {
          const revokedAt = await store.revokeMember(groupId, targetId, now());
          if (revokedAt === null) return fail(404, 'MEMBER_NOT_FOUND');
          return json(200, { ok: true, groupId, memberId: targetId, revokedAt });
        }
      }

      const upload = resource === 'snapshot' && method === 'PUT';
      if (targetId || !(upload || (resource === 'snapshots' && method === 'GET'))) {
        return fail(404, 'NOT_FOUND');
      }
      const tokenHash = token && await hash(token);
      const member = tokenHash && await store.findMember(tokenHash);
      if (!member) return fail(401, 'UNAUTHORIZED');
      if (member.groupId !== groupId || member.revokedAt !== null) return fail(403, 'FORBIDDEN');
      const { memberId } = member;
      const activity = parseActivityHeader(request);
      if (upload) {
        const { contentHash, blob, paidBlob, expectedHash } = await readObject(request, maxBlobBytes + 4096);
        const validHash = value => typeof value === 'string' && /^[A-Za-z0-9_-]{8,128}$/.test(value);
        if (!validHash(contentHash)) {
          return fail(400, 'INVALID_CONTENT_HASH');
        }
        if (expectedHash != null && !validHash(expectedHash)) return fail(400, 'INVALID_EXPECTED_HASH');
        if (typeof blob !== 'string' || !blob) return fail(400, 'INVALID_BLOB');
        const snapshot = { contentHash, blob, activity: activity ?? 'active' };
        if (paidBlob !== undefined) {
          if (typeof paidBlob !== 'string') return fail(400, 'INVALID_PAID_BLOB');
          if (paidBlob.length > 128 * 1024) return fail(413, 'PAYLOAD_TOO_LARGE');
          if (!validEnvelope(paidBlob)) return fail(400, 'INVALID_PAID_BLOB');
          snapshot.contentHash = 'p1.' + contentHash;
          snapshot.blob = paidBlob + ':' + blob;
        }
        if (encoder.encode(blob).byteLength + (paidBlob?.length ?? 0) > maxBlobBytes) return fail(413, 'PAYLOAD_TOO_LARGE');
        const updatedAt = now();
        // A retransmission can have the same millisecond and content hash but
        // different envelopes. Bind the validator to both at upload time.
        snapshot.blobDigest = await hash((paidBlob ?? '') + ':' + blob);
        if (!await store.putSnapshot(groupId, memberId, { updatedAt, expectedHash, ...snapshot })) {
          if (expectedHash !== undefined && (await store.findMember(tokenHash))?.revokedAt === null) {
            return fail(412, 'SNAPSHOT_CHANGED');
          }
          return fail(403, 'FORBIDDEN');
        }
        return json(200, { ok: true, groupId, memberId, updatedAt, contentHash });
      }

      const serverTime = now();
      // Advisory only. Never use reported timestamps to extend verified usage coverage.
      const raw = request.headers.get('X-Codex-Sync');
      const status = /^\d{1,5}\.\d{1,5}\.\d{1,5}:(?:READ|HISTORY|CONFLICT|NETWORK|TIMEOUT|AUTH|OTHER|OK):(?:0|\d{10})$/.test(raw) ? raw : null;
      const receipt = request.headers.get('X-Codex-Scan');
      const scan = /^[0-9]{10}\.[A-Za-z0-9_-]{43}$/.test(receipt ?? '') ? receipt : null;
      const joinBlob = request.headers.get('X-Codex-Join');
      if (joinBlob !== null) {
        if (joinBlob.length > 8192) return fail(413, 'PAYLOAD_TOO_LARGE');
        if (!scan?.startsWith('0000000000.') || !validEnvelope(joinBlob)) return fail(400, 'INVALID_JOIN_BLOB');
      }
      const [listed, version] = await Promise.all([
        store.listSnapshots(groupId, memberId, { now: serverTime, activity, scan, joinBlob, status }),
        request.headers.get('X-Codex-Update-Hint') === '1' && updateHint?.(),
      ]);
      if (listed === null) return fail(403, 'FORBIDDEN');
      // Keep existing validators for pre-upgrade rows until their next PUT.
      const lines = [];
      const snapshots = (Array.isArray(listed) ? listed : listed.snapshots).map(({ blobDigest, ...stored }) => {
        const row = unpackSnapshot(stored);
        lines.push(`${row.memberId}:${row.updatedAt}:${row.contentHash}` + (blobDigest ? ':' + blobDigest : ''));
        return row;
      });
      const presence = Array.isArray(listed) ? [] : (listed.presence ?? []);
      const ownerMemberId = listed.ownerMemberId ?? undefined;
      const etag = '"' + (await hash('owner:' + (ownerMemberId ?? '') + '\n' + lines.join('\n'))).slice(0, 32) + '"';
      const headers = { ETag: etag, 'X-Codex-Presence': encodePresenceHeader(serverTime, presence) };
      if (version) headers['X-Codex-Required-Version'] = version;
      const validators = request.headers.get('If-None-Match')?.split(',').map(value => value.trim());
      if (validators?.some(value => value === '*' || value.replace(/^W\//, '') === etag)) {
        return new Response(null, { status: 304, headers: { ...headers, 'Cache-Control': 'no-store' } });
      }
      return json(200, { ok: true, groupId, serverTime, etag, snapshots, presence, ownerMemberId, conditionalWrites: true,
        joinBlob: listed.joinBlob ?? undefined }, headers);
    } catch (error) {
      if (error instanceof Response) return error;
      return fail(500, 'INTERNAL_ERROR');
    }
  };
}
