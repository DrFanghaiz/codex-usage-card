import { mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';

const PRESENCE_WRITE_INTERVAL_MS = 120000;

function storedMember({ groupId, memberId, label, createdAt, tokenHash }) {
  return { groupId, memberId, label, createdAt, token_hash: tokenHash, revokedAt: null, lastSeenAt: null, activity: null };
}

export function createMemoryStore({ dataFile } = {}) {
  let state = { groups: [], members: [], snapshots: [] };
  if (dataFile) {
    mkdirSync(dirname(dataFile), { recursive: true });
    try {
      state = JSON.parse(readFileSync(dataFile, 'utf8'));
      if (![state.groups, state.members, state.snapshots].every(Array.isArray)) {
        throw new Error('Invalid relay data file');
      }
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
    }
  }

  function commit(changes) {
    const next = { ...state, ...changes };
    if (dataFile) {
      // One process owns the file. Publish the new state only after the rename succeeds.
      const temporary = dataFile + '.tmp';
      writeFileSync(temporary, JSON.stringify(next), { mode: 0o600 });
      renameSync(temporary, dataFile);
    }
    state = next;
  }

  function active(groupId, memberId) {
    return state.members.some(m => m.groupId === groupId && m.memberId === memberId && m.revokedAt === null);
  }

  return {
    createGroup(accountHash, owner) {
      const { groupId, createdAt } = owner;
      commit({
        groups: [...state.groups, { groupId, accountHash, createdAt, ownerMemberId: owner.memberId }],
        members: [...state.members, storedMember(owner)],
      });
    },
    hasGroup(groupId) {
      return state.groups.some(g => g.groupId === groupId);
    },
    addMember(member) {
      const count = state.members.filter(m => m.groupId === member.groupId && m.revokedAt === null).length;
      if (count >= 32) return false;
      commit({ members: [...state.members, storedMember(member)] });
      return true;
    },
    findMember(tokenHash) {
      const member = state.members.find(m => m.token_hash === tokenHash);
      if (!member) return null;
      const { groupId, memberId, revokedAt } = member;
      return { groupId, memberId, revokedAt };
    },
    listMembers(groupId) {
      return state.members.filter(m => m.groupId === groupId).map(({ memberId, label, createdAt, revokedAt, lastSeenAt = null, activity = null, status }) => ({
        memberId, label, createdAt, revokedAt,
        lastSyncedAt: state.snapshots.find(s => s.groupId === groupId && s.memberId === memberId)?.updatedAt ?? null,
        lastSeenAt, activity, ...(status && !revokedAt ? { status } : {}),
      }));
    },
    revokeMember(groupId, memberId, now) {
      const member = state.members.find(m => m.groupId === groupId && m.memberId === memberId);
      if (!member) return null;
      if (member.revokedAt !== null) return member.revokedAt;
      commit({
        members: state.members.map(m => m === member ? { ...m, revokedAt: now, scan: null, scanReceivedAt: null, joinBlob: null } : m),
        snapshots: state.snapshots.filter(s => s.groupId !== groupId || s.memberId !== memberId),
      });
      return now;
    },
    putSnapshot(groupId, memberId, { updatedAt, contentHash, blob, blobDigest, activity = null, expectedHash }) {
      if (!active(groupId, memberId)) return false;
      if (expectedHash !== undefined) {
        const previous = state.snapshots.find(s => s.groupId === groupId && s.memberId === memberId);
        if ((previous?.contentHash.replace(/^p1\./, '') ?? null) !== expectedHash) return false;
      }
      const others = state.snapshots.filter(s => s.groupId !== groupId || s.memberId !== memberId);
      const members = state.members.map(m =>
        m.groupId === groupId && m.memberId === memberId && m.revokedAt === null
          ? { ...m, scan: null, scanReceivedAt: null, joinBlob: null, lastSeenAt: updatedAt, activity: activity ?? m.activity ?? null }
          : m);
      commit({ members, snapshots: [...others, { groupId, memberId, updatedAt, contentHash, blob, blobDigest }] });
      return true;
    },
    listSnapshots(groupId, memberId, presenceTouch = null) {
      const current = state.members.find(m => m.groupId === groupId && m.memberId === memberId && m.revokedAt === null);
      if (!current) return null;
      let joinBlob = current.joinBlob;
      if (presenceTouch && Number.isFinite(presenceTouch.now)) {
        const nextActivity = presenceTouch.activity ?? null;
        const stale = current.lastSeenAt == null || current.lastSeenAt <= presenceTouch.now - PRESENCE_WRITE_INTERVAL_MS;
        const changed = nextActivity !== null && (current.activity ?? '') !== nextActivity;
        const pending = presenceTouch.scan?.startsWith('0000000000.');
        const claim = pending && !current.scan?.startsWith('0000000000.') &&
          !state.snapshots.some(s => s.groupId === groupId && s.memberId === memberId);
        const scan = claim || (!pending && !current.scan?.startsWith('0000000000.')) ? presenceTouch.scan : null;
        if (claim) joinBlob = presenceTouch.joinBlob;
        const status = presenceTouch.status ?? (nextActivity ? null : current.status);
        const statusChanged = status?.split(':', 2).join(':') !== current.status?.split(':', 2).join(':');
        if (stale || changed || statusChanged || (scan && scan !== current.scan)) {
          commit({
            members: state.members.map(m =>
              m === current ? {
                ...m, joinBlob, status, scan: scan ?? m.scan ?? null,
                scanReceivedAt: scan && scan !== m.scan ? presenceTouch.now : m.scanReceivedAt ?? null,
                lastSeenAt: presenceTouch.now, activity: nextActivity ?? m.activity ?? null,
              } : m),
          });
        }
      }
      const snapshots = state.snapshots.filter(s => s.groupId === groupId && active(groupId, s.memberId))
        .map(({ memberId, updatedAt, contentHash, blob, blobDigest }) => ({ memberId, updatedAt, contentHash, blob, blobDigest }))
        .sort((a, b) => a.memberId < b.memberId ? -1 : a.memberId > b.memberId ? 1 : 0);
      const presence = state.members.filter(m => m.groupId === groupId && m.revokedAt === null)
        .map(({ memberId, lastSeenAt = null, activity = null, scan = null, scanReceivedAt = null, status }) => ({ memberId, lastSeenAt, activity, ...(status ? { status } : {}), ...(scan ? { scan, scanReceivedAt } : {}) }));
      const group = state.groups.find(g => g.groupId === groupId);
      let ownerMemberId = group?.ownerMemberId;
      if (ownerMemberId == null && Number.isSafeInteger(group?.createdAt)) {
        // Legacy stores saved the same timestamp for group and creator. Count revoked ties too.
        const matches = state.members.filter(m => m.groupId === groupId && m.createdAt === group.createdAt);
        if (matches.length === 1) ownerMemberId = matches[0].memberId;
      }
      return { snapshots, presence, joinBlob, ownerMemberId: active(groupId, ownerMemberId) ? ownerMemberId : undefined };
    },
  };
}
