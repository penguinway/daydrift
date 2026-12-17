# 时光 · DayDrift v2 同步服务

## 客户端协议

仅注册设备允许匿名访问。所有其他 HTTP 请求和 WebSocket 握手必须带 `Authorization: Bearer <token>`。有请求体时使用 `Content-Type: application/json`。不接受查询参数、客户端指定的身份或消息目标。旧版 login、admin 和按 userId 查询的接口已下线。

| 方法与路径 | 请求体 | 成功响应 |
| --- | --- | --- |
| POST /api/devices | 空或 `{}` | 201 `{"deviceId":"…","token":"…"}`，仅此一次返回明文令牌 |
| POST /api/pair/code | 空或 `{}` | `{"code":"012345","expiresAt":"…"}`，有效期 5 分钟，重新生成立即替换旧码 |
| POST /api/pair/join | `{"code":"012345"}` | `{"partnerId":"…"}`，双方必须未配对，双方旧码同时失效 |
| GET /api/pair | 无 | `{"partnerId":"…"}`，未配对为 null，邀请码发起端据此轮询 |
| DELETE /api/pair | 无 | `{"ok":true}`，双向解绑，双方令牌仍可使用 |
| DELETE /api/device | 无 | `{"ok":true}`，注销本设备，吊销令牌，同时解除已有配对 |
| GET /api/presence | 无 | `{"data":{…}}`，仅对方快照，还未上报时 data 为 null |
| POST /api/presence | 下述快照对象，外层不包 data | `{"ok":true}` |

`/api/presence` 和 `/ws` 仅供已配对设备访问。时间均为 UTC ISO 8601 字符串。HTTP 错误体为 `{"error":"…"}`，401 表示令牌缺失或失效，403 表示无配对权限、邀请码错误或已过期，400 表示格式错误，413 表示请求过大，429 表示请求过频。

### WebSocket /ws

使用原生 WebSocket，消息为 UTF-8 JSON 文本，最多 8 KiB。每条消息仅含 type 和 data 两个键。下列示例可双向使用，服务端转发给对方。连接后若有对方快照则立即下发。服务端在快照中添加 updatedAt，客户端上报时请省略该字段。

```json
{"type":"presence_update","data":{"latitude":31.2,"longitude":121.5,"accuracy":15.5,"place":"家","packageName":"com.example.app","appName":"示例","durationSeconds":60,"screenOn":true,"locked":false,"battery":85,"charging":true,"silent":false,"headphones":true,"paused":false}}
{"type":"viewer_active","data":{"active":true}}
{"type":"nudge","data":{"kind":"heartbeat"}}
{"type":"mood","data":{"text":"今天很开心"}}
```

- presence_update 为全量替换，至少传一个字段。示例字段全部可选，隐私过滤后省略或传 null 均可。经纬度用 WGS84，必须成对出现，accuracy 单位米。battery 为 0–100 的整数，durationSeconds 为非负整数。暂停时发送 `{"paused":true}` 清空旧内容。心情独立于快照。
- viewer_active 表示正在查看对方，切到后台应发 false。多连接按“至少一端正在查看”合并，最后一个查看连接断开时自动恢复 false。接收端按本地权限和电量决定升频。
- nudge 的 kind 取 heartbeat 或 poke。mood 的 text 最长 80 个 UTF-16 码元，空串表示清除。两者只实时转发，不离线补发。
- 无效消息回复 `{"type":"error","error":"invalid_message"}`，不转发。解绑或注销时双方连接关闭，关闭码 4003。断线重连前可查询 GET /api/pair。客户端需响应每 30 秒一次的协议级 Ping，下一轮仍未收到 Pong 则断开。

### 回家护航行程 `trip`

**先升级服务端，再启用客户端行程上报。** 旧服务端会拒收包含 `trip` 键的整份快照，即使值为 null。新服务端仍接受不带该字段的旧客户端快照。

HTTP 的 `POST /api/presence` 请求体与 WebSocket 的 `presence_update.data` 使用同一格式。只共享行程的快照示例如下。

```json
{
  "trip": {
    "id": "t1",
    "status": "active",
    "destination": "家",
    "startedAt": "2026-12-17T10:00:00.000Z",
    "etaAt": "2026-12-17T10:30:00.000Z",
    "remainingMeters": 1200,
    "endedAt": null
  }
}
```

`trip` 省略或为 null 表示无行程。每次上报都覆盖整份快照，省略该字段也会清除上一次的行程。暂停共享时发送 `{"paused":true}`，不得携带行程对象。服务端只保留最新快照，重启后可恢复，解绑或注销时清除双方快照。

行程对象必须且只能包含以下七个字段。任何额外字段（包括经纬度）都会导致整份快照被拒收。客户端在本地计算剩余距离，开启护航不会改变快照顶层的位置共享权限。

| 字段 | 取值 |
| --- | --- |
| `id` | 长度为 1–64 个 UTF-16 码元的字符串 |
| `status` | `active`（进行中）、`arrived`（已到达）或 `cancelled`（已取消） |
| `destination` | 地点名字符串，最多 80 个 UTF-16 码元 |
| `startedAt` | 出发时间，UTC ISO 8601 字符串，使用 `T` 分隔并以 `Z` 或 `+00:00` 结尾 |
| `etaAt` | 预计到达时间，格式同 `startedAt` |
| `remainingMeters` | 剩余米数，非负整数或 null |
| `endedAt` | 结束时间，格式同 `startedAt`，或为 null |

## 运行和存储

服务端使用 Rust、Axum、Tokio 和 rusqlite。构建需要稳定版 Rust、Cargo 和 C 编译器。Cargo 会按 `Cargo.lock` 获取依赖并编译随附的 SQLite。在仓库根目录执行以下命令。

```sh
cd server
cargo test --locked
cargo run --release --locked
```

如需单独构建，在 `server/` 下执行 `cargo build --release --locked`，运行 `./target/release/daydrift-server` 即可。

从旧版 Node.js 服务切换时，先停止旧进程，再用相同的数据库路径启动 Rust 服务。沿用 v2 表结构，无需转换数据库或重新配对。若更换运行账户，请用 `DAYDRIFT_DB` 指向原文件并检查访问权限。

- 默认仅在 `127.0.0.1:3000` 监听，可通过 `HOST` 和 `PORT` 覆盖。对外提供服务时在反向代理启用 HTTPS/WSS、转发 Authorization 和 WebSocket Upgrade 头，并让空闲超时大于 60 秒。避免记录请求体、令牌、邀请码和位置。
- 默认数据库为 `~/.daydrift/daydrift.sqlite`，可用 `DAYDRIFT_DB` 指定持久路径。每个数据库运行一个服务进程，在线连接、查看状态和频率限制仅保存在该进程内。重启后客户端需重新连接并声明查看状态。测试使用独立的临时数据库和回环随机端口。
- 每台设备拥有独立的 256 位随机令牌，数据库仅保存令牌及邀请码的 SHA-256 摘要。令牌由客户端安全保存，丢失后不可找回。邀请码限时、单次有效，应仅通过可信渠道交给对方。每个 TCP 来源地址每分钟最多注册 20 次、生成邀请码 10 次、兑换 10 次。服务不信任转发头，反代后的客户端共享代理地址配额，公网部署需要在入口额外限制请求和连接。
- 设备表中每台设备仅保留一个快照字段，不建轨迹表，不存储消息历史。解绑和注销在同一事务内清除双方快照及配对关系，注销还会删除当前设备记录。数据库启用 SQLite 安全删除和 DELETE 回滚日志。快照含明文敏感信息，请限制文件访问，避免对数据库做历史归档。
