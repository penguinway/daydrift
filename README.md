# 时光 · DayDrift

> 记录纪念日、共同心愿与彼此此刻状态的 Flutter Android 应用。

时光 · DayDrift 采用 **「柔光浮屿」日夜双态视觉** 与 3 Tab 悬浮胶囊导航（**时光 / 此刻 / 我们**）：默认首页「时光」整合纪念日与心愿清单，离线完全可用；「此刻」与「我们」搭配可选自建的 Node.js + SQLite 同步服务，提供实时位置、当前前台应用与轻量陪伴互动。

---

## 当前功能

- **时光（默认首页）**：
  - **纪念日与倒数日**：支持过去累计日与未来倒数日、UTC 精确年月日拆分、主纪念日里程碑进度条，以及纪念日当天/提前 1/3/7 天本地提醒（2 月 29 日平年按 2 月 28 日提醒）。
  - **心愿清单融合**：顶部轻量分段切换，支持内置与自定义分类、`想做 → 计划中 → 已完成` 流转，完成心愿时可一键收录为新纪念日。
- **此刻（实时陪伴）**：
  - **全屏柔光地图**：基于 `flutter_map` 与抽象 `LocationEngine`（内置 WGS84/GCJ-02 纠偏，支持高德/OSM 底图切换），展示双方距离、常去语义地点与立体人物气泡。
  - **当前应用与设备微状态**：Android 原生 `UsageEvents` + 息屏/锁屏优先判定，附带电量、充电、静音、耳机状态、主动心情气泡与心跳/戳一下轻互动。
  - **按需升频与通知栏看台**：仅在对方查看「此刻」页时升频采样，息屏自动休眠；原生静默常驻通知栏展示对方摘要并支持一键暂停 1 小时。
- **我们（隐私与守护）**：
  - **自助安全配对**：6 位一次性短效邀请码配对、独立可吊销设备令牌、双向解绑立即清除快照。
  - **分寸感隐私控制**：位置与应用各自独立三段式粒度（精确 / 模糊 / 隐藏，默认模糊），支持本地敏感应用黑名单脱敏（脱敏在本机完成）与守护权限健康自检。

---

## 技术栈

| 技术 | 用途 |
|------|------|
| Flutter 3.41.4 / Dart SDK `^3.11.1` | Android 客户端 |
| Riverpod 2.x | 状态管理 |
| SharedPreferences | 本地持久化（含写队列与损坏防覆盖保护） |
| `flutter_map` + `latlong2` + `geolocator` | 柔光地图与定位抽象层 |
| `flutter_local_notifications` + `timezone` | 纪念日本地提醒 |
| Dio + `web_socket_channel` | HTTP / WebSocket 同步 |
| Android Kotlin (`UsageEvents` + `CompanionForegroundService`) | 原生前台应用、微状态采集与通知栏看台 |
| Node.js 22.13+ (`Express` + `ws` + `node:sqlite`) | 令牌鉴权、单快照同步服务端 |

---

## 安装与使用

完整安装、服务端启动、6 位码配对与权限配置步骤见 [安装使用说明](docs/installation-guide.md)；服务端 HTTP/WS 协议与环境变量见 [server/README.md](server/README.md)。

---

## 本地开发

### 客户端

环境要求：Flutter 3.41.4+、JDK 17–21（Gradle 8.14 不支持 JDK 25）、Android SDK。

```bash
flutter pub get
flutter analyze
flutter test
flutter run
flutter build apk --release --split-per-abi
```

### 服务端

环境要求：Node.js 22.13+（使用内置 `node:sqlite`，默认数据库位于 `~/.daydrift/daydrift.sqlite`）。

```bash
cd server
npm install
npm test
npm start
```

服务默认监听 `127.0.0.1:3000`（可通过 `HOST`、`PORT`、`DAYDRIFT_DB` 配置）。

---

## 项目结构

```text
lib/
├── main.dart                    # 应用入口、日夜主题与竖屏锁定
├── core/theme/                  # 「柔光浮屿」日夜双态 Design Token
├── models/                      # Event / Wish / Presence 数据模型与脱敏逻辑
├── repositories/                # SharedPreferences 本地读写
├── providers/                   # Riverpod AsyncNotifier（events / wishes / presence）
├── screens/                     # MainShell、时光、此刻、我们、纪念日/心愿编辑页
├── services/                    # 本地通知、抽象定位引擎、实时同步与原生通道桥接
├── utils/                       # UTC 日期计算与里程碑工具
└── widgets/                     # 纪念日卡片、心愿卡片

android/                         # Android 权限、Gradle、原生采集与 CompanionForegroundService
server/                          # Express + WebSocket + SQLite 同步服务与集成测试
test/                            # Flutter 单元测试与 Widget 测试（94 项）
docs/                            # 安装使用说明与历史设计文档
```

---

## 发布

推送符合 `v*.*.*` 的 tag 会触发 GitHub Actions：安装依赖、运行 `flutter analyze` 与 `flutter test`，构建并发布以下 split APK 到 GitHub Release：

| 文件 | 适用设备 |
|------|----------|
| `app-arm64-v8a-release.apk` | 现代 Android 手机（推荐） |
| `app-armeabi-v7a-release.apk` | 旧款 Android 手机 |

---

## License

MIT © [penguinway](https://github.com/penguinway)
