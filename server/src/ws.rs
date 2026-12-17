use futures_util::SinkExt;
use std::{collections::HashMap, sync::Arc, time::Duration};

use axum::{
    extract::ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade},
    response::Response,
};
use serde_json::{Value, json};
use tokio::{
    sync::{mpsc, oneshot},
    time::{self, MissedTickBehavior},
};
use tokio_tungstenite::tungstenite;

use crate::{
    ApiError, App, Device, Result, Service,
    protocol::{Incoming, MAX_PAYLOAD, parse_message},
};

struct Client {
    active: bool,
    outgoing: mpsc::Sender<Message>,
    close: Option<oneshot::Sender<()>>,
}

#[derive(Default)]
pub struct Clients {
    groups: HashMap<String, HashMap<u64, Client>>,
    next_id: u64,
}

fn viewing(active: bool) -> Value {
    json!({"type":"viewer_active","data":{"active":active}})
}

impl Clients {
    fn viewing(&self, id: &str) -> bool {
        self.groups
            .get(id)
            .is_some_and(|group| group.values().any(|c| c.active))
    }

    pub fn notify(&mut self, id: &str, message: Value) {
        let Some(group) = self.groups.get_mut(id) else {
            return;
        };
        let message = Message::Text(message.to_string().into());
        // 慢连接退出后由 Session 统一清理，确保最后一个查看者断开时也会通知对方。
        for client in group.values_mut() {
            if client.outgoing.try_send(message.clone()).is_err() {
                client.close.take();
            }
        }
    }

    pub fn detach(&mut self, id: &str) {
        if let Some(group) = self.groups.remove(id) {
            for client in group.into_values() {
                if let Some(close) = client.close {
                    let _ = close.send(());
                }
            }
        }
    }

    fn set_active(&mut self, device: &Device, key: u64, active: bool) {
        let before = self.viewing(&device.id);
        let Some(client) = self
            .groups
            .get_mut(&device.id)
            .and_then(|g| g.get_mut(&key))
        else {
            return;
        };
        client.active = active;
        let after = self.viewing(&device.id);
        if before != after
            && let Some(partner) = &device.partner
        {
            self.notify(partner, viewing(after));
        }
    }

    fn remove(&mut self, device: &Device, key: u64) {
        self.set_active(device, key, false);
        if let Some(group) = self.groups.get_mut(&device.id) {
            group.remove(&key);
            if group.is_empty() {
                self.groups.remove(&device.id);
            }
        }
    }
}

struct Session {
    app: App,
    device: Arc<Device>,
    key: u64,
    outgoing: mpsc::Receiver<Message>,
    close: oneshot::Receiver<()>,
}

impl Drop for Session {
    fn drop(&mut self) {
        // 升级失败和正常退出都清理连接。唯一序号保证迟到的断线事件不会删除新连接。
        let device = self.device.clone();
        let key = self.key;
        let _ = self.app.jobs.send(Box::new(move |service| {
            service.clients.remove(&device, key)
        }));
    }
}

pub async fn upgrade(app: App, token: String, upgrade: WebSocketUpgrade) -> Result<Response> {
    let handle = app.clone();
    let session = app
        .call(move |service| {
            let device = service.db.authenticate(&token)?;
            let partner = device.partner()?;
            let snapshot = service.db.snapshot(partner)?;
            let (tx, outgoing) = mpsc::channel(8);
            let (stop, close) = oneshot::channel();
            if !snapshot.is_null() {
                let message = json!({"type":"presence_update","data":snapshot});
                tx.try_send(Message::Text(message.to_string().into()))
                    .map_err(|_| ApiError::INTERNAL)?;
            }
            let clients = &mut service.clients;
            if clients.viewing(partner) {
                tx.try_send(Message::Text(viewing(true).to_string().into()))
                    .map_err(|_| ApiError::INTERNAL)?;
            }
            clients.next_id += 1;
            let key = clients.next_id;
            clients.groups.entry(device.id.clone()).or_default().insert(
                key,
                Client {
                    active: false,
                    outgoing: tx,
                    close: Some(stop),
                },
            );
            Ok(Session {
                app: handle,
                device: device.into(),
                key,
                outgoing,
                close,
            })
        })
        .await?;
    Ok(upgrade
        .max_message_size(MAX_PAYLOAD)
        .max_frame_size(MAX_PAYLOAD)
        .on_upgrade(move |socket| session.run(socket)))
}

impl Service {
    fn incoming(&mut self, device: &Device, key: u64, message: Incoming) -> Result<()> {
        if !self
            .clients
            .groups
            .get(&device.id)
            .is_some_and(|g| g.get(&key).is_some_and(|client| client.close.is_some()))
        {
            return Err(ApiError::FORBIDDEN);
        }
        match message {
            Incoming::Presence(data) => self.publish(device, data)?,
            Incoming::Viewing(active) => self.clients.set_active(device, key, active),
            Incoming::Relay(value) => self.clients.notify(device.partner()?, value),
        }
        Ok(())
    }
}

fn closing(code: u16, reason: &'static str) -> Message {
    Message::Close(Some(CloseFrame {
        code,
        reason: reason.into(),
    }))
}

impl Session {
    async fn run(mut self, mut socket: WebSocket) {
        let close = tokio::select! {
            biased;
            result = &mut self.close => result.ok().map(|_| closing(4003, "unpaired")),
            result = Self::exchange(&self.app, &self.device, self.key, &mut self.outgoing, &mut socket) => result,
        };
        if let Some(message) = close {
            let _ = time::timeout(Duration::from_secs(2), socket.send(message)).await;
        }
    }

    async fn exchange(
        app: &App,
        device: &Arc<Device>,
        key: u64,
        outgoing: &mut mpsc::Receiver<Message>,
        socket: &mut WebSocket,
    ) -> Option<Message> {
        let mut ping = time::interval(app.heartbeat);
        ping.set_missed_tick_behavior(MissedTickBehavior::Delay);
        ping.tick().await;
        let mut alive = true;
        loop {
            let send = tokio::select! {
                _ = ping.tick() => {
                    if !alive { return None; }
                    alive = false;
                    Message::Ping(Default::default())
                }
                next = outgoing.recv() => next?,
                next = socket.recv() => {
                    let incoming = match next? {
                        Ok(Message::Pong(_)) => { alive = true; continue; }
                        Ok(Message::Ping(_)) => continue,
                        Ok(Message::Close(_)) => {
                            // tungstenite 已将关闭应答放入发送缓冲区。
                            let _ = time::timeout(Duration::from_secs(2), socket.flush()).await;
                            return None;
                        }
                        Ok(Message::Text(raw)) => parse_message(&raw),
                        Ok(Message::Binary(_)) => None,
                        Err(err) => {
                            return match err.into_inner().downcast_ref::<tungstenite::Error>() {
                                Some(tungstenite::Error::Capacity(_)) => Some(closing(1009, "message_too_large")),
                                _ => None,
                            };
                        }
                    };
                    if let Some(message) = incoming {
                        let device = device.clone();
                        match app.call(move |s| s.incoming(&device, key, message)).await {
                            Ok(()) => continue,
                            Err(ApiError(axum::http::StatusCode::FORBIDDEN, _)) => return Some(closing(4003, "unpaired")),
                            Err(_) => return Some(closing(1011, "internal_error")),
                        }
                    }
                    Message::Text(r#"{"type":"error","error":"invalid_message"}"#.into())
                }
            };
            time::timeout(app.heartbeat, socket.send(send))
                .await
                .ok()?
                .ok()?;
        }
    }
}
