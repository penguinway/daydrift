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
| POST /api/sync | 见下文「共享纪念日与心愿」 | 见下文 |

`/api/presence`、`/api/sync` 和 `/ws` 仅供已配对设备访问。时间均为 UTC ISO 8601 字符串。HTTP 错误体为 `{"error":"…"}`，401 表示令牌缺失或失效，403 表示无配对权限、邀请码错误或已过期，400 表示格式错误，413 表示请求过大，429 表示请求过频。

### WebSocket /ws

使用原生 WebSocket，消息为 UTF-8 JSON 文本，最多 8 KiB。每条消息仅含 type 和 data 两个键。下列示例可双向使用，服务端转发给对方。连接后若有对方快照则立即下发。服务端在快照中添加 updatedAt，客户端上报时请省略该字段。

```json
{"type":"presence_update","data":{"latitude":31.2,"longitude":121.5,"accuracy":15.5,"place":"家","packageName":"com.example.app","appName":"示例","durationSeconds":60,"screenOn":true,"locked":false,"battery":85,"charging":true,"silent":false,"headphones":true,"paused":false}}
{"type":"viewer_active","data":{"active":true}}
{"type":"nudge","data":{"kind":"heartbeat"}}
{"type":"mood","data":{"text":"今天很开心"}}
{"type":"sync","data":{"revision":12}}
```

- presence_update 为全量替换，至少传一个字段。示例字段全部可选，隐私过滤后省略或传 null 均可。经纬度用 WGS84，必须成对出现，accuracy 单位米。battery 为 0–100 的整数，durationSeconds 为非负整数。暂停时发送 `{"paused":true}` 清空旧内容。心情独立于快照。
- viewer_active 表示正在查看对方，切到后台应发 false。多连接按“至少一端正在查看”合并，最后一个查看连接断开时自动恢复 false。接收端按本地权限和电量决定升频。
- nudge 的 kind 取 heartbeat 或 poke。mood 的 text 最长 80 个 UTF-16 码元，空串表示清除。两者只实时转发，不离线补发。
- sync 只由服务端下发：对方写入了共享条目，revision 为写入后的修订号，收到后调用 POST /api/sync 拉取。客户端发送 sync 视为无效消息。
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

### 共享纪念日与心愿 `POST /api/sync`

**先升级服务端，再更新客户端。** 旧服务端对该路径返回 404 `not_found`，客户端会提示升级，其余功能不受影响。

已配对的双方共用一份纪念日（`event`）、心愿（`wish`）和心愿分类（`category`）。服务端只把条目当作不透明的 JSON 对象保存，按条目「后写者为准」，不做字段级合并。每个配对有一个 `epoch` 和单调递增的修订号 `revision`，每写入一条变更修订号加一。

请求体（请求体上限 64 KiB，其余接口仍为 8 KiB）：

```json
{
  "epoch": "3f0c…",
  "since": 12,
  "changes": [
    {"kind": "event", "id": "uuid", "data": {"name": "在一起", "date": "2024-05-20T00:00:00.000"}},
    {"kind": "wish", "id": "uuid", "data": null},
    {"kind": "category", "id": "露营", "data": {}, "ifAbsent": true}
  ]
}
```

| 字段 | 取值 |
| --- | --- |
| `epoch` | 上次响应中的 epoch，首次同步传 null 或省略 |
| `since` | 已拉取到的修订号，非负整数，省略视为 0 |
| `changes` | 最多 100 条，省略视为空，按顺序写入 |
| `kind` | `event`、`wish` 或 `category` |
| `id` | 1–64 个 UTF-16 码元的字符串，不含控制字符 |
| `data` | JSON 对象，序列化后不超过 8 KiB；null 表示删除，服务端保留墓碑 |
| `ifAbsent` | 可选，为 true 时只在服务端还没有该条目（含墓碑）时写入 |

响应：

- `epoch` 与服务端不一致（包括首次同步、对方解绑后重新配对）时，不写入任何变更，返回 `{"epoch":"…","reset":true}`。客户端应保存新 epoch，把 since 置 0，再以 `ifAbsent: true` 补传本机全部条目，与对方的数据取并集，冲突时以服务端已有版本为准。
- 否则写入变更，并按修订号升序返回 since 之后的全部条目（含本次写入的）：`{"epoch":"…","revision":15,"more":false,"changes":[{"kind":"event","id":"…","data":{…}}]}`。每次最多 200 条；`more` 为 true 时以返回的 revision 作为 since 继续拉取。
- 确有写入时，服务端向对方的连接推送 `sync` 消息。

格式错误返回 400 `invalid_sync`。每个配对最多保存 5000 条（含墓碑），超出返回 507 `storage_full`。解绑或注销时在同一事务内删除这对配对的全部共享条目，各自手机上的本地数据不受影响。

## 运行和存储

服务端使用 Rust、Axum、Tokio 和 rusqlite。构建需要稳定版 Rust、Cargo 和 C 编译器。Cargo 会按 `Cargo.lock` 获取依赖并编译随附的 SQLite。在仓库根目录执行以下命令。

```sh
cd server
cargo test --locked
cargo run --release --locked
```

如需单独构建，在 `server/` 下执行 `cargo build --release --locked`，运行 `./target/release/daydrift-server` 即可。

从旧版 Node.js 服务切换时，先停止旧进程，再用相同的数据库路径启动 Rust 服务。沿用 v2 表结构，新版本启动时自动建立共享条目所需的表，无需转换数据库或重新配对。若更换运行账户，请用 `DAYDRIFT_DB` 指向原文件并检查访问权限。

- 默认仅在 `127.0.0.1:3000` 监听，可通过 `HOST` 和 `PORT` 覆盖。对外提供服务时在反向代理启用 HTTPS/WSS、转发 Authorization 和 WebSocket Upgrade 头，并让空闲超时大于 60 秒。避免记录请求体、令牌、邀请码和位置。
- 默认数据库为 `~/.daydrift/daydrift.sqlite`，可用 `DAYDRIFT_DB` 指定持久路径。每个数据库运行一个服务进程，在线连接、查看状态和频率限制仅保存在该进程内。重启后客户端需重新连接并声明查看状态。测试使用独立的临时数据库和回环随机端口。
- 每台设备拥有独立的 256 位随机令牌，数据库仅保存令牌及邀请码的 SHA-256 摘要。令牌由客户端安全保存，丢失后不可找回。邀请码限时、单次有效，应仅通过可信渠道交给对方。每个 TCP 来源地址每分钟最多注册 20 次、生成邀请码 10 次、兑换 10 次。服务不信任转发头，反代后的客户端共享代理地址配额，公网部署需要在入口额外限制请求和连接。
- 设备表中每台设备仅保留一个快照字段，不建轨迹表，不存储消息历史。共享的纪念日、心愿和分类按配对保存在 `pairs` 与 `shared_items` 表中。解绑和注销在同一事务内清除双方快照、共享条目及配对关系，注销还会删除当前设备记录。数据库启用 SQLite 安全删除和 DELETE 回滚日志。快照含明文敏感信息，请限制文件访问，避免对数据库做历史归档。
