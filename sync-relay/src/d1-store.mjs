const PRESENCE_WRITE_INTERVAL_MS = 120000;

export function createD1Store(db) {
  const query = (sql, ...values) => db.prepare(sql).bind(...values);
  let presenceMigrated = false;
  let migrationPromise = null;

  async function ensurePresenceColumns(error) {
    const text = `${error?.message ?? error ?? ''} ${error?.cause?.message ?? ''}`;
    if (presenceMigrated || !/no such column:\s*(?:m\.)?(?:last_seen_at|last_activity)\b/i.test(text)) {
      throw error;
    }
    if (!migrationPromise) {
      migrationPromise = (async () => {
        for (const column of ['last_seen_at INTEGER', 'last_activity TEXT']) {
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
      await db.batch([
        query('INSERT INTO groups (group_id, account_hash, created_at) VALUES (?, ?, ?)', groupId, accountHash, createdAt),
        query(`INSERT INTO members (group_id, member_id, label, token_hash, created_at)
               VALUES (?, ?, ?, ?, ?)`, groupId, memberId, label, tokenHash, createdAt),
      ]);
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
                 s.updated_at AS lastSyncedAt, m.last_seen_at AS lastSeenAt, m.last_activity AS activity
          FROM members m LEFT JOIN snapshots s USING (group_id, member_id)
          WHERE m.group_id = ? ORDER BY m.created_at, m.member_id
        `, groupId).all();
        return results;
      });
    },
    async revokeMember(groupId, memberId, now) {
      const [updated] = await db.batch([
        query(`UPDATE members SET revoked_at = COALESCE(revoked_at, ?)
               WHERE group_id = ? AND member_id = ? RETURNING revoked_at`, now, groupId, memberId),
        query('DELETE FROM snapshots WHERE group_id = ? AND member_id = ?', groupId, memberId),
      ]);
      return updated.results[0]?.revoked_at ?? null;
    },
    async putSnapshot(groupId, memberId, { updatedAt, contentHash, blob, activity = null }) {
      return withPresenceSchema(async () => {
        // Recheck activity in the write itself in case revocation happened during the upload.
        const [result] = await db.batch([
          query(`
            INSERT INTO snapshots (group_id, member_id, updated_at, content_hash, blob)
            SELECT group_id, member_id, ?, ?, ? FROM members
            WHERE group_id = ? AND member_id = ? AND revoked_at IS NULL
            ON CONFLICT (group_id, member_id) DO UPDATE SET
              updated_at = excluded.updated_at, content_hash = excluded.content_hash, blob = excluded.blob
          `, updatedAt, contentHash, blob, groupId, memberId),
          query(`
            UPDATE members
            SET last_seen_at = ?, last_activity = COALESCE(?, last_activity)
            WHERE group_id = ? AND member_id = ? AND revoked_at IS NULL
          `, updatedAt, activity, groupId, memberId),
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
          statements.push(query(`
            UPDATE members
            SET last_seen_at = ?, last_activity = COALESCE(?, last_activity)
            WHERE group_id = ? AND member_id = ? AND revoked_at IS NULL
              AND (last_seen_at IS NULL OR last_seen_at <= ? OR (? IS NOT NULL AND COALESCE(last_activity, '') != ?))
          `, now, activity, groupId, memberId, now - PRESENCE_WRITE_INTERVAL_MS, activity, activity));
        }
        statements.push(
          query('SELECT 1 FROM members WHERE group_id = ? AND member_id = ? AND revoked_at IS NULL', groupId, memberId),
          query(`SELECT s.member_id AS memberId, s.updated_at AS updatedAt, s.content_hash AS contentHash, s.blob
                 FROM snapshots s JOIN members m USING (group_id, member_id)
                 WHERE s.group_id = ? AND m.revoked_at IS NULL ORDER BY s.member_id`, groupId),
          query(`SELECT member_id AS memberId, last_seen_at AS lastSeenAt, last_activity AS activity
                 FROM members WHERE group_id = ? AND revoked_at IS NULL ORDER BY created_at, member_id`, groupId),
        );
        const results = await db.batch(statements);
        const offset = presenceTouch && Number.isFinite(presenceTouch.now) ? 1 : 0;
        const requester = results[offset];
        if (!requester.results.length) return null;
        return {
          snapshots: results[offset + 1].results,
          presence: results[offset + 2].results,
        };
      });
    },
  };
}
