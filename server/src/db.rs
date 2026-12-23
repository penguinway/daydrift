use std::path::Path;

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use jiff::Timestamp;
use rand::{Rng, rngs::OsRng};
use rusqlite::{Connection, OptionalExtension, Row, TransactionBehavior, params};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::{ApiError, Result, protocol::SyncRequest};

/// 每个配对最多保存的共享条目数，含墓碑。
const MAX_ITEMS: i64 = 5000;
/// 每次同步最多返回的条目数，其余由 more 提示继续拉取。
const PAGE: usize = 200;

pub struct Store(Connection);

pub struct Device {
    pub id: String,
    pub partner: Option<String>,
}

impl Device {
    pub fn partner(&self) -> Result<&str> {
        self.partner.as_deref().ok_or(ApiError::FORBIDDEN)
    }
}

fn digest(value: &str) -> String {
    format!("{:x}", Sha256::digest(value))
}

/// 配对的分区键：两台设备中较小的 ID。
fn pair_key<'a>(a: &'a str, b: &'a str) -> &'a str {
    if a < b { a } else { b }
}

/// 依次为 kind、id、revision、data。
fn shared_item(row: &Row) -> rusqlite::Result<(String, String, i64, Option<String>)> {
    Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
}

fn set_partner(db: &Connection, id: &str, partner: Option<&str>) -> Result<()> {
    let changed = db.execute(
        "UPDATE devices SET partner_id = ?, code_hash = NULL, expires_at = NULL, snapshot = NULL
         WHERE id = ?",
        params![partner, id],
    )?;
    if changed != 1 {
        return Err(ApiError::FORBIDDEN);
    }
    Ok(())
}

impl Store {
    pub fn open(path: &Path) -> rusqlite::Result<Self> {
        let db = Connection::open(path)?;
        db.execute_batch(include_str!("schema.sql"))?;
        Ok(Self(db))
    }

    pub fn register(&self) -> Result<Value> {
        let id = Uuid::new_v4().to_string();
        let token = URL_SAFE_NO_PAD.encode(OsRng.r#gen::<[u8; 32]>());
        self.0.execute(
            "INSERT INTO devices(id, token_hash) VALUES (?, ?)",
            params![id, digest(&token)],
        )?;
        Ok(json!({"deviceId": id, "token": token}))
    }

    pub fn authenticate(&self, token: &str) -> Result<Device> {
        self.0
            .query_row(
                "SELECT id, partner_id FROM devices WHERE token_hash = ?",
                [digest(token)],
                |row| {
                    Ok(Device {
                        id: row.get(0)?,
                        partner: row.get(1)?,
                    })
                },
            )
            .optional()?
            .ok_or(ApiError::UNAUTHORIZED)
    }

    pub fn invite(&mut self, id: &str, now: Timestamp) -> Result<Value> {
        let tx = self
            .0
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute(
            "UPDATE devices SET code_hash = NULL, expires_at = NULL WHERE expires_at <= ?",
            [now.as_millisecond()],
        )?;
        let expires = now + jiff::SignedDuration::from_secs(300);
        for _ in 0..16 {
            let code = format!("{:06}", OsRng.gen_range(0..1_000_000));
            let hash = digest(&code);
            if tx
                .prepare_cached("SELECT 1 FROM devices WHERE code_hash = ?")?
                .exists([&hash])?
            {
                continue;
            }
            let changed = tx.execute(
                "UPDATE devices SET code_hash = ?, expires_at = ? WHERE id = ? AND partner_id IS NULL",
                params![hash, expires.as_millisecond(), id],
            )?;
            if changed != 1 {
                return Err(ApiError::FORBIDDEN);
            }
            tx.commit()?;
            return Ok(json!({"code": code, "expiresAt": format!("{expires:.3}")}));
        }
        eprintln!("无法分配未使用的邀请码");
        Err(ApiError::INTERNAL)
    }

    pub fn join(&mut self, id: &str, code: &str, now: Timestamp) -> Result<Value> {
        let tx = self
            .0
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let partner: String = tx.query_row(
            "SELECT id FROM devices WHERE code_hash = ? AND expires_at > ? AND id <> ?
             AND partner_id IS NULL AND EXISTS (SELECT 1 FROM devices WHERE id = ? AND partner_id IS NULL)",
            params![digest(code), now.as_millisecond(), id, id], |row| row.get(0)
        ).optional()?.ok_or(ApiError::FORBIDDEN)?;
        set_partner(&tx, id, Some(&partner))?;
        set_partner(&tx, &partner, Some(id))?;
        tx.execute("DELETE FROM pairs WHERE id = ?", [pair_key(id, &partner)])?;
        tx.commit()?;
        Ok(json!({"partnerId":partner}))
    }

    pub fn disconnect(&mut self, device: &Device, revoke: bool) -> Result<()> {
        let tx = self
            .0
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        if let Some(partner) = &device.partner {
            tx.execute(
                "DELETE FROM pairs WHERE id = ?",
                [pair_key(&device.id, partner)],
            )?;
            set_partner(&tx, &device.id, None)?;
            set_partner(&tx, partner, None)?;
        } else if !revoke {
            return Err(ApiError::FORBIDDEN);
        }
        if revoke {
            tx.execute("DELETE FROM devices WHERE id = ?", [&device.id])?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn snapshot(&self, id: &str) -> Result<Value> {
        let raw: Option<String> =
            self.0
                .query_row("SELECT snapshot FROM devices WHERE id = ?", [id], |row| {
                    row.get(0)
                })?;
        match raw {
            Some(raw) => serde_json::from_str(&raw).map_err(|_| {
                eprintln!("无法解析已存储的快照");
                ApiError::INTERNAL
            }),
            None => Ok(Value::Null),
        }
    }

    pub fn save(&self, device: &Device, mut data: Value, now: Timestamp) -> Result<Value> {
        // 与旧服务的 JSON 序列化一致，Flutter 按 int 读取这两个字段。
        for key in ["battery", "durationSeconds"] {
            if let Some(number) = data[key].as_f64() {
                data[key] = (number as u64).into();
            }
        }
        data["updatedAt"] = format!("{now:.3}").into();
        let changed = self.0.execute(
            "UPDATE devices SET snapshot = ? WHERE id = ? AND partner_id = ?",
            params![data.to_string(), device.id, device.partner()?],
        )?;
        if changed != 1 {
            return Err(ApiError::FORBIDDEN);
        }
        Ok(data)
    }

    /// 写入本端变更并返回 since 之后的全部变更（含本端刚写入的）。
    /// 第二个返回值为新的修订号，仅在确有写入时给出，用于通知对方拉取。
    pub fn sync(&mut self, device: &Device, request: SyncRequest) -> Result<(Value, Option<i64>)> {
        let partner = device.partner()?;
        let pair = pair_key(&device.id, partner);
        let tx = self
            .0
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let current = tx
            .query_row(
                "SELECT epoch, revision FROM pairs WHERE id = ?",
                [pair],
                |row| Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?)),
            )
            .optional()?;
        let (epoch, start) = match current {
            Some(current) => current,
            None => {
                let epoch = Uuid::new_v4().to_string();
                tx.execute(
                    "INSERT INTO pairs(id, epoch, revision) VALUES (?, ?, 0)",
                    params![pair, epoch],
                )?;
                (epoch, 0)
            }
        };
        if request.epoch.as_deref() != Some(epoch.as_str()) {
            // 客户端的同步进度属于旧配对或尚未开始，不能套用到当前数据上。
            tx.commit()?;
            return Ok((json!({"epoch":epoch,"reset":true}), None));
        }
        let mut revision = start;
        let mut count: i64 = tx.query_row(
            "SELECT COUNT(*) FROM shared_items WHERE pair = ?",
            [pair],
            |row| row.get(0),
        )?;
        let mut rejected = Vec::new();
        let mut skipped = Vec::new();
        for change in request.changes {
            if let Some(op) = &change.op {
                let applied = tx
                    .prepare_cached("SELECT 1 FROM shared_ops WHERE pair = ? AND op = ?")?
                    .exists(params![pair, op])?;
                // 上次已写入但响应丢失，对方可能又改过，不能再覆盖。
                if applied {
                    skipped.push((change.kind, change.id));
                    continue;
                }
            }
            let exists = tx
                .prepare_cached(
                    "SELECT 1 FROM shared_items WHERE pair = ? AND kind = ? AND id = ?",
                )?
                .exists(params![pair, change.kind, change.id])?;
            if change.if_absent {
                if exists {
                    skipped.push((change.kind, change.id));
                    continue;
                }
                // 本就没有，不必为一次有条件的删除留下墓碑。
                if change.data.is_none() {
                    continue;
                }
            }
            if !exists {
                if count >= MAX_ITEMS {
                    if request.partial {
                        rejected.push(json!({"kind":change.kind,"id":change.id}));
                        continue;
                    }
                    return Err(ApiError(
                        axum::http::StatusCode::INSUFFICIENT_STORAGE,
                        "storage_full",
                    ));
                }
                count += 1;
            }
            revision += 1;
            tx.prepare_cached(
                "INSERT OR REPLACE INTO shared_items(pair, kind, id, revision, data) VALUES (?, ?, ?, ?, ?)",
            )?
            .execute(params![pair, change.kind, change.id, revision, change.data])?;
            if let Some(op) = &change.op {
                tx.prepare_cached("INSERT INTO shared_ops(pair, op) VALUES (?, ?)")?
                    .execute(params![pair, op])?;
            }
        }
        if revision != start {
            tx.execute(
                "UPDATE pairs SET revision = ? WHERE id = ?",
                params![revision, pair],
            )?;
        }
        let mut rows = tx
            .prepare_cached(
                "SELECT kind, id, revision, data FROM shared_items
                 WHERE pair = ? AND revision > ? ORDER BY revision LIMIT ?",
            )?
            .query_map(
                params![pair, request.since, PAGE as i64 + 1],
                shared_item,
            )?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        let more = rows.len() > PAGE;
        rows.truncate(PAGE);
        let last = match rows.last() {
            Some(row) if more => row.2,
            _ => revision,
        };
        // 客户端可能早已拉取过这些条目，又因本机修改待发而没有采用。
        // 随本次响应再给一次当前版本，不影响分页进度。v2.1.0 客户端不需要。
        if !request.partial {
            skipped.clear();
        }
        for (kind, id) in skipped {
            let current = tx
                .prepare_cached(
                    "SELECT kind, id, revision, data FROM shared_items
                     WHERE pair = ? AND kind = ? AND id = ?",
                )?
                .query_row(params![pair, kind, id], shared_item)
                .optional()?;
            let Some(item) = current else { continue };
            // 修订号在一次配对内唯一，相同即已在本页中。
            if !rows.iter().any(|row| row.2 == item.2) {
                rows.push(item);
            }
        }
        let mut changes = Vec::with_capacity(rows.len());
        for (kind, id, _, data) in rows {
            let data = match data {
                Some(raw) => serde_json::from_str(&raw).map_err(|_| {
                    eprintln!("无法解析已存储的共享条目");
                    ApiError::INTERNAL
                })?,
                None => Value::Null,
            };
            changes.push(json!({"kind":kind,"id":id,"data":data}));
        }
        tx.commit()?;
        let mut result = json!({"epoch":epoch,"revision":last,"more":more,"changes":changes});
        if request.partial {
            result["rejected"] = Value::Array(rejected);
        }
        Ok((result, (revision != start).then_some(revision)))
    }
}
