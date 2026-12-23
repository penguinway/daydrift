import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:web_socket_channel/io.dart';

import '../models/presence_models.dart';
import '../repositories/presence_repository.dart';

enum PresenceErrorKind {
  notConfigured,
  notRegistered,
  network,
  unauthorized,
  forbidden,
  rateLimited,

  /// 服务端不接受快照内容，通常是版本过旧。
  rejected,

  /// 服务端没有此接口，需要升级。
  unsupported,

  /// 服务端为这对配对保存的共享条目已达上限。
  storageFull,

  /// 同步请求超过服务端或代理允许的大小。
  tooLarge,
  server,
}

/// 同步操作失败，[message] 可直接展示给用户。
class PresenceException implements Exception {
  const PresenceException(this.kind, this.message);

  final PresenceErrorKind kind;
  final String message;

  @override
  String toString() => message;
}

sealed class SyncEvent {
  const SyncEvent();
}

/// 配对对象变化；为 null 表示未配对或凭证已失效。
class PairChanged extends SyncEvent {
  const PairChanged(this.partnerId);
  final String? partnerId;
}

class ConnectionChanged extends SyncEvent {
  const ConnectionChanged(this.connection);
  final SyncConnection connection;
}

class PartnerPresenceReceived extends SyncEvent {
  const PartnerPresenceReceived(this.snapshot);
  final PresenceSnapshot snapshot;
}

class PartnerViewingChanged extends SyncEvent {
  const PartnerViewingChanged(this.active);
  final bool active;
}

class MoodReceived extends SyncEvent {
  const MoodReceived(this.text);
  final String text;
}

class NudgeReceived extends SyncEvent {
  const NudgeReceived(this.kind);
  final NudgeKind kind;
}

/// 对方修改了共享的纪念日或心愿，需要拉取。
class SharedDataChanged extends SyncEvent {
  const SharedDataChanged();
}

/// 服务端是否接受行程。不支持时其余快照内容照常上报。
class TripSupportChanged extends SyncEvent {
  const TripSupportChanged(this.supported);
  final bool supported;
}

/// 与自建同步服务端通信，协议见 server/README.md。
///
/// 快照经 HTTP 上报，以 2xx 作为成功确认后才参与去重；WebSocket 只负责接收推送和发送即时信令。
class PresenceSyncService {
  PresenceSyncService(
    this._repository, {
    this.retryBase = const Duration(seconds: 2),
    this.invitePollInterval = const Duration(seconds: 3),
    this.now = DateTime.now,
  });

  /// 内容不变时的重发间隔，让对方看到的更新时间保持新鲜。
  static const heartbeatInterval = Duration(minutes: 5);
  static const _timeout = Duration(seconds: 10);

  /// 邀请码有效期 5 分钟，多留片刻以覆盖临期兑换。
  static const _inviteLifetime = Duration(minutes: 5, seconds: 15);

  final PresenceRepository _repository;
  final Duration retryBase;
  final Duration invitePollInterval;
  final DateTime Function() now;

  final _dio = Dio(BaseOptions(
    connectTimeout: _timeout,
    sendTimeout: _timeout,
    receiveTimeout: _timeout,
    // 不跟随重定向，避免令牌被带往其他地址。
    followRedirects: false,
  ));
  final _events = StreamController<SyncEvent>.broadcast();
  final _random = math.Random();

  PairCredentials? _credentials;
  Future<PairCredentials>? _registering;
  bool _disposed = false;

  /// 连接代次。每次建立或断开连接都递增，旧代次的回调一律作废。
  int _generation = 0;
  IOWebSocketChannel? _channel;
  SyncConnection _connection = SyncConnection.offline;
  Timer? _reconnectTimer;
  int _reconnectAttempts = 0;

  /// 配对代次。配对对象变化后，旧配对的上报结果不再生效。
  int _pairEpoch = 0;
  PresenceSnapshot? _desired;
  PresenceSnapshot? _acked;
  DateTime? _ackedAt;
  bool _flushing = false;
  Timer? _reportRetryTimer;
  int _reportAttempts = 0;

  /// 服务端拒收行程后，先以不带行程的内容上报，重连或强制上报时再试。
  bool _tripRejected = false;

  Timer? _inviteTimer;
  int _inviteRound = 0;

  bool _viewing = false;

  /// null 表示从未设置，空串表示已清除。
  String? _mood;

  Stream<SyncEvent> get events => _events.stream;
  PairCredentials? get credentials => _credentials;

  /// 配对每变化一次就递增，与同一对象重新配对也不会重复。
  int get pairEpoch => _pairEpoch;

  /// 读取本地凭证，不发起网络请求。
  Future<PairCredentials?> restore() async {
    _disconnect();
    return _credentials = await _repository.loadCredentials();
  }

  // === 配对 ===

  /// 设置服务器地址。设备令牌与服务器绑定，已配对时须先解除配对。
  Future<String> setServerUrl(String input) async {
    final String url;
    try {
      url = normalizeServerUrl(input);
    } on FormatException catch (e) {
      throw PresenceException(PresenceErrorKind.notConfigured, e.message);
    }
    final old = _credentials;
    if (old != null && old.serverUrl != url) {
      if (old.partnerId != null) {
        throw const PresenceException(
            PresenceErrorKind.forbidden, '请先解除配对，再更换服务器');
      }
      _stopInvitePolling();
      await _repository.saveCredentials(null);
      _credentials = null;
      // 旧服务器可能已经下线，注销仅尽力而为。
      _request('DELETE', '/api/device', auth: old).ignore();
    }
    await _repository.saveServerUrl(url);
    return url;
  }

  /// 生成邀请码，并在有效期内轮询对方是否已加入。
  Future<PairInvite> createInvite() async {
    final auth = await _ensureRegistered();
    final json = await _authorized('POST', '/api/pair/code', auth);
    final PairInvite invite;
    try {
      invite = PairInvite(
        code: json['code'] as String,
        expiresAt: DateTime.parse(json['expiresAt'] as String).toLocal(),
      );
    } catch (_) {
      throw _badResponse;
    }
    _pollInvite(auth);
    return invite;
  }

  Future<void> joinWithCode(String code) async {
    if (!RegExp(r'^\d{6}$').hasMatch(code)) {
      throw const PresenceException(PresenceErrorKind.forbidden, '请输入 6 位数字邀请码');
    }
    final auth = await _ensureRegistered();
    final Map<String, dynamic> json;
    try {
      json = await _authorized('POST', '/api/pair/join', auth, body: {'code': code});
    } on PresenceException catch (e) {
      if (e.kind != PresenceErrorKind.forbidden) rethrow;
      throw const PresenceException(PresenceErrorKind.forbidden, '邀请码错误或已过期');
    }
    if (json['partnerId'] is! String) throw _badResponse;
    await _applyPartner(auth, json['partnerId'] as String);
    unawaited(connect());
  }

  /// 双向解除配对，服务端同时清除双方快照。失败时保持原状并抛错。
  Future<void> unpair() async {
    final auth = _credentials;
    if (auth == null || auth.partnerId == null) return;
    try {
      await _authorized('DELETE', '/api/pair', auth);
    } on PresenceException catch (e) {
      // 对方已先解除，或令牌已失效。
      if (e.kind != PresenceErrorKind.forbidden &&
          e.kind != PresenceErrorKind.unauthorized) {
        rethrow;
      }
    }
    await _applyPartner(auth, null);
  }

  Future<PairCredentials> _ensureRegistered() {
    final existing = _credentials;
    if (existing != null) return Future.value(existing);
    return _registering ??= _register().whenComplete(() => _registering = null);
  }

  Future<PairCredentials> _register() async {
    final serverUrl = await _repository.loadServerUrl();
    if (serverUrl == null) {
      throw const PresenceException(PresenceErrorKind.notConfigured, '请先设置服务器地址');
    }
    final json = await _request('POST', '/api/devices', serverUrl: serverUrl);
    final deviceId = json['deviceId'];
    final token = json['token'];
    if (deviceId is! String || token is! String) throw _badResponse;
    final created =
        PairCredentials(serverUrl: serverUrl, deviceId: deviceId, token: token);
    await _repository.saveCredentials(created);
    return _credentials = created;
  }

  void _pollInvite(PairCredentials auth) {
    _stopInvitePolling();
    final round = _inviteRound;
    final elapsed = Stopwatch()..start();
    void schedule() {
      _inviteTimer = Timer(invitePollInterval, () async {
        String? partnerId;
        try {
          partnerId = await _fetchPartner(auth);
        } on PresenceException {
          // 下一轮再试。
        }
        if (round != _inviteRound || _disposed) return;
        if (partnerId != null) {
          await _applyPartner(auth, partnerId);
          unawaited(connect());
        } else if (elapsed.elapsed < _inviteLifetime) {
          schedule();
        }
      });
    }

    schedule();
  }

  void _stopInvitePolling() {
    _inviteRound++;
    _inviteTimer?.cancel();
  }

  Future<String?> _fetchPartner(PairCredentials auth) async {
    final json = await _authorized('GET', '/api/pair', auth);
    final partnerId = json['partnerId'];
    // 没有该字段说明响应并非来自同步服务端，不能据此认定已解绑。
    if (!json.containsKey('partnerId') || partnerId is! String?) throw _badResponse;
    return partnerId;
  }

  /// 更新配对对象；[auth] 已不是当前凭证时忽略。
  Future<void> _applyPartner(PairCredentials auth, String? partnerId) async {
    final current = _credentials;
    if (_disposed || current == null || current.token != auth.token) return;
    if (partnerId != null) _stopInvitePolling();
    if (current.partnerId == partnerId) return;
    final updated = current.withPartner(partnerId);
    _credentials = updated;
    _resetPairSession();
    _emit(PairChanged(partnerId));
    await _persist(updated);
  }

  /// 令牌被服务端吊销。
  Future<void> _revoke(PairCredentials auth) async {
    if (_disposed || _credentials?.token != auth.token) return;
    _credentials = null;
    _stopInvitePolling();
    _resetPairSession();
    _emit(const PairChanged(null));
    await _persist(null);
  }

  /// 配对关系以服务端为准，落盘失败时下次启动会重新核对，不影响当前会话。
  Future<void> _persist(PairCredentials? credentials) async {
    try {
      await _repository.saveCredentials(credentials);
    } catch (e) {
      debugPrint('保存配对信息失败：${e.runtimeType}');
    }
  }

  void _resetPairSession() {
    _disconnect();
    _pairEpoch++;
    _reportRetryTimer?.cancel();
    _reportAttempts = 0;
    _desired = null;
    _acked = null;
    _tripRejected = false;
    _mood = null;
  }

  // === 连接 ===

  /// 核对配对关系并建立连接。已在线或正在连接时不重复发起。
  Future<void> connect() async {
    final auth = _credentials;
    if (_disposed || auth == null || _connection != SyncConnection.offline) return;
    _reconnectTimer?.cancel();
    final generation = ++_generation;
    bool stale() => _disposed || generation != _generation;
    _setConnection(SyncConnection.connecting);

    IOWebSocketChannel? channel;
    try {
      final partnerId = await _fetchPartner(auth);
      if (stale()) return;
      if (partnerId != auth.partnerId) {
        // 会断开当前代次，再以新的配对关系重新连接。
        await _applyPartner(auth, partnerId);
        return unawaited(connect());
      }
      if (partnerId == null) return _setConnection(SyncConnection.offline);

      channel = IOWebSocketChannel.connect(
        _socketUri(auth.serverUrl),
        headers: {'Authorization': 'Bearer ${auth.token}'},
        pingInterval: const Duration(seconds: 30),
        connectTimeout: _timeout,
      );
      await channel.ready;
    } catch (_) {
      if (!stale()) _connectionLost();
      return;
    }
    if (stale()) {
      channel.sink.close().ignore();
      return;
    }

    _channel = channel;
    _reconnectAttempts = 0;
    channel.stream.listen(
      (data) {
        if (!stale()) _onMessage(data);
      },
      onDone: () {
        if (!stale()) _connectionLost();
      },
      onError: (_) {
        if (!stale()) _connectionLost();
      },
      cancelOnError: true,
    );
    _setConnection(SyncConnection.online);
    if (_viewing) _send('viewer_active', {'active': true});
    _sendMood();
    // 离线期间服务端可能已清空快照，重连后总是重报一次。
    _acked = null;
    _tripRejected = false;
    unawaited(_flush());
  }

  /// 回到前台或网络恢复时调用，跳过剩余的退避等待。
  void retryNow() {
    unawaited(connect());
    unawaited(_flush());
  }

  static Uri _socketUri(String serverUrl) {
    final base = Uri.parse(serverUrl);
    return base.replace(
      scheme: base.isScheme('https') ? 'wss' : 'ws',
      path: '${base.path}/ws',
    );
  }

  void _disconnect() {
    _generation++;
    _reconnectTimer?.cancel();
    _reconnectAttempts = 0;
    _channel?.sink.close().ignore();
    _channel = null;
    _setConnection(SyncConnection.offline);
  }

  void _connectionLost() {
    final attempts = _reconnectAttempts;
    _disconnect();
    if (_credentials?.partnerId == null) return;
    _reconnectAttempts = attempts + 1;
    _reconnectTimer = Timer(_backoff(attempts), connect);
  }

  /// 指数退避并加入抖动，封顶为基数的 32 倍。
  Duration _backoff(int attempts) =>
      retryBase * ((1 << math.min(attempts, 5)) * (0.75 + _random.nextDouble() / 2));

  void _setConnection(SyncConnection value) {
    if (_connection == value) return;
    final wasOnline = _connection == SyncConnection.online;
    _connection = value;
    // 断线后收不到对方离开的信令，按已离开处理。
    if (wasOnline) _emit(const PartnerViewingChanged(false));
    _emit(ConnectionChanged(value));
  }

  void _onMessage(Object? raw) {
    if (raw is! String) return;
    try {
      final message = jsonDecode(raw) as Map<String, dynamic>;
      final type = message['type'];
      if (type == 'error') {
        debugPrint('同步服务端拒绝了消息：${message['error']}');
        return;
      }
      final data = message['data'] as Map<String, dynamic>;
      switch (type) {
        case 'presence_update':
          _emit(PartnerPresenceReceived(PresenceSnapshot.fromWire(data)));
        case 'viewer_active':
          final active = data['active'] as bool;
          _emit(PartnerViewingChanged(active));
          // 心情不做离线补发，对方打开页面时再送一次。
          if (active) _sendMood();
        case 'mood':
          _emit(MoodReceived(data['text'] as String));
        case 'nudge':
          _emit(NudgeReceived(NudgeKind.values.byName(data['kind'] as String)));
        case 'sync':
          _emit(const SharedDataChanged());
      }
    } catch (e) {
      // 单条消息异常不影响连接；只记录类型，避免位置等内容进入日志。
      debugPrint('忽略无法解析的同步消息：${e.runtimeType}');
    }
  }

  // === 即时信令 ===

  /// 声明是否正在查看对方，重连后自动重新声明。
  void setViewing(bool viewing) {
    if (_viewing == viewing) return;
    _viewing = viewing;
    _send('viewer_active', {'active': viewing});
  }

  /// 设置心情气泡，空串表示清除。离线时保留，连上后发送。返回实际发送的文本。
  String setMood(String text) {
    final clean = cleanWireText(text, 80);
    _mood = clean;
    _sendMood();
    return clean;
  }

  void _sendMood() {
    final mood = _mood;
    if (mood != null) _send('mood', {'text': mood});
  }

  /// 心跳或戳一下只在在线时有意义，离线直接抛错。
  void sendNudge(NudgeKind kind) {
    if (!_send('nudge', {'kind': kind.name})) {
      throw const PresenceException(PresenceErrorKind.network, '当前未连接，稍后再试');
    }
  }

  bool _send(String type, Map<String, dynamic> data) {
    final channel = _channel;
    if (channel == null) return false;
    channel.sink.add(jsonEncode({'type': type, 'data': data}));
    return true;
  }

  // === 快照上报 ===

  /// 提交最新快照。请求串行发送、只保留最新一份，与上次成功内容相同则跳过。
  /// [force] 绕过去重，并重新尝试此前被拒收的行程。
  void report(PresenceSnapshot snapshot, {bool force = false}) {
    if (_credentials?.partnerId == null) return;
    if (force) {
      _acked = null;
      _tripRejected = false;
    }
    _desired = snapshot;
    unawaited(_flush());
  }

  bool _needsReport(PresenceSnapshot snapshot) =>
      !snapshot.sameContent(_acked) ||
      now().difference(_ackedAt!).abs() >= heartbeatInterval;

  Future<void> _flush() async {
    if (_flushing) return;
    _flushing = true;
    _reportRetryTimer?.cancel();
    // 行程被拒后正在用不带行程的内容确认，确认成功才能断定是行程的问题。
    var probing = false;
    try {
      while (!_disposed) {
        final auth = _credentials;
        final desired = _desired;
        if (auth?.partnerId == null || desired == null) return;
        final snapshot =
            probing || _tripRejected ? desired.withoutTrip() : desired;
        if (!_needsReport(snapshot)) {
          if (probing && desired.trip != null) _rejectTrip();
          return;
        }
        final epoch = _pairEpoch;
        try {
          await _authorized('POST', '/api/presence', auth!,
              body: snapshot.toWire(now()));
        } on PresenceException catch (e) {
          // 销毁会中断在途请求，此后不能再安排重试。
          if (_disposed) return;
          // 配对已变化时，失败与当前会话无关，继续处理新的快照。
          if (epoch != _pairEpoch) {
            probing = false;
            continue;
          }
          if (e.kind == PresenceErrorKind.rejected && snapshot.trip != null) {
            probing = true;
            continue;
          }
          if (e.kind == PresenceErrorKind.forbidden) {
            // 可能已被对方解绑，重新核对配对关系。
            _disconnect();
            unawaited(connect());
            return;
          }
          _reportRetryTimer = Timer(_backoff(_reportAttempts++), _flush);
          return;
        }
        if (_disposed) return;
        if (epoch != _pairEpoch) {
          probing = false;
          continue;
        }
        _reportAttempts = 0;
        _acked = snapshot;
        _ackedAt = now();
        if (probing) {
          probing = false;
          if (desired.trip != null) _rejectTrip();
        } else if (snapshot.trip != null) {
          _emit(const TripSupportChanged(true));
        }
      }
    } finally {
      _flushing = false;
    }
  }

  // === 共享数据 ===

  /// 同步双方共享的纪念日与心愿，协议见 server/README.md 的 POST /api/sync。
  ///
  /// 返回服务端响应和发起时的配对对象。调用方须自行核对 [pairEpoch]，丢弃旧配对的结果。
  Future<({Map<String, dynamic> json, String partnerId})> syncShared(
    Map<String, dynamic> body,
  ) async {
    final auth = _credentials;
    final partnerId = auth?.partnerId;
    if (auth == null || partnerId == null) {
      throw const PresenceException(PresenceErrorKind.forbidden, '尚未配对');
    }
    final epoch = _pairEpoch;
    try {
      final json = await _authorized('POST', '/api/sync', auth, body: body);
      return (json: json, partnerId: partnerId);
    } on PresenceException catch (e) {
      if (e.kind == PresenceErrorKind.forbidden &&
          !_disposed &&
          epoch == _pairEpoch) {
        // 可能已被对方解绑，重新核对配对关系。
        _disconnect();
        unawaited(connect());
      }
      rethrow;
    }
  }

  void _rejectTrip() {
    _tripRejected = true;
    _emit(const TripSupportChanged(false));
  }

  // === HTTP ===

  static const _badResponse =
      PresenceException(PresenceErrorKind.server, '服务器响应异常，请检查地址');

  /// 携带令牌请求；令牌失效时清除本地凭证。
  Future<Map<String, dynamic>> _authorized(
    String method,
    String path,
    PairCredentials auth, {
    Object? body,
  }) async {
    try {
      return await _request(method, path, auth: auth, body: body);
    } on PresenceException catch (e) {
      if (e.kind == PresenceErrorKind.unauthorized) await _revoke(auth);
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    PairCredentials? auth,
    String? serverUrl,
    Object? body,
  }) async {
    try {
      final response = await _dio.request<Object?>(
        '${auth?.serverUrl ?? serverUrl}$path',
        data: body,
        options: Options(
          method: method,
          contentType: body == null ? null : Headers.jsonContentType,
          headers: {if (auth != null) 'Authorization': 'Bearer ${auth.token}'},
        ),
      );
      final data = response.data;
      if (data is! Map<String, dynamic>) throw _badResponse;
      return data;
    } on DioException catch (e) {
      throw _translate(e);
    }
  }

  static const _syncUnsupported = PresenceException(
      PresenceErrorKind.unsupported, '服务端需要升级，才能同步纪念日和心愿');

  static PresenceException _translate(DioException e) {
    final response = e.response;
    if (response == null) {
      return const PresenceException(PresenceErrorKind.network, '无法连接服务器，请检查网络');
    }
    final body = response.data;
    final error = body is Map ? body['error'] : null;
    return switch (response.statusCode) {
      // 只认服务端自己的错误体，避免代理或网关的 401 误删令牌。
      401 when error == 'unauthorized' => const PresenceException(
          PresenceErrorKind.unauthorized, '设备凭证已失效，请重新配对'),
      403 when error == 'forbidden' =>
        const PresenceException(PresenceErrorKind.forbidden, '当前配对状态不允许此操作'),
      400 when error == 'invalid_presence' => const PresenceException(
          PresenceErrorKind.rejected, '服务端不支持此内容，请升级服务端'),
      // v2.1.0 不认识新的请求字段，返回 invalid_sync；更早的服务端没有此接口，
      // 会先因请求体非空返回 unexpected_body，走不到 404。
      400
          when error == 'invalid_sync' ||
              (error == 'unexpected_body' &&
                  e.requestOptions.path.endsWith('/api/sync')) =>
        _syncUnsupported,
      404 when error == 'not_found' => _syncUnsupported,
      // 可能来自代理，不看错误体。
      413 when e.requestOptions.path.endsWith('/api/sync') =>
        const PresenceException(
            PresenceErrorKind.tooLarge, '同步内容超过服务器允许的大小'),
      507 when error == 'storage_full' => const PresenceException(
          PresenceErrorKind.storageFull, '共享的纪念日和心愿太多，服务器已存不下'),
      429 => const PresenceException(
          PresenceErrorKind.rateLimited, '操作太频繁，请一分钟后再试'),
      _ => _badResponse,
    };
  }

  void _emit(SyncEvent event) {
    if (!_disposed) _events.add(event);
  }

  void dispose() {
    if (_disposed) return;
    _disconnect();
    _stopInvitePolling();
    _reportRetryTimer?.cancel();
    _disposed = true;
    _dio.close(force: true);
    _events.close();
  }
}

/// 陪伴看台的运行状态。
class CompanionState {
  const CompanionState({this.running = false, this.pausedUntil});

  final bool running;
  final DateTime? pausedUntil;

  factory CompanionState.fromMap(Map<Object?, Object?> map) {
    final until = map['pausedUntil'] as int?;
    return CompanionState(
      running: map['running'] == true,
      pausedUntil:
          until == null ? null : DateTime.fromMillisecondsSinceEpoch(until),
    );
  }
}

/// Android 原生 presence 通道，方法说明见 MainActivity.kt 中的 PresenceChannel。
///
/// 原生侧不可用时各方法返回 null 或 false，不抛错。
class CompanionChannel {
  CompanionChannel() {
    _channel.setMethodCallHandler((call) async {
      final map = call.arguments as Map<Object?, Object?>;
      switch (call.method) {
        case 'onDevicePresence':
          _presence.add(DevicePresence.fromMap(map));
        case 'onCompanionState':
          _states.add(CompanionState.fromMap(map));
      }
    });
  }

  static const _channel = MethodChannel('com.ufomiao.love_time/presence');

  final _presence = StreamController<DevicePresence>.broadcast();
  final _states = StreamController<CompanionState>.broadcast();

  Stream<DevicePresence> get presence => _presence.stream;
  Stream<CompanionState> get states => _states.stream;

  Future<DevicePresence?> getDevicePresence() async {
    final map = await _invoke<Map<Object?, Object?>>('getDevicePresence');
    return map == null ? null : DevicePresence.fromMap(map);
  }

  /// 仅在选择敏感应用时查询，按显示名称排序，键为包名。
  Future<Map<String, String>?> getLaunchableApps() async {
    final map = await _invoke<Map<Object?, Object?>>('getLaunchableApps');
    return map?.cast<String, String>();
  }

  Future<String?> getAppName(String package) =>
      _invoke<String>('getAppName', package);

  Future<CompanionState?> getState() => _state('getCompanionState');

  Future<CompanionState?> pause(Duration duration) =>
      _state('pauseCompanion', {'durationMs': duration.inMilliseconds});

  Future<CompanionState?> resume() => _state('resumeCompanion');

  /// 系统是否接受启动请求；应用在后台时 Android 12+ 会拒绝。
  Future<bool> start({required String title, required String text}) async =>
      await _invoke<bool>('startCompanion', {'title': title, 'text': text}) ?? false;

  Future<void> stop() => _invoke<void>('stopCompanion');

  Future<void> updateSummary(String text) =>
      _invoke<bool>('updateCompanion', {'text': text});

  /// [boostFor] 非空时升频，到期后原生侧自动回落。
  Future<void> setMode({Duration? boostFor}) => _invoke<bool>('setCompanionMode', {
        'mode': boostFor == null ? 'normal' : 'active',
        'durationMs': ?boostFor?.inMilliseconds,
      });

  /// 守护权限自检：usageAccess、notifications、fineLocation、coarseLocation、
  /// locationServiceEnabled、ignoringBatteryOptimizations。
  Future<Map<String, bool>> checkPermissions() async {
    final map = await _invoke<Map<Object?, Object?>>('checkPermissions');
    return map?.cast<String, bool>() ?? const {};
  }

  /// [type] 可为 usageAccess、notifications、locationService、batteryOptimization，
  /// 其他值打开应用详情页。
  Future<bool> openPermissionSettings(String type) async =>
      await _invoke<bool>('openPermissionSettings', {'type': type}) ?? false;

  Future<CompanionState?> _state(String method, [Object? arguments]) async {
    final map = await _invoke<Map<Object?, Object?>>(method, arguments);
    return map == null ? null : CompanionState.fromMap(map);
  }

  Future<T?> _invoke<T>(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on PlatformException catch (e) {
      debugPrint('原生接口 $method 失败：${e.code}');
    } on MissingPluginException {
      debugPrint('原生接口 $method 不可用');
    }
    return null;
  }

  void dispose() {
    _channel.setMethodCallHandler(null);
    _presence.close();
    _states.close();
  }
}
