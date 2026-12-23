# Repository Guidelines

## Project Structure & Module Organization

This repository is a Flutter Android app for `时光 · DayDrift`, plus an optional realtime status server.

- `lib/main.dart` boots the app and `lib/core/theme/soft_island_theme.dart` defines the day/night theme tokens.
- `lib/models/`, `repositories/`, and `providers/` hold JSON models, SharedPreferences persistence, and Riverpod state (`events`, `wishes`, `presence`, `shared_sync` for paired event/wish/category sync, plus `home_widget`, which pushes to the Android widget and must not depend on frames). `lib/utils/` holds date math and the in-sync, encounter and trip rules.
- `lib/screens/`, `widgets/`, and `services/` hold the 3-tab shell (`时光` / `此刻` / `我们`), reusable UI, local notifications, abstract location engine, realtime presence sync, and the home screen widget bridge.
- `test/` contains unit and widget tests (`android_manifest_test.dart`, `companionship_test.dart`, `date_calculator_test.dart`, `events_provider_test.dart`, `home_widget_provider_test.dart`, `home_widget_service_test.dart`, `presence_models_test.dart`, `shared_sync_test.dart`, `widget_test.dart`).
- `assets/` stores app assets such as launcher icons.
- `android/` contains platform config and Kotlin presence collector / `CompanionForegroundService` / `CompanionWidgetProvider`; `server/` contains the Rust + SQLite sync service; `docs/` contains user guides and design notes.

## Build, Test, and Development Commands

Run commands from the repository root unless noted (requires Flutter 3.41.4+ and JDK 17–21; Gradle 8.14 does not support JDK 25): `flutter pub get` installs dependencies, `flutter analyze` runs `flutter_lints`, `flutter test` runs tests, and `flutter run` launches a device or emulator build. Use `flutter build apk --release --split-per-abi` for release APKs. The server requires stable Rust, Cargo and a C compiler for bundled SQLite. From `server/`, run `cargo test --locked` for isolated integration tests or `cargo run --release --locked` to start the server.

## Coding Style & Naming Conventions

Use Dart defaults: two-space indentation, `lowerCamelCase` members, `UpperCamelCase` types/widgets, and `snake_case.dart` filenames. Follow the existing flow: screens call providers, providers call repositories, repositories handle storage. Keep UI text in Chinese and preserve `时光 · DayDrift`.

## Testing Guidelines

Use `flutter_test` for widget and unit coverage. Name test files with `_test.dart` under `test/`. Add tests for date calculations, provider behavior, repository serialization, and important widget smoke paths when modifying those areas. Run `flutter analyze` and `flutter test` before submitting.

## Commit & Pull Request Guidelines

Recent history uses Conventional Commits, sometimes with gitmoji, for example `feat: initial release`, `docs: add design spec`, and `ci: only trigger workflow on release tag push`. Prefer `type: concise summary`; common types are `feat`, `fix`, `docs`, `test`, `refactor`, and `ci`.

For pull requests, include a short description, test results, linked issue or spec, and screenshots or screen recordings for UI changes. Release builds are created by tags matching `v*.*.*`.

## Security & Configuration Tips

The app stores events, wishes, and local preferences on device (reminder settings never leave the device). Do not commit secrets, signing keys, or machine-specific Android files. The sync server persists devices, 6-digit pair codes, latest-only presence snapshots (no location history), and paired shared events/wishes/categories (`POST /api/sync`, cleared on unpair) in SQLite with Bearer token auth; keep protocol and auth details in `server/README.md`. Trips must never carry coordinates. Deploy the server before clients, because old servers reject snapshots containing `trip`, and answer `/api/sync` with 400 (`invalid_sync` on v2.1.0, `unexpected_body` before it), which pauses event/wish sync until the server is upgraded.
