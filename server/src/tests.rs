use super::*;
use std::sync::{
    Arc,
    atomic::{AtomicI64, Ordering},
};

use futures_util::{SinkExt, StreamExt};
use reqwest::Client;
use tempfile::TempDir;
use tokio::{net::TcpStream, task::JoinHandle, time::timeout};
use tokio_tungstenite::{
    MaybeTlsStream, WebSocketStream, connect_async,
    tungstenite::{Error, Message, client::IntoClientRequest},
};

type Socket = WebSocketStream<MaybeTlsStream<TcpStream>>;
const WAIT: Duration = Duration::from_secs(4);
const START: i64 = 1_700_000_000_123;

struct Server {
    dir: TempDir,
    clock: Arc<AtomicI64>,
    addr: SocketAddr,
    http: Client,
    task: JoinHandle<()>,
}

impl Drop for Server {
    fn drop(&mut self) {
        self.task.abort();
    }
}

impl Server {
    async fn new() -> Self {
        Self::start(
            tempfile::tempdir().unwrap(),
            Arc::new(AtomicI64::new(START)),
            Duration::from_secs(30),
        )
        .await
    }

    async fn start(dir: TempDir, clock: Arc<AtomicI64>, heartbeat: Duration) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let store = Store::open(&dir.path().join("test.sqlite")).unwrap();
        let time = clock.clone();
        let app = App::router(
            store,
            move || Timestamp::from_millisecond(time.load(Ordering::SeqCst)).unwrap(),
            heartbeat,
        );
        let task = tokio::spawn(async move {
            axum::serve(
                listener,
                app.into_make_service_with_connect_info::<SocketAddr>(),
            )
            .await
            .unwrap();
        });
        Self {
            dir,
            clock,
            addr,
            http: Client::builder().no_proxy().timeout(WAIT).build().unwrap(),
            task,
        }
    }

    async fn restart(&mut self) {
        self.task.abort();
        assert!((&mut self.task).await.unwrap_err().is_cancelled());
        let dir = std::mem::replace(&mut self.dir, tempfile::tempdir().unwrap());
        *self = Self::start(dir, self.clock.clone(), Duration::from_secs(30)).await;
    }

    async fn request(&self, method: &str, route: &str, token: &str, body: Value) -> (u16, Value) {
        let mut req = self.http.request(
            method.parse().unwrap(),
            format!("http://{}/api/{route}", self.addr),
        );
        if !token.is_empty() {
            req = req.bearer_auth(token);
        }
        req = match body {
            Value::Null => req,
            Value::String(raw) => req.header("content-type", "application/json").body(raw),
            _ => req.json(&body),
        };
        let res = req.send().await.unwrap();
        assert_eq!(res.headers()["cache-control"], "no-store");
        (res.status().as_u16(), res.json().await.unwrap())
    }

    async fn api(&self, method: &str, route: &str, token: &str, body: Value, status: u16) -> Value {
        let (actual, result) = self.request(method, route, token, body).await;
        assert_eq!(actual, status, "{method} {route}");
        if status >= 400 {
            assert!(result["error"].is_string());
        }
        result
    }

    async fn register(&self) -> String {
        let result = self.api("POST", "devices", "", Value::Null, 201).await;
        let token = result["token"].as_str().unwrap();
        assert_eq!(token.len(), 43);
        token.to_owned()
    }

    async fn invite(&self, token: &str) -> Value {
        self.api("POST", "pair/code", token, json!({}), 200).await
    }

    async fn join(&self, token: &str, code: &Value, status: u16) -> Value {
        self.api("POST", "pair/join", token, json!({"code":code}), status)
            .await
    }

    async fn pair(&self, a: &str, b: &str) {
        self.join(b, &self.invite(a).await["code"], 200).await;
        assert!(self.api("GET", "pair", a, Value::Null, 200).await["partnerId"].is_string());
    }

    async fn presence(&self, token: &str) -> Value {
        self.api("GET", "presence", token, Value::Null, 200).await["data"].take()
    }

    async fn connect(&self, token: &str, path: &str) -> std::result::Result<Socket, u16> {
        let mut req = format!("ws://{}{path}", self.addr)
            .into_client_request()
            .unwrap();
        if !token.is_empty() {
            req.headers_mut()
                .insert("authorization", format!("Bearer {token}").parse().unwrap());
        }
        match timeout(WAIT, connect_async(req)).await.unwrap() {
            Ok((ws, _)) => Ok(ws),
            Err(Error::Http(res)) => Err(res.status().as_u16()),
            Err(_) => panic!("WebSocket 握手失败"),
        }
    }

    async fn ws(&self, token: &str) -> Socket {
        self.connect(token, "/ws").await.unwrap()
    }
}

async fn send(ws: &mut Socket, data: Value) {
    ws.send(Message::text(data.to_string())).await.unwrap();
}

async fn read(ws: &mut Socket) -> Message {
    timeout(WAIT, async {
        loop {
            match ws.next().await.unwrap().unwrap() {
                Message::Ping(_) => ws.flush().await.unwrap(),
                message => return message,
            }
        }
    })
    .await
    .unwrap()
}

async fn receive(ws: &mut Socket) -> Value {
    serde_json::from_str(read(ws).await.to_text().unwrap()).unwrap()
}

async fn closed(ws: &mut Socket, expected: u16) {
    let Message::Close(Some(frame)) = read(ws).await else {
        panic!("未收到关闭帧")
    };
    assert_eq!(u16::from(frame.code), expected);
}

#[tokio::test]
async fn requires_registered_and_paired_devices() {
    let s = Server::new().await;
    for token in ["", &"x".repeat(43), "invalid"] {
        s.api("GET", "presence", token, Value::Null, 401).await;
        s.join(token, &json!("012345"), 401).await;
        assert_eq!(s.connect(token, "/ws").await.unwrap_err(), 401);
    }
    let a = s.register().await;
    s.api("POST", "admin/pair", &a, json!({}), 403).await;
    s.api(
        "POST",
        "pair/join",
        &a,
        json!({"code":"000001","deviceId":"b"}),
        403,
    )
    .await;
    s.api("DELETE", "pair", &a, Value::Null, 403).await;
    s.api("GET", "presence", &a, Value::Null, 403).await;
    s.api("POST", "presence", &a, json!({"battery":90}), 403)
        .await;
    assert_eq!(s.connect(&a, "/ws").await.unwrap_err(), 403);
}

#[tokio::test]
async fn concurrent_join_has_one_winner() {
    let s = Server::new().await;
    let a = s.register().await;
    let b = s.register().await;
    let c = s.register().await;
    let body = s.invite(&a).await;
    let code = json!({"code":body["code"]});
    let (left, right) = tokio::join!(
        s.request("POST", "pair/join", &b, code.clone()),
        s.request("POST", "pair/join", &c, code)
    );
    let loser = match (left.0, right.0) {
        (200, 403) => &c,
        (403, 200) => &b,
        _ => panic!("邀请码没有恰好兑换一次"),
    };
    assert_eq!(
        s.api("GET", "pair", loser, Value::Null, 200).await,
        json!({"partnerId":null})
    );
    s.api("GET", "presence", loser, Value::Null, 403).await;
}

#[tokio::test]
async fn invites_expire_replace_and_consume_both_codes() {
    let mut s = Server::new().await;
    let a = s.register().await;
    let b = s.register().await;
    let c = s.register().await;
    let first = s.invite(&a).await;
    assert_eq!(first["expiresAt"], "2023-11-14T22:18:20.123Z");
    s.join(&a, &first["code"], 403).await;
    s.clock.fetch_add(300_000, Ordering::SeqCst);
    s.join(&b, &first["code"], 403).await;
    let second = s.invite(&a).await;
    let third = s.invite(&a).await;
    s.join(&b, &second["code"], 403).await;
    s.join(&b, &json!(123456), 400).await;
    let other = s.invite(&b).await;
    s.restart().await;
    s.join(&b, &third["code"], 200).await;
    s.api("POST", "pair/code", &a, Value::Null, 403).await;
    s.api("DELETE", "pair", &b, Value::Null, 200).await;
    for code in [&third["code"], &other["code"]] {
        s.join(&c, code, 403).await;
    }
}

#[tokio::test]
async fn limits_are_per_source_and_action() {
    let s = Server::new().await;
    let a = s.register().await;
    let code = json!("999999");
    for _ in 0..10 {
        s.join(&a, &code, 403).await;
    }
    let b = s.register().await;
    s.join(&b, &code, 429).await;
    for _ in 0..10 {
        s.invite(&b).await;
    }
    s.api("POST", "pair/code", &a, Value::Null, 429).await;
    for _ in 2..20 {
        s.register().await;
    }
    s.api("POST", "devices", "", json!({}), 429).await;
    s.clock.fetch_add(60_000, Ordering::SeqCst);
    s.join(&b, &code, 403).await;
}

#[tokio::test]
async fn restart_preserves_only_latest_snapshot_and_hashed_tokens() {
    let mut s = Server::new().await;
    let a = s.register().await;
    let b = s.register().await;
    s.pair(&a, &b).await;
    assert!(s.presence(&b).await.is_null());
    s.api(
        "POST",
        "presence",
        &a,
        json!({"latitude":31.2,"longitude":121.5,"appName":"old_place_marker"}),
        200,
    )
    .await;
    s.api(
        "POST",
        "presence",
        &a,
        json!({"battery":67.0,"durationSeconds":30.0,"screenOn":false}),
        200,
    )
    .await;
    let data = json!({"battery":67,"durationSeconds":30,"screenOn":false,"updatedAt":"2023-11-14T22:13:20.123Z"});
    assert_eq!(s.presence(&b).await, data);
    assert!(s.presence(&a).await.is_null());
    s.restart().await;
    assert_eq!(s.presence(&b).await, data);
    let bytes = std::fs::read(s.dir.path().join("test.sqlite")).unwrap();
    for secret in [a.as_str(), b.as_str(), "old_place_marker"] {
        assert!(
            !bytes
                .windows(secret.len())
                .any(|part| part == secret.as_bytes())
        );
    }
    let mut peer = s.ws(&b).await;
    assert_eq!(
        receive(&mut peer).await,
        json!({"type":"presence_update","data":data})
    );
    s.api("POST", "presence", &a, json!({"paused":true}), 200)
        .await;
    let paused = receive(&mut peer).await;
    assert_eq!(paused["data"], s.presence(&b).await);
    assert_eq!(
        paused["data"],
        json!({"paused":true,"updatedAt":"2023-11-14T22:13:20.123Z"})
    );
}

fn active_trip() -> Value {
    json!({
        "id":"t1", "status":"active", "destination":"家",
        "startedAt":"2023-11-14T22:00:00.123456Z", "etaAt":"2023-11-14T22:30:00Z",
        "remainingMeters":1200, "endedAt":null
    })
}

#[test]
fn trip_requires_exact_fields_and_valid_values() {
    use protocol::valid_presence;

    let mut trip = active_trip();
    trip["id"] = json!("a".repeat(64));
    trip["destination"] = json!("🌙".repeat(40));
    trip["remainingMeters"] = Value::Null;
    trip["status"] = json!("cancelled");
    trip["endedAt"] = json!("2023-11-14T22:10:00+00:00");
    assert!(valid_presence(&json!({"trip":trip})));
    assert!(valid_presence(&json!({"paused":true,"trip":null})));
    for key in trip.as_object().unwrap().keys() {
        let mut missing = trip.clone();
        missing.as_object_mut().unwrap().remove(key);
        assert!(!valid_presence(&json!({"trip":missing})), "{key}");
    }
    for (key, value) in [
        ("id", json!("")),
        ("id", json!("a".repeat(65))),
        ("id", json!(1)),
        ("status", json!("timeout")),
        ("status", Value::Null),
        ("destination", json!("🌙".repeat(41))),
        ("destination", json!({"latitude":31.2})),
        ("startedAt", json!("2023-02-29T22:00:00Z")),
        ("startedAt", json!(1234)),
        ("etaAt", json!("2023-11-14T22:30:00")),
        ("etaAt", json!("2023-11-14T22:30:00+08:00")),
        ("endedAt", json!("invalidZ")),
        ("remainingMeters", json!(-1)),
        ("remainingMeters", json!(1.0)),
        ("remainingMeters", json!(0.5)),
        ("remainingMeters", json!("1200")),
        ("remainingMeters", json!(true)),
        ("longitude", Value::Null),
        ("extra", json!(1)),
    ] {
        let mut invalid = trip.clone();
        invalid[key] = value;
        assert!(!valid_presence(&json!({"trip":invalid})), "{key}");
    }
    let mut unknown = trip.clone();
    unknown.as_object_mut().unwrap().remove("endedAt");
    unknown["coordinates"] = json!([31.2, 121.5]);
    assert!(!valid_presence(&json!({"trip":unknown})));
}

#[tokio::test]
async fn trip_is_shared_by_http_and_ws_and_replaced_on_next_snapshot() {
    let mut s = Server::new().await;
    let a = s.register().await;
    let b = s.register().await;
    s.pair(&a, &b).await;
    let mut trip = active_trip();
    s.api("POST", "presence", &a, json!({"trip":trip}), 200)
        .await;
    s.restart().await;
    let snapshot = s.presence(&b).await;
    assert_eq!(snapshot["trip"], trip);
    let mut sender = s.ws(&a).await;
    let mut peer = s.ws(&b).await;
    assert_eq!(receive(&mut peer).await["data"], snapshot);

    let mut with_coords = trip.clone();
    with_coords["latitude"] = json!(31.2);
    for data in [
        json!({"trip":false}),
        json!({"trip":with_coords}),
        json!({"paused":true,"trip":trip}),
    ] {
        s.api("POST", "presence", &a, data.clone(), 400).await;
        send(&mut sender, json!({"type":"presence_update","data":data})).await;
        assert_eq!(receive(&mut sender).await["error"], "invalid_message");
    }
    assert_eq!(s.presence(&b).await, snapshot);
    trip["status"] = json!("arrived");
    trip["remainingMeters"] = json!(0);
    trip["endedAt"] = json!("2023-11-14T22:13:00Z");
    send(
        &mut sender,
        json!({"type":"presence_update","data":{"trip":trip}}),
    )
    .await;
    assert_eq!(receive(&mut peer).await["data"]["trip"], trip);
    assert_eq!(s.presence(&b).await["trip"], trip);
    s.api("POST", "presence", &a, json!({"trip":null}), 200)
        .await;
    assert_eq!(
        receive(&mut peer).await["data"].get("trip"),
        Some(&Value::Null)
    );
    s.api("POST", "presence", &a, json!({"trip":trip}), 200)
        .await;
    s.api("POST", "presence", &a, json!({"battery":90}), 200)
        .await;
    let legacy = s.presence(&b).await;
    assert_eq!(legacy["battery"], 90);
    assert!(legacy.get("trip").is_none());
}

#[tokio::test]
async fn rejects_malformed_requests_and_oversized_messages() {
    let s = Server::new().await;
    let a = s.register().await;
    let b = s.register().await;
    s.pair(&a, &b).await;
    for path in ["//", "/ws?userId=constructor", "/%zz", "/ws/"] {
        assert_eq!(s.connect(&a, path).await.unwrap_err(), 400);
    }
    s.api("GET", "/pair", &a, Value::Null, 400).await;
    s.api("GET", "pair?userId=x", &a, Value::Null, 400).await;
    s.api(
        "POST",
        "presence",
        &a,
        json!({"appName":"x".repeat(8500)}),
        413,
    )
    .await;
    for data in [
        json!("{"),
        json!({"__proto__":null}),
        json!({"constructor":"x"}),
        json!([]),
        json!({}),
        json!({"battery":101}),
        json!({"battery":0.5}),
        json!({"partnerId":"b"}),
        json!({"latitude":12}),
        json!({"latitude":95,"longitude":2}),
        json!({"accuracy":10}),
        json!({"paused":true,"appName":"x"}),
        json!({"updatedAt":"fake"}),
        json!({"durationSeconds":-1}),
    ] {
        s.api("POST", "presence", &a, data, 400).await;
    }
    let mut sender = s.ws(&a).await;
    let mut peer = s.ws(&b).await;
    for raw in [
        Message::binary(b"{}".as_slice()),
        Message::text("{"),
        Message::text("null"),
        Message::text(r#"{"type":"__proto__","data":{}}"#),
        Message::text(r#"{"type":"presence_update","data":{"__proto__":"x"}}"#),
        Message::text(r#"{"type":"nudge","data":{"kind":"poke"},"target":"c"}"#),
        Message::text(r#"{"type":"nudge","data":{"kind":"unknown"}}"#),
        Message::text(r#"{"type":"viewer_active","data":{"active":1}}"#),
        Message::text(json!({"type":"mood","data":{"text":"🌙".repeat(41)}}).to_string()),
    ] {
        sender.send(raw).await.unwrap();
        assert_eq!(
            receive(&mut sender).await,
            json!({"type":"error","error":"invalid_message"})
        );
    }
    assert!(s.presence(&b).await.is_null());
    send(
        &mut sender,
        json!({"type":"presence_update","data":{"battery":90}}),
    )
    .await;
    assert_eq!(receive(&mut peer).await["data"]["battery"], 90);
    sender.send(Message::text("x".repeat(8193))).await.unwrap();
    closed(&mut sender, 1009).await;
    assert_eq!(s.presence(&b).await["battery"], 90);
}

#[tokio::test]
async fn combines_viewers_and_relays_ephemeral_messages() {
    let s = Server::new().await;
    let a = s.register().await;
    let b = s.register().await;
    s.pair(&a, &b).await;
    let mut first = s.ws(&a).await;
    let mut second = s.ws(&a).await;
    let mut peer = s.ws(&b).await;
    let active = json!({"type":"viewer_active","data":{"active":true}});
    send(&mut first, active.clone()).await;
    assert_eq!(receive(&mut peer).await, active);
    send(&mut second, active.clone()).await;
    let mood = json!({"type":"mood","data":{"text":"开心"}});
    send(&mut second, mood.clone()).await;
    assert_eq!(receive(&mut peer).await, mood);
    assert_eq!(receive(&mut s.ws(&b).await).await, active);
    first.close(None).await.unwrap();
    assert!(matches!(read(&mut first).await, Message::Close(_)));
    for kind in ["heartbeat", "poke"] {
        let nudge = json!({"type":"nudge","data":{"kind":kind}});
        send(&mut second, nudge.clone()).await;
        assert_eq!(receive(&mut peer).await, nudge);
    }
    second.close(None).await.unwrap();
    assert_eq!(
        receive(&mut peer).await,
        json!({"type":"viewer_active","data":{"active":false}})
    );
    assert!(s.presence(&b).await.is_null());
}

#[tokio::test]
async fn unpair_and_revoke_drop_sessions_and_both_snapshots() {
    let mut s = Server::new().await;
    let a = s.register().await;
    let b = s.register().await;
    let c = s.register().await;
    s.pair(&a, &b).await;
    let mut sender = s.ws(&a).await;
    let mut old_peer = s.ws(&b).await;
    s.api(
        "POST",
        "presence",
        &a,
        json!({"place":"家","trip":active_trip()}),
        200,
    )
    .await;
    s.api("POST", "presence", &b, json!({"place":"学校"}), 200)
        .await;
    assert_eq!(receive(&mut sender).await["data"]["place"], "学校");
    let before_unpair = receive(&mut old_peer).await;
    assert_eq!(before_unpair["data"]["place"], "家");
    assert_eq!(before_unpair["data"]["trip"], active_trip());
    s.api("DELETE", "pair", &a, Value::Null, 200).await;
    closed(&mut sender, 4003).await;
    closed(&mut old_peer, 4003).await;
    let db = rusqlite::Connection::open_with_flags(
        s.dir.path().join("test.sqlite"),
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
    )
    .unwrap();
    assert_eq!(
        db.query_row(
            "SELECT count(*) FROM devices WHERE snapshot IS NOT NULL",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        0
    );
    drop(db);
    assert_eq!(s.connect(&b, "/ws").await.unwrap_err(), 403);
    s.pair(&a, &c).await;
    assert!(s.presence(&c).await.is_null());
    let mut peer = s.ws(&c).await;
    s.api("POST", "presence", &a, json!({"place":"公司"}), 200)
        .await;
    assert_eq!(receive(&mut peer).await["data"]["place"], "公司");
    s.api("DELETE", "device", &a, Value::Null, 200).await;
    closed(&mut peer, 4003).await;
    s.restart().await;
    s.api("GET", "pair", &a, Value::Null, 401).await;
    assert_eq!(s.connect(&a, "/ws").await.unwrap_err(), 401);
    assert_eq!(
        s.api("GET", "pair", &c, Value::Null, 200).await,
        json!({"partnerId":null})
    );
    s.pair(&b, &c).await;
}

#[tokio::test]
async fn heartbeat_removes_only_silent_connections() {
    let s = Server::start(
        tempfile::tempdir().unwrap(),
        Arc::new(AtomicI64::new(START)),
        Duration::from_millis(100),
    )
    .await;
    let a = s.register().await;
    let b = s.register().await;
    s.pair(&a, &b).await;
    let mut live = s.ws(&a).await;
    let mut silent = s.ws(&a).await;
    let mut peer = s.ws(&b).await;
    let active = json!({"type":"viewer_active","data":{"active":true}});
    send(&mut silent, active.clone()).await;
    assert_eq!(receive(&mut peer).await, active);
    // 不再读取 silent，阻止客户端自动回复 Pong。等到服务端广播断开，再验证正常连接。
    let (received, ()) = tokio::join!(receive(&mut live), async {
        assert_eq!(
            receive(&mut peer).await,
            json!({"type":"viewer_active","data":{"active":false}})
        );
        s.api("POST", "presence", &b, json!({"battery":98}), 200)
            .await;
    });
    assert_eq!(received["data"]["battery"], 98);
}
