CREATE TABLE IF NOT EXISTS groups (
    group_id TEXT PRIMARY KEY,
    account_hash TEXT NOT NULL,
    owner_member_id TEXT,
    created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS members (
    group_id TEXT NOT NULL,
    member_id TEXT NOT NULL,
    label TEXT NOT NULL DEFAULT '',
    token_hash TEXT NOT NULL UNIQUE,
    created_at INTEGER NOT NULL,
    revoked_at INTEGER,
    last_seen_at INTEGER,
    last_activity TEXT,
    scan_receipt TEXT,
    scan_received_at INTEGER,
    snapshot_digest TEXT,
    join_blob TEXT,
    sync_status TEXT,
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

CREATE INDEX IF NOT EXISTS idx_members_token ON members(token_hash);
