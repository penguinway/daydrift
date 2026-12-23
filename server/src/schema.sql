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
-- 双方共享的纪念日、心愿和分类。按配对分区，id 为配对中较小的设备 ID。
-- epoch 在配对建立后首次同步时生成，解绑或注销时连同条目一起删除。
CREATE TABLE IF NOT EXISTS pairs (
  id TEXT PRIMARY KEY NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
  epoch TEXT NOT NULL,
  revision INTEGER NOT NULL
) STRICT;
-- data 为 NULL 表示已删除，保留墓碑以便离线的一端得知删除。
CREATE TABLE IF NOT EXISTS shared_items (
  pair TEXT NOT NULL REFERENCES pairs(id) ON DELETE CASCADE,
  kind TEXT NOT NULL,
  id TEXT NOT NULL,
  revision INTEGER NOT NULL,
  data TEXT,
  PRIMARY KEY (pair, kind, id)
) STRICT;
CREATE INDEX IF NOT EXISTS shared_revision ON shared_items(pair, revision);
-- 已写入的操作标识，用于忽略响应丢失后的重发。随配对一起删除。
CREATE TABLE IF NOT EXISTS shared_ops (
  pair TEXT NOT NULL REFERENCES pairs(id) ON DELETE CASCADE,
  op TEXT NOT NULL,
  PRIMARY KEY (pair, op)
) STRICT, WITHOUT ROWID;
