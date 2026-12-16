import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/presence_models.dart';
import '../repositories/presence_repository.dart';
import '../services/location_engine.dart';
import '../services/presence_sync_service.dart';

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
  final service = PresenceSyncService(ref.watch(presenceRepositoryProvider));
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

  PresenceRepository get _repository => ref.read(presenceRepositoryProvider);
  PresenceSyncService get _sync => ref.read(presenceSyncProvider);
  CompanionChannel get _companion => ref.read(companionChannelProvider);
  LocationEngine get _engine => ref.read(locationEngineProvider);

  @override
  Future<PresenceState> build() async {
    final sync = ref.watch(presenceSyncProvider);
    final companion = ref.watch(companionChannelProvider);
    ref.watch(locationEngineProvider);

    _current = const PresenceState();
    _disposed = false;
    _locationRate = null;
    _boosted = false;
    _summary = null;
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
    });

    _repository.removeLegacyData().ignore();
    final settings = await _repository.loadSettings();
    final pausedUntil = await _repository.loadPausedUntil();
    final serverUrl = await _repository.loadServerUrl();
    final credentials = await sync.restore();
    // 等 build 的结果写入 state 之后再开始联网和采集。
    if (!cancelled) startTimer = Timer(Duration.zero, _start);
    return _current = PresenceState(
      settings: settings,
      pausedUntil: pausedUntil,
      serverUrl: credentials?.serverUrl ?? serverUrl,
      partnerId: credentials?.partnerId,
    );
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
    if (!_disposed) await _sync.connect();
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
        _update((s) => s.copyWith(
              partnerId: () => partnerId,
              invite: () => null,
              partner: () => null,
              partnerMood: () => null,
              partnerViewing: false,
              myMood: () => null,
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
      case NudgeReceived():
        break; // 由 nudgeProvider 分发。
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
    if (started) _refreshBoost(force: true);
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

  void _publish() {
    if (_disposed || !_current.isPaired) return;
    _sync.report(_current.isPaused
        ? PresenceSnapshot.pausedSnapshot
        : PresenceSnapshot.compose(
            settings: _current.settings,
            device: _current.device,
            fix: _current.myFix,
            place: _current.myPlace,
          ));
  }

  void _applyPause(DateTime? until) {
    final previous = _current.pausedUntil;
    if (previous == until) return;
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

  /// 对方查看时升频；低电量且未充电时不升。
  void _refreshBoost({bool force = false}) {
    final device = _current.device;
    final lowBattery = device?.charging != true &&
        (device?.battery ?? 100) <= _lowBattery;
    final boosted = _current.isPaired &&
        !_current.isPaused &&
        _current.partnerViewing &&
        !lowBattery;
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

  /// 隐藏位置时不做后台定位，仅在本人查看页面时为计算距离而定位。
  LocationRate? get _wantedRate {
    if (_disposed || !_current.isPaired || _current.isPaused) return null;
    if (_current.settings.locationPrivacy == PrivacyLevel.hidden && !_viewing) {
      return null;
    }
    return _boosted ? LocationRate.active : LocationRate.normal;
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
          _update((s) => s.copyWith(myFix: () => fix));
          _publish();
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
    _current = next;
    state = AsyncData(next);
  }
}
