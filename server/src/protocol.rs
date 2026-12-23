use jiff::Timestamp;
use serde_json::Value;

pub const MAX_PAYLOAD: usize = 8 * 1024;
/// POST /api/sync 的请求体上限，首次同步需要一次上传较多条目。
pub const MAX_SYNC_PAYLOAD: usize = 64 * 1024;
/// 单个共享条目序列化后的上限。
const MAX_ITEM: usize = 8 * 1024;
const MAX_CHANGES: usize = 100;

pub fn bearer(header: &str) -> Option<&str> {
    let (scheme, token) = header.split_once(' ')?;
    (scheme.eq_ignore_ascii_case("bearer")
        && token.len() == 43
        && token
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-')))
    .then_some(token)
}

fn text(value: &Value, max: usize) -> bool {
    value
        .as_str()
        .is_some_and(|s| s.encode_utf16().count() <= max && !s.bytes().any(|b| b < 32))
}

fn range(value: &Value, min: f64, max: f64) -> bool {
    value.as_f64().is_some_and(|n| (min..=max).contains(&n))
}

fn utc_time(value: &Value) -> bool {
    value.as_str().is_some_and(|s| {
        s.as_bytes().get(10) == Some(&b'T')
            && (s.ends_with('Z') || s.ends_with("+00:00"))
            && s.parse::<Timestamp>().is_ok()
    })
}

fn valid_trip(value: &Value) -> bool {
    let Some(fields) = value.as_object() else {
        return false;
    };
    // 七个键都必须出现，即使剩余距离或结束时间为 null。
    fields.len() == 7
        && fields.iter().all(|(key, value)| match key.as_str() {
            "id" => text(value, 64) && value != "",
            "status" => matches!(value.as_str(), Some("active" | "arrived" | "cancelled")),
            "destination" => text(value, 80),
            "startedAt" | "etaAt" => utc_time(value),
            "remainingMeters" => value.is_null() || value.is_u64(),
            "endedAt" => value.is_null() || utc_time(value),
            _ => false,
        })
}

pub fn valid_presence(data: &Value) -> bool {
    let Some(fields) = data.as_object() else {
        return false;
    };
    if fields.is_empty()
        || data["latitude"].is_null() != data["longitude"].is_null()
        || (!data["accuracy"].is_null() && data["latitude"].is_null())
    {
        return false;
    }
    fields.iter().all(|(key, value)| {
        if data["paused"] == true && key != "paused" && !value.is_null() {
            return false;
        }
        let valid = match key.as_str() {
            "latitude" => range(value, -90., 90.),
            "longitude" => range(value, -180., 180.),
            "accuracy" => range(value, 0., 40_075_000.),
            "place" => text(value, 80),
            "trip" => valid_trip(value),
            "packageName" => text(value, 255),
            "appName" => text(value, 100),
            "durationSeconds" | "battery" => {
                let max = if key == "battery" {
                    100.
                } else {
                    9_007_199_254_740_991.
                };
                range(value, 0., max) && value.as_f64().is_some_and(|n| n.fract() == 0.)
            }
            "screenOn" | "locked" | "charging" | "silent" | "headphones" | "paused" => {
                value.is_boolean()
            }
            _ => return false,
        };
        valid || value.is_null()
    })
}

pub struct SyncChange {
    pub kind: &'static str,
    pub id: String,
    /// 序列化后的 JSON 对象，None 表示删除。
    pub data: Option<String>,
    /// 仅在服务端尚无该条目（含墓碑）时写入。
    pub if_absent: bool,
    /// 客户端为每次修改生成的标识，同一标识只写入一次。
    pub op: Option<String>,
}

pub struct SyncRequest {
    pub epoch: Option<String>,
    pub since: i64,
    pub changes: Vec<SyncChange>,
    /// 协议 2：容量不足时只拒绝新增条目，并在响应中列出；没有写入的条目返回当前版本。
    /// v2.1.0 客户端不认识该列表，仍须整批拒绝，否则会误以为已写入。
    pub partial: bool,
}

fn sync_change(value: &Value) -> Option<SyncChange> {
    let fields = value.as_object()?;
    if !fields.keys().all(|key| {
        matches!(
            key.as_str(),
            "kind" | "id" | "data" | "ifAbsent" | "op"
        )
    }) {
        return None;
    }
    let kind = match fields.get("kind")?.as_str()? {
        "event" => "event",
        "wish" => "wish",
        "category" => "category",
        _ => return None,
    };
    let id = fields.get("id")?;
    if !text(id, 64) || id == "" {
        return None;
    }
    // 只有显式的 null 才是删除，缺失视为格式错误。
    let data = match fields.get("data")? {
        Value::Null => None,
        object @ Value::Object(_) => {
            let raw = object.to_string();
            if raw.len() > MAX_ITEM {
                return None;
            }
            Some(raw)
        }
        _ => return None,
    };
    let if_absent = match fields.get("ifAbsent") {
        None => false,
        Some(flag) => flag.as_bool()?,
    };
    let op = match fields.get("op") {
        None => None,
        Some(value) if text(value, 64) && value != "" => Some(value.as_str()?.to_owned()),
        Some(_) => return None,
    };
    Some(SyncChange {
        kind,
        id: id.as_str()?.to_owned(),
        data,
        if_absent,
        op,
    })
}

pub fn parse_sync(data: &Value) -> Option<SyncRequest> {
    let fields = data.as_object()?;
    if !fields.keys().all(|key| {
        matches!(
            key.as_str(),
            "protocol" | "epoch" | "since" | "changes"
        )
    }) {
        return None;
    }
    let partial = match fields.get("protocol") {
        None => false,
        Some(version) if version.as_u64() == Some(2) => true,
        Some(_) => return None,
    };
    let epoch = match fields.get("epoch") {
        None | Some(Value::Null) => None,
        Some(value) if text(value, 64) => Some(value.as_str()?.to_owned()),
        Some(_) => return None,
    };
    let since = match fields.get("since") {
        None => 0,
        Some(value) => i64::try_from(value.as_u64()?).ok()?,
    };
    let changes = match fields.get("changes") {
        None => Vec::new(),
        Some(list) => {
            let list = list.as_array()?;
            if list.len() > MAX_CHANGES {
                return None;
            }
            list.iter().map(sync_change).collect::<Option<_>>()?
        }
    };
    Some(SyncRequest {
        epoch,
        since,
        changes,
        partial,
    })
}

pub enum Incoming {
    Presence(Value),
    Viewing(bool),
    Relay(Value),
}

pub fn parse_message(raw: &str) -> Option<Incoming> {
    let mut message: Value = serde_json::from_str(raw).ok()?;
    if message.as_object()?.len() != 2 {
        return None;
    }
    let data = &message["data"];
    let single = data.as_object()?.len() == 1;
    match message["type"].as_str()? {
        "presence_update" if valid_presence(data) => {
            Some(Incoming::Presence(message["data"].take()))
        }
        "viewer_active" if single => Some(Incoming::Viewing(data["active"].as_bool()?)),
        "mood" if single && text(&data["text"], 80) => Some(Incoming::Relay(message)),
        "nudge" if single && matches!(data["kind"].as_str(), Some("heartbeat" | "poke")) => {
            Some(Incoming::Relay(message))
        }
        _ => None,
    }
}
