import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../models/presence_models.dart';
import '../repositories/presence_repository.dart';
import '../services/location_engine.dart';
import '../services/notification_service.dart';
import '../services/presence_sync_service.dart';
import '../utils/companionship.dart';

/// 当前时间，测试中可替换。
final presenceClockProvider = Provider<DateTime Function()>((_) => DateTime.now);

/// 重新评估超时、失联、相伴时长等随时间变化的状态的间隔。
final presenceTickProvider = Provider((_) => const Duration(seconds: 30));

/// 发送回家护航的本地通知。
final tripNotifierProvider =
    Provider<Future<void> Function(String title, String body)>(
        (_) => NotificationService().showTripAlert);

final presenceRepositoryProvider = Provider((_) => PresenceRepository());

/// 替换此 Provider 即可切换定位 SDK。
final locationEngineProvider =
    Provider<LocationEngine>((_) => const GeolocatorLocationEngine());

/// 当前底图。
final mapTileSourceProvider = StateProvider((_) => MapTileSource.amap);

final companionChannelProvider = Provider((ref) {
  final channel = CompanionChannel();
  ref.onDispose(channel.dispose);
  return channel;
});

final presenceSyncProvider = Provider((ref) {
  final service = PresenceSyncService(
    ref.watch(presenceRepositoryProvider),
    now: ref.watch(presenceClockProvider),
  );
  ref.onDispose(service.dispose);
  return service;
});

/// 收到的心跳 / 戳一下，每次触发一个事件。
final nudgeProvider = StreamProvider<NudgeReceived>((ref) => ref
    .watch(presenceSyncProvider)
    .events
    .where((event) => event is NudgeReceived)
    .cast<NudgeReceived>());

final presenceProvider =
    AsyncNotifierProvider<PresenceNotifier, PresenceState>(PresenceNotifier.new);

/// 把采集、隐私过滤、定位和同步串成一条链路。只有已配对且未暂停时才会采集和上报。
class PresenceNotifier extends AsyncNotifier<PresenceState> {
  /// 升频有效期由原生侧兜底，Dart 侧在到期前续期。
  static const _boostDuration = Duration(minutes: 2);
  static const _boostRenewal = Duration(seconds: 90);
  static const _lowBattery = 15;
  static const _firstFixTimeout = Duration(minutes: 3);
  static const _companionTitle = '时光 · 陪伴看台';

  /// 对方未查看时，由定位变化引起的上报间隔，略短于 1 分钟的正常定位节奏。
  static const _fixShareInterval = Duration(seconds: 55);

  /// 移动不足此距离时沿用已分享的坐标，避免静止时的抖动造成反复上报。
  static const _normalMoveMeters = 50.0;
  static const _activeMoveMeters = 5.0;

  /// 定位停更超过此时长后，已分享的精确坐标降为粗略精度。
  static const _staleFixAfter = Duration(minutes: 10);

  static const _tripReportInterval = Duration(minutes: 5);
  static const _minTrip = Duration(minutes: 1);
  static const _maxTrip = Duration(hours: 24);

  /// 超时过久后不再高频定位，避免忘记结束的行程耗尽电量。
  static const _tripBoostAfterEta = Duration(hours: 2);
  static const _alertConfirm = Duration(seconds: 90);

  PresenceState _current = const PresenceState();
  bool _disposed = false;
  bool _foreground = true;
  bool _pageVisible = false;

  StreamSubscription<LocationFix>? _locationSubscription;
  LocationRate? _locationRate;
  DateTime _locationStartedAt = DateTime.now();
  int _locationRound = 0;
  Future<void> _locationTask = Future.value();

  bool _boosted = false;
  Timer? _boostTimer;
  Timer? _pauseTimer;
  Future<void> _settingsWrite = Future.value();
  String? _summary;

  late DateTime Function() _now;
  Timer? _ticker;

  /// 本地写入按提交顺序串行，避免旧状态覆盖新状态。
  Future<void> _writes = Future.value();

  /// 最近一次用于对外分享的定位与剩余距离，均已去抖。
  LocationFix? _sharedFix;
  int? _sharedRemaining;
  DateTime? _fixSharedAt;

  /// 我的行程目的地，坐标只留在本机。
  SemanticPlace? _tripPlace;
  bool _tripStarting = false;
  DateTime? _tripReportedAt;

  EncounterTracker _encounters = EncounterTracker();
  TripAlertMemory _alerts = const TripAlertMemory();
  String? _alertKey;
  DateTime? _alertSince;

  PresenceRepository get _repository => ref.read(presenceRepositoryProvider);
  PresenceSyncService get _sync => ref.read(presenceSyncProvider);
  CompanionChannel get _companion => ref.read(companionChannelProvider);
  LocationEngine get _engine => ref.read(locationEngineProvider);

  @override
  Future<PresenceState> build() async {
    final sync = ref.watch(presenceSyncProvider);
    final companion = ref.watch(companionChannelProvider);
    ref.watch(locationEngineProvider);
    _now = ref.watch(presenceClockProvider);

    _current = const PresenceState();
    _disposed = false;
    _locationRate = null;
    _boosted = false;
    _summary = null;
    _sharedFix = null;
    _sharedRemaining = null;
    _fixSharedAt = null;
    _tripPlace = null;
    _tripStarting = false;
    _tripReportedAt = null;
    _alertKey = null;
    _alertSince = null;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || _isForeground(lifecycle);
    final lifecycleListener = AppLifecycleListener(onStateChange: _onLifecycle);
    final subscriptions = [
      sync.events.listen(_onSyncEvent),
      companion.presence.listen(_onDevicePresence),
      companion.states.listen(_onCompanionState),
    ];
    Timer? startTimer;
    var cancelled = false;
    ref.onDispose(() {
      cancelled = true;
      _disposed = true;
      startTimer?.cancel();
      lifecycleListener.dispose();
      for (final subscription in subscriptions) {
        subscription.cancel();
      }
      _locationRound++;
      _locationSubscription?.cancel();
      _locationSubscription = null;
      _boostTimer?.cancel();
      _pauseTimer?.cancel();
      _ticker?.cancel();
    });

    _repository.removeLegacyData().ignore();
    final settings = await _repository.loadSettings();
    final pausedUntil = await _repository.loadPausedUntil();
    final serverUrl = await _repository.loadServerUrl();
    // 重建时先等上一轮的写入落盘，再读取。
    await _writes;
    final trip = await _repository.loadTrip();
    final encounter = await _repository.loadEncounter();
    final alerts = await _repository.loadTripAlerts();
    final credentials = await sync.restore();
    final paired = credentials?.partnerId != null;
    _encounters =
        EncounterTracker((paired ? encounter : null) ?? const EncounterMemory());
    _alerts = (paired ? alerts : null) ?? const TripAlertMemory();
    // 等 build 的结果写入 state 之后再开始联网和采集。
    if (!cancelled) startTimer = Timer(Duration.zero, _start);
    return _current = _derive(PresenceState(
      settings: settings,
      pausedUntil: pausedUntil,
      serverUrl: credentials?.serverUrl ?? serverUrl,
      partnerId: credentials?.partnerId,
      encounter: _encounters.memory.pending,
      trip: cancelled
          ? null
          : _restoreTrip(trip, paired: paired, paused: pausedUntil != null),
    ));
  }

  /// 恢复行程。暂停会结束行程，因此暂停中不会恢复出进行中的行程。
  Trip? _restoreTrip(
    TripRecord? record, {
    required bool paired,
    required bool paused,
  }) {
    if (record == null) return null;
    if (!paired || isTripExpired(record.trip, _now())) {
      _saveTrip(null).ignore();
      return null;
    }
    _tripPlace = record.place;
    if (!record.trip.isActive) return record.trip;
    final trip = paused
        ? record.trip.ended(TripStatus.cancelled, _now())
        : record.trip.withRemaining(null);
    if (paused) _saveTrip(record.withTrip(trip)).ignore();
    return trip;
  }

  Future<void> _start() async {
    // 先确定暂停状态，再做任何采集。原生侧记录的暂停截止时间优先，通知栏按钮会直接修改它。
    final companion = await _companion.getState();
    if (_disposed) return;
    final until = companion == null ? _current.pausedUntil : companion.pausedUntil;
    _update((s) => s.copyWith(companionRunning: companion?.running));
    _applyPause(until);
    _schedulePauseEnd(until);
    if (_current.isPaired) await _startSharing();
    if (_disposed) return;
    _ticker?.cancel();
    _ticker = Timer.periodic(ref.read(presenceTickProvider), (_) => _tick());
    await _sync.connect();
  }

  // === 供界面调用 ===

  Future<void> setServerUrl(String url) async {
    final saved = await _sync.setServerUrl(url);
    _update((s) => s.copyWith(serverUrl: () => saved, invite: () => null));
  }

  Future<PairInvite> createInvite() async {
    final invite = await _sync.createInvite();
    if (!_current.isPaired) _update((s) => s.copyWith(invite: () => invite));
    return invite;
  }

  Future<void> joinWithCode(String code) => _sync.joinWithCode(code);

  Future<void> unpair() => _sync.unpair();

  /// 修改隐私设置。落盘成功后立即按新设置重报，覆盖服务端旧快照。
  Future<void> updateSettings(
    PresenceSettings Function(PresenceSettings current) change,
  ) {
    final result = _settingsWrite.then((_) async {
      final next = change(_current.settings);
      await _repository.saveSettings(next);
      _update((s) => s.copyWith(settings: next));
      _refreshLocation();
      _publish();
    });
    _settingsWrite = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<void> pauseSharing(PauseDuration duration) async {
    final fallback = DateTime.now().add(duration.value);
    final native = await _companion.pause(duration.value);
    if (!_disposed) _applyPause(native?.pausedUntil ?? fallback);
  }

  Future<void> resumeSharing() async {
    await _companion.resume();
    if (!_disposed) _applyPause(null);
  }

  /// 发起回家护航：前往常去地点 [placeId]，预计 [expected] 后到达。
  ///
  /// 对方只能看到目的地名称、行程状态与剩余距离。无法发起时抛出 [PresenceException]。
  Future<void> startTrip({
    required String placeId,
    required Duration expected,
  }) async {
    if (_tripStarting || _tripActive) throw _tripRefused('已有正在进行的行程');
    if (expected < _minTrip || expected > _maxTrip) {
      throw _tripRefused('预计时长需在 1 分钟到 24 小时之间');
    }
    _checkTripAllowed(_current.partnerId);
    final partnerId = _current.partnerId;
    final place =
        _current.settings.places.where((p) => p.id == placeId).firstOrNull;
    if (place == null) throw _tripRefused('请先选择一个常去地点');
    _tripStarting = true;
    try {
      final access = await _engine.checkAccess();
      _update((s) => s.copyWith(locationAccess: access));
      if (access != LocationAccess.granted) {
        throw _tripRefused('需要开启定位，才能计算剩余距离和判断到达');
      }
      _checkTripAllowed(partnerId);
      final startedAt = _now().toUtc();
      final name = cleanWireText(place.name, 80);
      final trip = Trip(
        id: const Uuid().v4(),
        status: TripStatus.active,
        destination: name.isEmpty ? place.kind.label : name,
        startedAt: startedAt,
        etaAt: startedAt.add(expected),
      );
      await _saveTrip(TripRecord(trip: trip, place: place));
      try {
        _checkTripAllowed(partnerId);
      } on PresenceException {
        _saveTrip(null).ignore();
        rethrow;
      }
      _tripPlace = place;
      _sharedRemaining = remainingMeters(
          place: place, fix: _current.myFix, now: _now());
      _update((s) => s.copyWith(
            trip: () => trip.withRemaining(_sharedRemaining),
            tripError: () => null,
          ));
      _refreshLocation();
      _publish(force: true);
    } finally {
      _tripStarting = false;
    }
  }

  /// 取消行程。对方随即看到「已取消」；本地保存失败时抛错。
  Future<void> cancelTrip() => _endTrip(TripStatus.cancelled);

  /// 用户处理完见面提示后调用。是否写入纪念日由界面在用户确认后决定。
  Future<void> clearEncounter() {
    _encounters.memory = _encounters.memory.withoutPending();
    _update((s) => s.copyWith(encounter: () => null));
    return _saveEncounter();
  }

  /// 「此刻」页面可见性。应用切到后台时自动视为不可见。
  void setPageVisible(bool visible) {
    _pageVisible = visible;
    _refreshViewing();
  }

  Future<LocationAccess> requestLocationAccess() async {
    final access = await _engine.requestAccess();
    _update((s) => s.copyWith(locationAccess: access));
    _refreshLocation();
    return access;
  }

  void setMood(String text) {
    final sent = _sync.setMood(text);
    _update((s) => s.copyWith(myMood: () => sent.isEmpty ? null : sent));
  }

  /// 未连接时抛出 [PresenceException]。
  void sendNudge(NudgeKind kind) => _sync.sendNudge(kind);

  // === 事件 ===

  void _onSyncEvent(SyncEvent event) {
    switch (event) {
      case PairChanged(:final partnerId):
        // 配对对象变化后，旧对象的一切数据都不能保留。
        _resetCompanionship();
        _update((s) => s.copyWith(
              partnerId: () => partnerId,
              invite: () => null,
              partner: () => null,
              partnerMood: () => null,
              partnerViewing: false,
              myMood: () => null,
              encounter: () => null,
              trip: () => null,
              tripError: () => null,
            ));
        if (partnerId == null) {
          _stopSharing();
        } else {
          unawaited(_startSharing());
        }
      case ConnectionChanged(:final connection):
        _update((s) => s.copyWith(connection: connection));
      case PartnerPresenceReceived(:final snapshot):
        _update((s) => s.copyWith(partner: () => snapshot));
        _refreshSummary();
        _observe();
      case PartnerViewingChanged(:final active):
        _update((s) => s.copyWith(partnerViewing: active));
        _refreshBoost();
      case MoodReceived(:final text):
        _update((s) => s.copyWith(
              partnerMood: () => text.isEmpty
                  ? null
                  : PartnerMood(text: text, receivedAt: DateTime.now()),
            ));
        _refreshSummary();
      case TripSupportChanged(:final supported):
        _update((s) => s.copyWith(
              tripError: () => supported || s.trip == null
                  ? null
                  : '服务端需要升级，暂时无法共享行程',
            ));
      case NudgeReceived():
        break; // 由 nudgeProvider 分发。
      case SharedDataChanged():
        break; // 由 sharedSyncProvider 处理。
    }
  }

  void _onDevicePresence(DevicePresence device) {
    if (!_current.isPaired || _current.isPaused) return;
    _update((s) => s.copyWith(device: () => device));
    _refreshBoost();
    // 顺带重试此前因权限或开关未就绪而没能启动的定位；迟迟没有首个结果时重新订阅。
    if (_current.myFix == null &&
        DateTime.now().difference(_locationStartedAt) > _firstFixTimeout) {
      _restartLocation();
    } else {
      _refreshLocation();
    }
    _publish();
  }

  void _onCompanionState(CompanionState companion) {
    final started = companion.running && !_current.companionRunning;
    _update((s) => s.copyWith(companionRunning: companion.running));
    _applyPause(companion.pausedUntil);
    if (!started) return;
    _refreshBoost(force: true);
    // 启动期间到达的快照未能写入通知栏，这里补刷一次。
    _summary = null;
    _refreshSummary();
  }

  static bool _isForeground(AppLifecycleState state) =>
      state == AppLifecycleState.resumed || state == AppLifecycleState.inactive;

  void _onLifecycle(AppLifecycleState lifecycle) {
    // 界面销毁而引擎由看台保活时，geolocator 会静默停止推送，需要重新订阅。
    if (lifecycle == AppLifecycleState.detached) _restartLocation();

    final foreground = _isForeground(lifecycle);
    if (foreground == _foreground) return;
    _foreground = foreground;
    _refreshViewing();
    if (!foreground) return;
    _sync.retryNow();
    _tick();
    if (_current.isPaired) unawaited(_startSharing());
  }

  // === 采集与上报 ===

  Future<void> _startSharing() async {
    if (_foreground && !_current.companionRunning) {
      _summary = _summaryText;
      await _companion.start(title: _companionTitle, text: _summary!);
      if (_disposed) return;
      // 启动期间对方解绑时，撤回刚启动的看台。
      if (!_current.isPaired) return _companion.stop();
    }
    _refreshLocation();
    await _collectOnce();
  }

  /// 主动采集一次并上报，用于启动、恢复分享和回到前台。
  Future<void> _collectOnce() async {
    if (_current.isPaired && !_current.isPaused) {
      final device = await _companion.getDevicePresence();
      if (_disposed) return;
      if (device != null && _current.isPaired && !_current.isPaused) {
        _update((s) => s.copyWith(device: () => device));
        _refreshBoost();
      }
    }
    _publish();
  }

  void _stopSharing() {
    _update((s) => s.copyWith(device: () => null));
    _refreshBoost();
    _refreshLocation();
    unawaited(_companion.stop());
  }

  void _publish({bool force = false}) {
    if (_disposed || !_current.isPaired) return;
    if (force) _tripReportedAt = _now();
    if (_current.isPaused) {
      return _sync.report(PresenceSnapshot.pausedSnapshot, force: force);
    }
    final fix = _current.myFix == null ? null : _sharedFix;
    final trip = _current.trip;
    _sync.report(
      PresenceSnapshot.compose(
        settings: _current.settings,
        device: _current.device,
        fix: fix == null ? null : _degradeStale(fix),
        place: fix == null ? null : matchPlace(fix, _current.settings.places),
        trip: trip != null && trip.isActive
            ? trip.withRemaining(_sharedRemaining)
            : trip,
      ),
      force: force,
    );
  }

  /// 快照的更新时间不代表定位时间。定位长时间停更时如实放大误差，
  /// 避免对方把旧坐标当成此刻的精确位置。
  LocationFix _degradeStale(LocationFix fix) {
    final latest = _current.myFix!.timestamp;
    if (isFresh(latest, _now(), _staleFixAfter)) return fix;
    return LocationFix(
      point: fix.point,
      timestamp: fix.timestamp,
      accuracy: math.max(fix.accuracy ?? 0, coarseAccuracyMeters),
    );
  }

  void _onFix(LocationFix fix) {
    if (_current.myFix == null) _sharedFix = _fixSharedAt = null;
    final place = _tripPlace;
    final trip = _current.trip;
    final active = trip != null && trip.isActive && place != null;
    _update((s) => s.copyWith(
          myFix: () => fix,
          trip: !active
              ? null
              : () => trip.withRemaining(remainingMeters(
                    place: place,
                    fix: fix,
                    now: _now(),
                    previous: trip.remainingMeters,
                  )),
        ));
    if (active && hasArrived(trip: trip, place: place, fix: fix, now: _now())) {
      _moveSharedFix(fix);
      _endTrip(TripStatus.arrived).ignore();
    } else {
      _shareFix(fix);
    }
    _observe();
  }

  /// 定位每次都会更新本机状态，但只按节奏对外分享。
  void _shareFix(LocationFix fix) {
    final now = _now();
    final last = _fixSharedAt;
    final remaining = _current.trip?.remainingMeters;
    final due = _boosted ||
        _sharedFix == null ||
        last == null ||
        now.difference(last).abs() >= _fixShareInterval ||
        (_sharedRemaining == null && remaining != null);
    if (!due) return;
    _fixSharedAt = now;
    _sharedRemaining = remaining;
    _moveSharedFix(fix);
    _publish(force: _tripReportDue);
  }

  void _moveSharedFix(LocationFix fix) {
    final shared = _sharedFix;
    final threshold = _boosted ? _activeMoveMeters : _normalMoveMeters;
    final accuracy = fix.accuracy;
    if (shared == null ||
        distanceBetween(shared.point, fix.point) >= threshold ||
        (accuracy != null &&
            accuracy < (shared.accuracy ?? double.infinity) / 2)) {
      _sharedFix = fix;
    }
  }

  // === 回家护航 ===

  bool get _tripActive => _current.trip?.isActive ?? false;

  /// 行程中约每 5 分钟强制上报一次，让对方能区分「没有变化」与「失去联系」。
  bool get _tripReportDue {
    if (!_tripActive) return false;
    final last = _tripReportedAt;
    return last == null ||
        _now().difference(last).abs() >= _tripReportInterval;
  }

  static PresenceException _tripRefused(String message) =>
      PresenceException(PresenceErrorKind.forbidden, message);

  void _checkTripAllowed(String? partnerId) {
    if (_disposed || !_current.isPaired || _current.partnerId != partnerId) {
      throw _tripRefused('配对后才能发起护航');
    }
    if (_current.isPaused) throw _tripRefused('请先恢复分享，再发起护航');
  }

  /// 结束进行中的行程。[publish] 为 false 时由调用方负责后续上报。
  Future<void> _endTrip(TripStatus status, {bool publish = true}) {
    final trip = _current.trip;
    final place = _tripPlace;
    if (_disposed || trip == null || !trip.isActive || place == null) {
      return Future.value();
    }
    final ended = trip.ended(status, _now().toUtc());
    _sharedRemaining = null;
    _update((s) => s.copyWith(trip: () => ended));
    final saved = _saveTrip(TripRecord(trip: ended, place: place));
    if (publish) {
      _publish(force: true);
      _refreshLocation();
    }
    return saved;
  }

  void _resetCompanionship() {
    _tripPlace = null;
    _sharedRemaining = null;
    _tripReportedAt = null;
    _encounters = EncounterTracker();
    _alerts = const TripAlertMemory();
    _alertKey = _alertSince = null;
    _saveTrip(null).ignore();
    _saveEncounter().ignore();
    _saveAlerts().ignore();
  }

  Future<void> _saveTrip(TripRecord? record) =>
      _persist((repository) => repository.saveTrip(record));

  Future<void> _saveEncounter() {
    final memory = _encounters.memory;
    return _persist((repository) => repository.saveEncounter(memory));
  }

  Future<void> _saveAlerts() {
    final memory = _alerts;
    return _persist((repository) => repository.saveTripAlerts(memory));
  }

  Future<void> _persist(Future<void> Function(PresenceRepository) write) {
    final repository = _repository;
    final result = _writes.then((_) => write(repository));
    _writes = result.catchError(
        (Object e) => debugPrint('保存陪伴状态失败：${e.runtimeType}'));
    return result;
  }

  // === 随时间变化的状态 ===

  void _tick() {
    if (_disposed || !_current.isPaired) return;
    final now = _now();
    final trip = _current.trip;
    if (trip != null && isTripExpired(trip, now)) {
      _tripPlace = null;
      _update((s) => s.copyWith(trip: () => null, tripError: () => null));
      _saveTrip(null).ignore();
      _publish();
    } else if (_tripActive) {
      // 定位中断后不再展示旧的剩余距离。
      final fix = _current.myFix;
      if (fix == null || !isFresh(fix.timestamp, now, fixFreshness)) {
        final changed = _sharedRemaining != null;
        _sharedRemaining = null;
        if (trip!.remainingMeters != null) {
          _update((s) => s.copyWith(trip: () => trip.withRemaining(null)));
        }
        if (changed) _publish();
      }
      _refreshLocation();
      if (_tripReportDue) _publish(force: true);
    }
    final next = _derive(_current);
    if (next.inSync != _current.inSync ||
        next.tripPhase != _current.tripPhase ||
        next.partnerTripPhase != _current.partnerTripPhase) {
      _update((s) => s);
    }
    _observe();
  }

  void _observe() {
    if (_disposed || !_current.isPaired) return;
    final now = _now();
    final proximity = _current.isPaused
        ? Proximity.unknown
        : proximityOf(
            settings: _current.settings,
            mine: _current.myFix,
            partner: _current.partner,
            now: now,
          );
    if (_encounters.observe(proximity, now)) {
      _update((s) => s.copyWith(encounter: () => _encounters.memory.pending));
      _saveEncounter().ignore();
    }
    _alertPartnerTrip(now);
  }

  void _alertPartnerTrip(DateTime now) {
    final trip = _current.partner?.trip;
    final phase = _current.partnerTripPhase;
    final alert = trip == null || phase == null
        ? null
        : tripAlertFor(trip, phase, _alerts,
            online: _current.connection == SyncConnection.online);
    if (trip == null || alert == null) {
      _alertKey = _alertSince = null;
      return;
    }
    if (alert.confirm) {
      final key = '${trip.id}:${alert.key}';
      if (_alertKey != key) {
        _alertKey = key;
        _alertSince = now;
      }
      if (now.difference(_alertSince!).abs() < _alertConfirm) return;
    }
    _alertKey = _alertSince = null;
    _alerts = TripAlertMemory(
      tripId: trip.id,
      sent: {if (_alerts.tripId == trip.id) ..._alerts.sent, alert.key},
    );
    _saveAlerts().ignore();
    ref.read(tripNotifierProvider)(alert.title, alert.body).ignore();
  }

  void _applyPause(DateTime? until) {
    final previous = _current.pausedUntil;
    if (previous == until) return;
    // 先结束行程再切换状态，恢复分享后对方看到的是「已取消」而非「已到达」。
    if (until != null) {
      _endTrip(TripStatus.cancelled, publish: false).ignore();
    }
    _update((s) => s.copyWith(
          pausedUntil: () => until,
          device: until == null ? null : () => null,
        ));
    _repository.savePausedUntil(until).ignore();
    _schedulePauseEnd(until);
    if ((previous == null) == (until == null)) return;
    _refreshBoost();
    _refreshLocation();
    if (until != null) {
      _publish();
    } else {
      unawaited(_collectOnce());
    }
  }

  /// 看台未运行时原生侧不会通知暂停到期，由 Dart 侧计时兜底。
  void _schedulePauseEnd(DateTime? until) {
    _pauseTimer?.cancel();
    if (until == null) return;
    _pauseTimer = Timer(
      until.difference(DateTime.now()) + const Duration(milliseconds: 100),
      () => _applyPause(null),
    );
  }

  bool get _viewing => _pageVisible && _foreground;

  void _refreshViewing() {
    _sync.setViewing(_viewing);
    _refreshLocation();
  }

  bool get _isLowBattery {
    final device = _current.device;
    return device?.charging != true && (device?.battery ?? 100) <= _lowBattery;
  }

  /// 对方查看时升频；低电量且未充电时不升。
  void _refreshBoost({bool force = false}) {
    final boosted = _current.isPaired &&
        !_current.isPaused &&
        _current.partnerViewing &&
        !_isLowBattery;
    if (boosted == _boosted && !force) return;
    _boosted = boosted;
    _boostTimer?.cancel();
    if (boosted) {
      void renew() => unawaited(_companion.setMode(boostFor: _boostDuration));
      renew();
      _boostTimer = Timer.periodic(_boostRenewal, (_) => renew());
    } else {
      unawaited(_companion.setMode());
    }
    _refreshLocation();
  }

  /// 隐藏位置时不做后台定位，仅在本人查看页面或行程中为计算距离而定位。
  /// 这里只决定本机是否定位，对外分享什么始终由 [PresenceSnapshot.compose] 决定。
  LocationRate? get _wantedRate {
    if (_disposed || !_current.isPaired || _current.isPaused) return null;
    final trip = _current.trip;
    final travelling = trip != null && trip.isActive;
    if (_current.settings.locationPrivacy == PrivacyLevel.hidden &&
        !_viewing &&
        !travelling) {
      return null;
    }
    final tracking = travelling &&
        !_isLowBattery &&
        _now().isBefore(trip.etaAt.add(_tripBoostAfterEta));
    return _boosted || tracking ? LocationRate.active : LocationRate.normal;
  }

  void _restartLocation() {
    _locationRate = null;
    _refreshLocation();
  }

  /// 让定位订阅与当前需要的节奏一致。旧订阅取消后才启动新的，期间的旧回调立即失效。
  void _refreshLocation() {
    final rate = _wantedRate;
    if (rate == _locationRate) return;
    _locationRate = rate;
    _locationStartedAt = DateTime.now();
    final round = ++_locationRound;
    bool stale() => _disposed || round != _locationRound;
    if (rate == null) _update((s) => s.copyWith(myFix: () => null));

    // 失败后清空节奏，等下一次状态变化时重试。
    void failed() {
      if (stale()) return;
      _locationRound++;
      _locationRate = null;
      _locationSubscription?.cancel().ignore();
      _locationSubscription = null;
      _update((s) => s.copyWith(myFix: () => null));
      _publish();
    }

    _locationTask = _locationTask.then((_) async {
      final previous = _locationSubscription;
      _locationSubscription = null;
      await previous?.cancel();
      if (stale() || rate == null) return;
      final access = await _engine.checkAccess();
      if (stale()) return;
      _update((s) => s.copyWith(locationAccess: access));
      if (access != LocationAccess.granted) return failed();
      _locationSubscription = _engine.watch(rate).listen(
        (fix) {
          if (stale()) return;
          _onFix(fix);
        },
        onError: (Object e) {
          debugPrint('定位中断：${e.runtimeType}');
          failed();
        },
      );
    }).catchError((Object e) {
      debugPrint('启动定位失败：${e.runtimeType}');
      failed();
    });
  }

  // === 状态 ===

  String get _summaryText {
    final mood = _current.partnerMood?.text;
    final partner = _current.partner?.summary ?? '正在等待 TA 的消息';
    return mood == null ? partner : '“$mood” $partner';
  }

  void _refreshSummary() {
    final text = _summaryText;
    if (!_current.companionRunning || text == _summary) return;
    _summary = text;
    unawaited(_companion.updateSummary(text));
  }

  void _update(PresenceState Function(PresenceState current) change) {
    if (_disposed) return;
    var next = change(_current);
    final fix = next.myFix;
    final partnerPoint = next.partner?.point;
    next = next.copyWith(
      myPlace: () => fix == null ? null : matchPlace(fix, next.settings.places),
      distanceMeters: () => fix == null || partnerPoint == null
          ? null
          : distanceBetween(fix.point, partnerPoint),
    );
    _current = _derive(next);
    state = AsyncData(_current);
  }

  /// 由双方状态和当前时间推导的字段。
  PresenceState _derive(PresenceState s) {
    final now = _now();
    final partner = s.partner;
    return s.copyWith(
      inSync: s.isPaired &&
          !s.isPaused &&
          isInSync(
            settings: s.settings,
            device: s.device,
            partner: partner,
            now: now,
          ),
      tripPhase: () => tripPhase(s.trip, updatedAt: now, now: now),
      partnerTripPhase: () =>
          tripPhase(partner?.trip, updatedAt: partner?.updatedAt, now: now),
    );
  }
}
