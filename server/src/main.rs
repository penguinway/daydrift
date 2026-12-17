mod api;
mod db;
mod protocol;
mod ws;

use std::{env, net::SocketAddr, path::PathBuf, sync::mpsc, time::Duration};

use axum::{
    Json, Router,
    http::StatusCode,
    response::{IntoResponse, Response},
};
use jiff::Timestamp;
use serde_json::{Value, json};
use tokio::{net::TcpListener, sync::oneshot};

use db::{Device, Store};

#[derive(Debug)]
struct ApiError(StatusCode, &'static str);
type Result<T> = std::result::Result<T, ApiError>;

impl ApiError {
    const UNAUTHORIZED: Self = Self(StatusCode::UNAUTHORIZED, "unauthorized");
    const FORBIDDEN: Self = Self(StatusCode::FORBIDDEN, "forbidden");
    const INTERNAL: Self = Self(StatusCode::INTERNAL_SERVER_ERROR, "internal_error");
    fn bad(code: &'static str) -> Self {
        Self(StatusCode::BAD_REQUEST, code)
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.0, Json(json!({"error": self.1}))).into_response()
    }
}

impl From<rusqlite::Error> for ApiError {
    fn from(error: rusqlite::Error) -> Self {
        eprintln!("SQLite 操作失败: {:?}", error.sqlite_error_code());
        Self::INTERNAL
    }
}

struct Service {
    db: Store,
    clients: ws::Clients,
    limits: api::Limits,
    now: Box<dyn Fn() -> Timestamp + Send>,
}

impl Service {
    fn publish(&mut self, device: &Device, data: Value) -> Result<()> {
        let snapshot = self.db.save(device, data, (self.now)())?;
        self.clients.notify(
            device.partner()?,
            json!({"type":"presence_update","data":snapshot}),
        );
        Ok(())
    }
}

// SQLite 在独立线程上串行运行。一次鉴权、配对变更和对应的连接操作之间不插入其他请求。
type Job = Box<dyn FnOnce(&mut Service) + Send>;

#[derive(Clone)]
struct App {
    jobs: mpsc::Sender<Job>,
    heartbeat: Duration,
}

impl App {
    fn router(
        db: Store,
        now: impl Fn() -> Timestamp + Send + 'static,
        heartbeat: Duration,
    ) -> Router {
        let (jobs, queue) = mpsc::channel::<Job>();
        std::thread::spawn(move || {
            let mut service = Service {
                db,
                clients: ws::Clients::default(),
                limits: api::Limits::default(),
                now: Box::new(now),
            };
            for job in queue {
                job(&mut service);
            }
        });
        Router::new()
            .fallback(api::handle)
            .with_state(Self { jobs, heartbeat })
    }

    async fn call<T: Send + 'static>(
        &self,
        job: impl FnOnce(&mut Service) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let (tx, rx) = oneshot::channel();
        self.jobs
            .send(Box::new(move |service| {
                // 请求方可能已断开。
                let _ = tx.send(job(service));
            }))
            .map_err(|_| ApiError::INTERNAL)?;
        rx.await.map_err(|_| ApiError::INTERNAL)?
    }
}

fn database_path() -> std::io::Result<PathBuf> {
    if let Some(path) = env::var_os("DAYDRIFT_DB").filter(|p| !p.is_empty()) {
        return Ok(path.into());
    }
    let home = env::home_dir().ok_or_else(|| std::io::Error::other("请设置 DAYDRIFT_DB"))?;
    Ok(home.join(".daydrift/daydrift.sqlite"))
}

async fn shutdown() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let mut terminate = signal(SignalKind::terminate()).expect("无法监听 SIGTERM");
        tokio::select! {
            result = tokio::signal::ctrl_c() => result.expect("无法监听 SIGINT"),
            _ = terminate.recv() => {}
        }
    }
    #[cfg(not(unix))]
    tokio::signal::ctrl_c().await.expect("无法监听退出信号");
}

#[tokio::main]
async fn main() -> std::result::Result<(), Box<dyn std::error::Error>> {
    #[cfg(unix)]
    // SAFETY: 只传入合法的权限位，在创建数据库目录和文件前设置进程掩码。
    unsafe {
        libc::umask(0o077);
    }
    let host = env::var("HOST")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "127.0.0.1".into());
    let port = env::var("PORT")
        .ok()
        .filter(|s| !s.is_empty())
        .map_or(Ok(3000), |s| s.parse::<u16>())?;
    let path = database_path()?;
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let listener = TcpListener::bind((host.as_str(), port)).await?;
    let app = App::router(Store::open(&path)?, Timestamp::now, Duration::from_secs(30));
    println!("DayDrift listening on {}", listener.local_addr()?);
    axum::serve(
        listener,
        app.into_make_service_with_connect_info::<SocketAddr>(),
    )
    .with_graceful_shutdown(shutdown())
    .await?;
    Ok(())
}

#[cfg(test)]
mod tests;
