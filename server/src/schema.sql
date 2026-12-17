PRAGMA foreign_keys = ON;
PRAGMA secure_delete = ON;
PRAGMA journal_mode = DELETE;
CREATE TABLE IF NOT EXISTS devices (
  id TEXT PRIMARY KEY NOT NULL,
  token_hash TEXT UNIQUE NOT NULL,
  partner_id TEXT UNIQUE REFERENCES devices(id) CHECK (partner_id <> id),
  code_hash TEXT UNIQUE,
  expires_at INTEGER,
  snapshot TEXT,
  CHECK ((code_hash IS NULL) = (expires_at IS NULL)),
  CHECK (partner_id IS NULL OR code_hash IS NULL),
  CHECK (partner_id IS NOT NULL OR snapshot IS NULL)
) STRICT;
CREATE INDEX IF NOT EXISTS invite_expiry ON devices(expires_at) WHERE expires_at IS NOT NULL;
