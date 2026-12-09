-- Upgrade an existing v1 D1 database to support piggybacked device presence.
ALTER TABLE members ADD COLUMN last_seen_at INTEGER;
ALTER TABLE members ADD COLUMN last_activity TEXT;
