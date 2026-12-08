export function createD1Store(db) {
  const query = (sql, ...values) => db.prepare(sql).bind(...values);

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
      const { results } = await query(`
        SELECT m.member_id AS memberId, m.label, m.created_at AS createdAt, m.revoked_at AS revokedAt,
               s.updated_at AS lastSyncedAt
        FROM members m LEFT JOIN snapshots s USING (group_id, member_id)
        WHERE m.group_id = ? ORDER BY m.created_at, m.member_id
      `, groupId).all();
      return results;
    },
    async revokeMember(groupId, memberId, now) {
      const [updated] = await db.batch([
        query(`UPDATE members SET revoked_at = COALESCE(revoked_at, ?)
               WHERE group_id = ? AND member_id = ? RETURNING revoked_at`, now, groupId, memberId),
        query('DELETE FROM snapshots WHERE group_id = ? AND member_id = ?', groupId, memberId),
      ]);
      return updated.results[0]?.revoked_at ?? null;
    },
    async putSnapshot(groupId, memberId, { updatedAt, contentHash, blob }) {
      // Recheck activity in the write itself in case revocation happened during the upload.
      const result = await query(`
        INSERT INTO snapshots (group_id, member_id, updated_at, content_hash, blob)
        SELECT group_id, member_id, ?, ?, ? FROM members
        WHERE group_id = ? AND member_id = ? AND revoked_at IS NULL
        ON CONFLICT (group_id, member_id) DO UPDATE SET
          updated_at = excluded.updated_at, content_hash = excluded.content_hash, blob = excluded.blob
      `, updatedAt, contentHash, blob, groupId, memberId).run();
      return result.meta.changes === 1;
    },
    async listSnapshots(groupId, memberId) {
      const [requester, snapshots] = await db.batch([
        query('SELECT 1 FROM members WHERE group_id = ? AND member_id = ? AND revoked_at IS NULL', groupId, memberId),
        query(`SELECT s.member_id AS memberId, s.updated_at AS updatedAt, s.content_hash AS contentHash, s.blob
               FROM snapshots s JOIN members m USING (group_id, member_id)
               WHERE s.group_id = ? AND m.revoked_at IS NULL ORDER BY s.member_id`, groupId),
      ]);
      return requester.results.length ? snapshots.results : null;
    },
  };
}
