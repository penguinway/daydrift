const { createHash, randomBytes, randomInt, randomUUID } = require('node:crypto');
const { DatabaseSync } = require('node:sqlite');

const digest = value => createHash('sha256').update(value).digest('hex');
const codeLifetime = 5 * 60 * 1000;

function openStore(filename, now = Date.now) {
  const db = new DatabaseSync(filename);
  db.exec(`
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
  `);

  // 一个设备只有一个伙伴和一个快照槽位。双方关系总在同一事务中修改。
  function transaction(operation) {
    db.exec('BEGIN IMMEDIATE');
    try {
      const result = operation();
      db.exec('COMMIT');
      return result;
    } catch (error) {
      db.exec('ROLLBACK');
      throw error;
    }
  }

  const lookup = db.prepare('SELECT id, partner_id AS partnerId FROM devices WHERE token_hash = ?');
  const setPartner = db.prepare(`
    UPDATE devices SET partner_id = ?, code_hash = NULL, expires_at = NULL, snapshot = NULL
    WHERE id = ?
  `);
  const read = db.prepare('SELECT snapshot FROM devices WHERE id = ?');
  const write = db.prepare('UPDATE devices SET snapshot = ? WHERE id = ? AND partner_id = ?');

  return {
    register() {
      const deviceId = randomUUID();
      const token = randomBytes(32).toString('base64url');
      db.prepare('INSERT INTO devices(id, token_hash) VALUES (?, ?)').run(deviceId, digest(token));
      return { deviceId, token };
    },

    authenticate(token) {
      return lookup.get(digest(token));
    },

    invite(id) {
      return transaction(() => {
        const current = now();
        db.prepare('UPDATE devices SET code_hash = NULL, expires_at = NULL WHERE expires_at <= ?')
          .run(current);
        const exists = db.prepare('SELECT 1 FROM devices WHERE code_hash = ?');
        const expiresAt = current + codeLifetime;
        for (let attempt = 0; attempt < 16; attempt++) {
          const code = String(randomInt(1000000)).padStart(6, '0');
          const hash = digest(code);
          if (exists.get(hash)) continue;
          const result = db.prepare(`
            UPDATE devices SET code_hash = ?, expires_at = ? WHERE id = ? AND partner_id IS NULL
          `).run(hash, expiresAt, id);
          return result.changes ? { code, expiresAt: new Date(expiresAt).toISOString() } : null;
        }
        throw new Error('invite pool exhausted');
      });
    },

    join(id, code) {
      return transaction(() => {
        const partner = db.prepare(`
          SELECT id FROM devices WHERE code_hash = ? AND expires_at > ? AND id <> ?
            AND partner_id IS NULL
            AND EXISTS (SELECT 1 FROM devices WHERE id = ? AND partner_id IS NULL)
        `).get(digest(code), now(), id, id);
        if (!partner) return null;
        setPartner.run(partner.id, id);
        setPartner.run(id, partner.id);
        return { partnerId: partner.id };
      });
    },

    disconnect(id, revoke) {
      return transaction(() => {
        const { partner_id: partnerId } = db.prepare('SELECT partner_id FROM devices WHERE id = ?').get(id);
        if (partnerId) {
          setPartner.run(null, id);
          setPartner.run(null, partnerId);
        }
        if (revoke) db.prepare('DELETE FROM devices WHERE id = ?').run(id);
        return partnerId;
      });
    },

    snapshot(id) {
      return JSON.parse(read.get(id).snapshot);
    },

    save({ id, partnerId }, data) {
      const snapshot = { ...data, updatedAt: new Date(now()).toISOString() };
      return write.run(JSON.stringify(snapshot), id, partnerId).changes ? snapshot : null;
    },

    close() {
      db.close();
    },
  };
}

module.exports = { openStore };
