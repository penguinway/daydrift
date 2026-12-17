use std::path::Path;

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use jiff::Timestamp;
use rand::{Rng, rngs::OsRng};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::{ApiError, Result};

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
        tx.commit()?;
        Ok(json!({"partnerId":partner}))
    }

    pub fn disconnect(&mut self, device: &Device, revoke: bool) -> Result<()> {
        let tx = self
            .0
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        if let Some(partner) = &device.partner {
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
}
