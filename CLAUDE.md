# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Build & Run Commands

```bash
flutter pub get              # Install dependencies
flutter analyze              # Static analysis
flutter test                 # Run tests
flutter build apk --release  # Build release APK
flutter build apk --release --split-per-abi  # Build split APKs (for release)
```

Requires JDK 17–21 (Gradle 8.14 does not support JDK 25) and Flutter 3.41.4+. Android core library desugaring is enabled. The server builds with stable Rust, Cargo and a C compiler (`cd server && cargo test --locked`).

## Release Process

Push a git tag `v*.*.*` to trigger CI which builds `arm64-v8a` and `armeabi-v7a` split APKs and creates a GitHub Release. Releases are signed with a fixed keystore (from 2.0.1): CI restores it from the `ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` and `ANDROID_KEY_PASSWORD` secrets into `android/key.properties`, and fails if the APK certificate SHA-256 differs from the pinned value in `flutter_ci.yml`. Locally, release builds without `android/key.properties` fall back to debug signing. Never commit the keystore or `key.properties`.

The launcher icon is a hand-written adaptive vector icon (`res/drawable/ic_launcher_{background,foreground,monochrome}.xml`) with SVG sources in `assets/icon/adaptive/`; the `mipmap-*/ic_launcher.png` files are only for API 24–25.

## Architecture

**State management**: Riverpod with `AsyncNotifierProvider` pattern.

**Data flow**: Screen → Provider (AsyncNotifier) → Repository → SharedPreferences (JSON serialized).

**Layer structure**:
- `core/theme/` — `SoftIsland` day/night design tokens (`soft_island_theme.dart`)
- `models/` — Data classes with `toJson`/`fromJson`/`copyWith` (`event_model`, `wish_model`, `presence_models`)
- `repositories/` — SharedPreferences persistence (`events`, `wishes`, `presence`, `shared_sync` progress + outbox)
- `providers/` — Riverpod AsyncNotifiers (`events`, `wishes`, `presence`), `shared_sync` (Notifier syncing events/wishes with the partner) + `home_widget` (pushes to the Android widget; uses `ref.listen` only, because `ref.watch` recomputes on frames and there are none once the UI is destroyed)
- `screens/` — 3-tab shell (`main_shell`) + `home_screen` (时光), `now_screen` (此刻), `us_screen` (我们), `add_edit_screen`, `add_edit_wish_screen`
- `utils/` — `date_calculator`, `companionship` (pure rules for in-sync, encounter and trip phases)
- `widgets/` — Reusable UI components (`event_card`, `wish_card`, `trip_card`, `resonance_glow`)
- `services/` — `notification_service`, `location_engine` (abstract, `geolocator` + `flutter_map` + WGS84/GCJ-02), `presence_sync_service` (HTTP/WS + Android `com.ufomiao.love_time/presence` MethodChannel), `home_widget_service` (`com.ufomiao.love_time/widget` MethodChannel)
- `android/.../kotlin/` — `DevicePresenceCollector.kt` (screen/lock state, `UsageEvents`, battery/audio) and `CompanionForegroundService.kt` (notification bar companion banner + pause action), `CompanionWidgetProvider.kt` (4x2 home screen widget)

**Navigation**: `MainShell` with floating 3-tab capsule + `IndexedStack` (tabs in order: **时光**, **此刻**, **我们** + day/night toggle; default tab is **时光**). Sub-pages use imperative `Navigator.push`. Tapping the home screen widget pops to the shell and opens 此刻.

**Domains**:
1. 时光 (`home_screen`) — Segmented view combining Events (纪念日: elapsed days, future countdowns, milestones, local reminders with Feb 29 → Feb 28 in non-leap years) and Wishes (心愿清单: categories, status flow, one-tap conversion of completed wish to anniversary)
2. 此刻 (`now_screen`) — Full-screen soft map (`flutter_map`), partner/self bubbles with foreground app badge & mood, heartbeat/poke nudges, expandable frosted island drawer, on-demand `viewer_active` cadence, in-sync glow, encounter prompt, trip guard (回家护航) cards
3. 我们 (`us_screen`) — Self-hosted server URL, 6-digit invite code pairing & unpairing, 3-tier location/app privacy granularity (default fuzzy), sensitive app blacklist, companion notification preview & 1h pause, guard permission self-check

## Visual Style («柔光浮屿»)

- Day («晨雾瓷白»): canvas `#EEF1F6`, frosted white island surfaces, berry accent `#E85D75`, jade online `#27A07E`, ink `#181A20`
- Night («月光海屿»): canvas `#0D111A`, dark island `#181E2D`, warm rose `#F48398`, mint online `#4DD0A8`, ink `#F3F5FA`
- System Chinese sans-serif + `FontFeature.tabularFigures()` for counters (do not use runtime `GoogleFonts` fetching)
- Material 3 light & dark themes explicitly paired for dialogs and pickers

## Key Conventions

- All UI text is in Chinese
- App name: 时光 · DayDrift
- Package: `com.ufomiao.love_time`
- Event/wish data is stored locally and works offline; when paired, events, wishes and wish categories also sync through the server (`POST /api/sync`, per-item last-writer-wins with tombstones, `ifAbsent` union merge on first sync, a persisted per-edit `op` ID so retries are applied once, WS `sync` push; `providers/shared_sync_provider.dart`). An outbox entry is removed only after the version returned by the server is written to the local list. Edits that cannot be proven to belong to the current pairing or to be unsent (old epoch, made before the first merge in an earlier run, left by v2.1.0, invalid `op`) become `uncertain` outbox entries: the merge re-reads the final local list and sends them with `ifAbsent`, so any server version (including a tombstone) wins, and the app names the items whose local content differed (it may miss an edit that was being saved while the pair was unpaired and re-paired). After upgrading from v2.1.0 every local item is merged this way once, so items the partner changed in the meantime are named too. On HTTP 413 the batch shrinks; a single entry that is still too large stays queued with a notice. Local edits must go through `SharedSyncNotifier.write`, which saves a draft outbox entry before the list and confirms it afterwards. Edit forms and the wish status button pass the item as the user saw it (required `from:`) to `updateEvent`/`updateWish`, which apply only the fields the user changed to the latest stored item inside the serialized write; if the shared content ends up unchanged, no edit is queued and existing outbox entries stay as they are. The local list is the source of truth: on startup unconfirmed drafts are kept or dropped by comparing them with the list, and the outbox never overwrites the list. Reminder fields (`EventModel.localKeys`) are per-device and never synced. Events converted from a wish use a UUID v5 derived from the wish ID (`wishEventId`) so both phones produce the same ID; legacy duplicates per `sourceWishId` keep the smallest ID (`dedupeWishEvents`), and the others are only removed once a server response contains the kept one and it is not a tombstone. Unpairing deletes the shared copy on the server and keeps local data
- Presence sync uses the same self-hosted Rust + SQLite server (`server/README.md`, Bearer token auth, latest-snapshot only, no history)
- Trips share destination name, status and remaining distance (100 m steps), never coordinates; only an owner-reported arrival counts as arrived. Encounter prompts need both sides on exact location
- Deploy the server before clients: old servers reject snapshots containing `trip`, and answer `/api/sync` with 400 (`invalid_sync` on v2.1.0, `unexpected_body` before it), which pauses event/wish sync until the server is upgraded
- Android-only (portrait locked); notifications use non-exact `inexactAllowWhileIdle` (no `SCHEDULE_EXACT_ALARM`)
- UUID v4 for entity IDs (except wish-converted events, see above)
