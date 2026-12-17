use jiff::Timestamp;
use serde_json::Value;

pub const MAX_PAYLOAD: usize = 8 * 1024;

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
