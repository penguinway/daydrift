use std::{
    collections::HashMap,
    net::{IpAddr, SocketAddr},
};

use axum::{
    Json,
    body::to_bytes,
    extract::{ConnectInfo, FromRequestParts, Request, State, WebSocketUpgrade},
    http::{HeaderMap, HeaderValue, Method, StatusCode, header},
    response::{IntoResponse, Response},
};
use serde_json::{Value, json};

use crate::{
    ApiError, App, Result, Service,
    protocol::{MAX_PAYLOAD, MAX_SYNC_PAYLOAD, bearer, parse_sync, valid_presence},
    ws,
};

#[derive(Default)]
pub struct Limits {
    buckets: HashMap<(IpAddr, &'static str), (i64, u32)>,
    cleanup_at: i64,
}

impl Limits {
    fn check(&mut self, ip: IpAddr, action: &'static str, max: u32, now: i64) -> Result<()> {
        if now >= self.cleanup_at {
            self.buckets.retain(|_, (until, _)| *until > now);
            self.cleanup_at = now + 60_000;
        }
        let bucket = self.buckets.entry((ip, action)).or_default();
        if bucket.0 <= now {
            *bucket = (now + 60_000, 0);
        }
        if bucket.1 >= max {
            return Err(ApiError(StatusCode::TOO_MANY_REQUESTS, "rate_limited"));
        }
        bucket.1 += 1;
        Ok(())
    }
}

pub async fn handle(
    State(app): State<App>,
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    req: Request,
) -> Response {
    let mut response = dispatch(app, addr.ip(), req).await.into_response();
    response
        .headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}

fn token(headers: &HeaderMap) -> Result<String> {
    headers
        .get(header::AUTHORIZATION)
        .and_then(|h| h.to_str().ok())
        .and_then(bearer)
        .map(str::to_owned)
        .ok_or(ApiError::UNAUTHORIZED)
}

async fn dispatch(app: App, ip: IpAddr, req: Request) -> Result<Response> {
    let (mut parts, body) = req.into_parts();
    let path = parts.uri.to_string();
    if parts.headers.contains_key(header::UPGRADE) {
        if path != "/ws" {
            return Err(ApiError::bad("invalid_path"));
        }
        let token = token(&parts.headers)?;
        let upgrade = WebSocketUpgrade::from_request_parts(&mut parts, &())
            .await
            .map_err(|_| ApiError::bad("invalid_request"))?;
        return ws::upgrade(app, token, upgrade).await;
    }
    let register = parts.method == Method::POST && path == "/api/devices";
    let auth = if register {
        None
    } else {
        Some(token(&parts.headers)?)
    };
    if !path.starts_with('/')
        || !path[1..]
            .split('/')
            .all(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_lowercase()))
    {
        return Err(ApiError::bad("invalid_path"));
    }
    let headers = &parts.headers;
    let has_body = headers.contains_key(header::TRANSFER_ENCODING)
        || headers
            .get(header::CONTENT_LENGTH)
            .is_some_and(|v| v != "0");
    if has_body {
        let mime = headers
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.split(';').next())
            .unwrap_or_default()
            .trim();
        if !mime.eq_ignore_ascii_case("application/json") {
            return Err(ApiError::bad("expected_json"));
        }
        if headers
            .get(header::CONTENT_ENCODING)
            .is_some_and(|v| v != "identity")
        {
            return Err(ApiError(
                StatusCode::UNSUPPORTED_MEDIA_TYPE,
                "invalid_request",
            ));
        }
    }
    let limit = if path == "/api/sync" {
        MAX_SYNC_PAYLOAD
    } else {
        MAX_PAYLOAD
    };
    let bytes = to_bytes(body, limit)
        .await
        .map_err(|_| ApiError(StatusCode::PAYLOAD_TOO_LARGE, "invalid_request"))?;
    let data = if bytes.is_empty() {
        json!({})
    } else {
        let value: Value =
            serde_json::from_slice(&bytes).map_err(|_| ApiError::bad("invalid_request"))?;
        if !value.is_object() && !value.is_array() {
            return Err(ApiError::bad("invalid_request"));
        }
        value
    };
    // 读完请求体才查询配对关系，慢请求不能持有过期的设备状态。
    let result = app
        .call(move |service| service.request(ip, auth, parts.method, &path, data))
        .await?;
    let status = if register {
        StatusCode::CREATED
    } else {
        StatusCode::OK
    };
    Ok((status, Json(result)).into_response())
}

impl Service {
    fn request(
        &mut self,
        ip: IpAddr,
        auth: Option<String>,
        method: Method,
        path: &str,
        data: Value,
    ) -> Result<Value> {
        let now = (self.now)();
        let device = auth.map(|s| self.db.authenticate(&s)).transpose()?;
        if path.starts_with("/api/admin/") {
            return Err(ApiError::FORBIDDEN);
        }
        let accepts_data = method == Method::POST
            && matches!(path, "/api/pair/join" | "/api/presence" | "/api/sync");
        if !accepts_data && data != json!({}) {
            return Err(ApiError::bad("unexpected_body"));
        }
        let Some(device) = device else {
            self.limits
                .check(ip, "register", 20, now.as_millisecond())?;
            return self.db.register();
        };
        match (method, path) {
            (Method::GET, "/api/pair") => Ok(json!({"partnerId":device.partner})),
            (Method::POST, "/api/pair/code" | "/api/pair/join") if device.partner.is_some() => {
                Err(ApiError::FORBIDDEN)
            }
            (Method::POST, "/api/pair/code") => {
                self.limits.check(ip, "invite", 10, now.as_millisecond())?;
                self.db.invite(&device.id, now)
            }
            (Method::POST, "/api/pair/join") => {
                if data
                    .as_object()
                    .is_some_and(|obj| obj.keys().any(|key| key != "code"))
                {
                    return Err(ApiError::FORBIDDEN);
                }
                let code = data["code"]
                    .as_str()
                    .filter(|s| s.len() == 6 && s.bytes().all(|b| b.is_ascii_digit()))
                    .ok_or(ApiError::bad("invalid_code"))?;
                self.limits.check(ip, "join", 10, now.as_millisecond())?;
                self.db.join(&device.id, code, now)
            }
            (Method::DELETE, "/api/pair" | "/api/device") => {
                self.db.disconnect(&device, path == "/api/device")?;
                self.clients.detach(&device.id);
                if let Some(partner) = device.partner {
                    self.clients.detach(&partner);
                }
                Ok(json!({"ok":true}))
            }
            (Method::GET, "/api/presence") => {
                Ok(json!({"data":self.db.snapshot(device.partner()?)?}))
            }
            (Method::POST, "/api/presence") => {
                device.partner()?;
                if !valid_presence(&data) {
                    return Err(ApiError::bad("invalid_presence"));
                }
                self.publish(&device, data)?;
                Ok(json!({"ok":true}))
            }
            (Method::POST, "/api/sync") => {
                device.partner()?;
                let request = parse_sync(&data).ok_or(ApiError::bad("invalid_sync"))?;
                let (result, revision) = self.db.sync(&device, request)?;
                if let Some(revision) = revision {
                    self.clients.notify(
                        device.partner()?,
                        json!({"type":"sync","data":{"revision":revision}}),
                    );
                }
                Ok(result)
            }
            _ => Err(ApiError(StatusCode::NOT_FOUND, "not_found")),
        }
    }
}
