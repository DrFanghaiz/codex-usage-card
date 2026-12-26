const PRESENCE_WRITE_INTERVAL_MS = 120000;

export function createD1Store(db) {
  const query = (sql, ...values) => db.prepare(sql).bind(...values);
  let presenceMigrated = false;
  let migrationPromise = null;

  async function ensurePresenceColumns(error) {
    const text = `${error?.message ?? error ?? ''} ${error?.cause?.message ?? ''}`;
    if (!/no such column:\s*(?:m\.)?(?:last_seen_at|last_activity|scan_receipt|scan_received_at|join_blob|sync_status|snapshot_digest)\b/i.test(text)) {
      throw error;
    }
    // A query issued before migration may fail after it completed. Its caller
    // still needs the single retry, without running the ALTERs a second time.
    if (presenceMigrated) return;
    if (!migrationPromise) {
      migrationPromise = (async () => {
        for (const column of ['last_seen_at INTEGER', 'last_activity TEXT', 'scan_receipt TEXT', 'scan_received_at INTEGER', 'join_blob TEXT', 'sync_status TEXT', 'snapshot_digest TEXT']) {
          try {
            await query(`ALTER TABLE members ADD COLUMN ${column}`).run();
          } catch (alterError) {
            const alterText = `${alterError?.message ?? alterError ?? ''} ${alterError?.cause?.message ?? ''}`;
            if (!/duplicate column name/i.test(alterText)) throw alterError;
          }
        }
        presenceMigrated = true;
      })().finally(() => { migrationPromise = null; });
    }
    await migrationPromise;
  }

  async function withOwnerSchema(run) {
    try { return await run(); }
    catch (error) {
      const text = [error?.message, error?.cause?.message].join(' ');
      if (!/(?:no such column: (?:g\.)?|no column named )owner_member_id\b/i.test(text)) throw error;
      try { await query('ALTER TABLE groups ADD COLUMN owner_member_id TEXT').run(); }
      catch (other) {
        if (!/duplicate column name/i.test(other?.message)) throw other;
      }
      return await run();
    }
  }

  async function withPresenceSchema(run) {
    try { return await run(); }
    catch (error) {
      await ensurePresenceColumns(error);
      return await run();
    }
  }

  return {
    async createGroup(accountHash, owner) {
      const { groupId, memberId, label, tokenHash, createdAt } = owner;
      await withOwnerSchema(() => db.batch([
        query('INSERT INTO groups (group_id, account_hash, created_at, owner_member_id) VALUES (?, ?, ?, ?)', groupId, accountHash, createdAt, memberId),
        query(`INSERT INTO members (group_id, member_id, label, token_hash, created_at)
               VALUES (?, ?, ?, ?, ?)`, groupId, memberId, label, tokenHash, createdAt),
      ]));
    },
    async hasGroup(groupId) {
      return Boolean(await query('SELECT 1 FROM groups WHERE group_id = ?', groupId).first());
    },
    async addMember({ groupId, memberId, label, tokenHash, createdAt }) {
      const result = await query(`
        INSERT INTO members (group_id, member_id, label, token_hash, created_at)
        SELECT ?, ?, ?, ?, ? WHERE
          (SELECT COUNT(*) FROM members WHERE group_id = ? AND revoked_at IS NULL) < 32
      `, groupId, memberId, label, tokenHash, createdAt, groupId).run();
      return result.meta.changes === 1;
    },
    findMember(tokenHash) {
      return query(`SELECT group_id AS groupId, member_id AS memberId, revoked_at AS revokedAt
                    FROM members WHERE token_hash = ?`, tokenHash).first();
    },
    async listMembers(groupId) {
      return withPresenceSchema(async () => {
        const { results } = await query(`
          SELECT m.member_id AS memberId, m.label, m.created_at AS createdAt, m.revoked_at AS revokedAt,
                 s.updated_at AS lastSyncedAt, m.last_seen_at AS lastSeenAt, m.last_activity AS activity, CASE WHEN m.revoked_at IS NULL THEN m.sync_status END AS status
          FROM members m LEFT JOIN snapshots s USING (group_id, member_id)
          WHERE m.group_id = ? ORDER BY m.created_at, m.member_id
        `, groupId).all();
        for (const member of results) if (!member.status) delete member.status;
        return results;
      });
    },
    async revokeMember(groupId, memberId, now) {
      return withPresenceSchema(async () => {
        const [updated] = await db.batch([
          query(`UPDATE members SET revoked_at = COALESCE(revoked_at, ?), scan_receipt = NULL, scan_received_at = NULL, join_blob = NULL, snapshot_digest = NULL
                 WHERE group_id = ? AND member_id = ? RETURNING revoked_at`, now, groupId, memberId),
          query('DELETE FROM snapshots WHERE group_id = ? AND member_id = ?', groupId, memberId),
        ]);
        return updated.results[0]?.revoked_at ?? null;
      });
    },
    async putSnapshot(groupId, memberId, { updatedAt, contentHash, blob, blobDigest = null, activity = null, expectedHash }) {
      return withPresenceSchema(async () => {
        // One transaction. Both writes check the same previous snapshot before replacing it.
        let guard = 'WHERE group_id = ? AND member_id = ? AND revoked_at IS NULL';
        const args = [groupId, memberId];
        if (expectedHash !== undefined) {
          guard += ` AND (SELECT CASE WHEN substr(content_hash, 1, 3) = 'p1.'
                                    THEN substr(content_hash, 4) ELSE content_hash END
                          FROM snapshots WHERE group_id = ? AND member_id = ?) IS ?`;
          args.push(groupId, memberId, expectedHash);
        }
        const [, result] = await db.batch([
          query(`
            UPDATE members
            SET last_seen_at = ?, last_activity = COALESCE(?, last_activity), snapshot_digest = ?,
                scan_receipt = NULL, scan_received_at = NULL, join_blob = NULL
            ${guard}
          `, updatedAt, activity, blobDigest, ...args),
          query(`
            INSERT INTO snapshots (group_id, member_id, updated_at, content_hash, blob)
            SELECT group_id, member_id, ?, ?, ? FROM members
            ${guard}
            ON CONFLICT (group_id, member_id) DO UPDATE SET
              updated_at = excluded.updated_at, content_hash = excluded.content_hash, blob = excluded.blob
          `, updatedAt, contentHash, blob, ...args),
        ]);
        return result.meta.changes === 1;
      });
    },
    async listSnapshots(groupId, memberId, presenceTouch = null) {
      return withPresenceSchema(async () => {
        const statements = [];
        if (presenceTouch && Number.isFinite(presenceTouch.now)) {
          const now = presenceTouch.now;
          const activity = presenceTouch.activity ?? null;
          const status = presenceTouch.status ?? null;
          // Legacy heartbeats replace prior diagnostics. Plain snapshot reads do not.
          const clearStatus = activity && !status ? 1 : 0;
          const pending = presenceTouch.scan?.startsWith('0000000000.');
          const scan = pending ? null : presenceTouch.scan ?? null;
          // A join is write-once until its first successful snapshot. Keep
          // the private envelope and public commitment in one transaction.
          if (pending) statements.push(query(`
            UPDATE members SET scan_receipt = ?, scan_received_at = ?, join_blob = ?,
                               sync_status = CASE WHEN ? THEN NULL ELSE COALESCE(?, sync_status) END,
                               last_seen_at = ?, last_activity = COALESCE(?, last_activity)
            WHERE group_id = ? AND member_id = ? AND revoked_at IS NULL
              AND substr(scan_receipt, 1, 11) IS NOT '0000000000.'
              AND NOT EXISTS (SELECT 1 FROM snapshots WHERE group_id = ? AND member_id = ?)
          `, presenceTouch.scan, now, presenceTouch.joinBlob ?? null, clearStatus, status, now, activity, groupId, memberId, groupId, memberId));
          statements.push(query(`
            UPDATE members
            SET last_seen_at = ?, last_activity = COALESCE(?, last_activity),
                sync_status = CASE WHEN ? THEN NULL ELSE COALESCE(?, sync_status) END,
                scan_received_at = CASE WHEN substr(scan_receipt, 1, 11) IS NOT '0000000000.'
                                        AND ? IS NOT NULL AND scan_receipt IS NOT ? THEN ? ELSE scan_received_at END,
                scan_receipt = CASE WHEN substr(scan_receipt, 1, 11) = '0000000000.' THEN scan_receipt ELSE COALESCE(?, scan_receipt) END
            WHERE group_id = ? AND member_id = ? AND revoked_at IS NULL
              AND ((? AND sync_status IS NOT NULL) OR (? IS NOT NULL AND COALESCE(sync_status, '') NOT LIKE ?)
                   OR (? IS NOT NULL AND scan_receipt IS NOT ? AND substr(scan_receipt, 1, 11) IS NOT '0000000000.')
                   OR last_seen_at IS NULL OR last_seen_at <= ? OR (? IS NOT NULL AND COALESCE(last_activity, '') != ?))
          `, now, activity, clearStatus, status, scan, scan, now, scan, groupId, memberId, clearStatus, status, status && status.slice(0,status.lastIndexOf(':')+1) + '%', scan, scan, now - PRESENCE_WRITE_INTERVAL_MS, activity, activity));
        }
        const offset = statements.length;
        statements.push(
          query(`SELECT m.join_blob AS joinBlob, COALESCE(g.owner_member_id,
                   (SELECT CASE WHEN COUNT(*) = 1 THEN MIN(member_id) END FROM members
                    WHERE group_id = g.group_id AND created_at = g.created_at)) AS ownerMemberId
                 FROM members m JOIN groups g USING (group_id)
                 WHERE m.group_id = ? AND m.member_id = ? AND m.revoked_at IS NULL`, groupId, memberId),
          query(`SELECT s.member_id AS memberId, s.updated_at AS updatedAt, s.content_hash AS contentHash,
                        s.blob, m.snapshot_digest AS blobDigest
                 FROM snapshots s JOIN members m USING (group_id, member_id)
                 WHERE s.group_id = ? AND m.revoked_at IS NULL ORDER BY s.member_id`, groupId),
          query(`SELECT member_id AS memberId, last_seen_at AS lastSeenAt, last_activity AS activity, scan_receipt AS scan, scan_received_at AS scanReceivedAt, sync_status AS status
                 FROM members WHERE group_id = ? AND revoked_at IS NULL ORDER BY created_at, member_id`, groupId),
        );
        const results = await withOwnerSchema(() => db.batch(statements));
        const requester = results[offset];
        if (!requester.results.length) return null;
        const { ownerMemberId, joinBlob } = requester.results[0];
        const presence = results[offset + 2].results;
        return {
          joinBlob,
          ownerMemberId: presence.some(m => m.memberId === ownerMemberId) ? ownerMemberId : undefined,
          snapshots: results[offset + 1].results,
          presence,
        };
      });
    },
  };
}
