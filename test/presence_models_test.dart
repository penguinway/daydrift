import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:love_time/models/presence_models.dart';
import 'package:love_time/providers/presence_provider.dart';
import 'package:love_time/repositories/presence_repository.dart';
import 'package:love_time/services/location_engine.dart';
import 'package:love_time/services/presence_sync_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _beijing = LatLng(39.915, 116.404);
const _token = 'test-token';

const _home = SemanticPlace(
  id: 'home',
  kind: PlaceKind.home,
  name: '家',
  point: _beijing,
);

LocationFix _fix(LatLng point, {double? accuracy = 20}) =>
    LocationFix(point: point, accuracy: accuracy, timestamp: DateTime(2026));

Trip _trip({DateTime? startedAt, Duration eta = const Duration(minutes: 30)}) {
  final start = (startedAt ?? DateTime.utc(2026)).toUtc();
  return Trip(
    id: 'trip-1',
    status: TripStatus.active,
    destination: '家',
    startedAt: start,
    etaAt: start.add(eta),
  );
}

final _wechat = DevicePresence(
  screen: ScreenState.on,
  packageName: 'com.tencent.mm',
  appName: '微信',
  appSince: DateTime(2026, 1, 1, 12),
  battery: 80,
  charging: false,
  silent: true,
  headphones: true,
);

/// 最小同步服务端，按 server/README.md 的路径、鉴权头与消息格式应答。
class _FakeServer {
  _FakeServer._(this._http);

  static Future<_FakeServer> start() async {
    final server = _FakeServer._(await HttpServer.bind('127.0.0.1', 0));
    server._http.listen(server._handle);
    return server;
  }

  final HttpServer _http;
  String? partnerId = 'partner-1';
  final presence = <Map<String, dynamic>>[];
  final messages = <Map<String, dynamic>>[];
  final sockets = <WebSocket>[];
  var registrations = 0;

  /// 依次用于 /api/presence 的状态码，用完后返回 200。
  final presenceStatuses = <int>[];

  /// 非空时，每个 /api/presence 响应都等待它完成。
  Completer<void>? presenceGate;
  bool revoked = false;
  bool gateway401 = false;

  /// 模拟尚不认识 trip 的旧服务端。
  bool rejectsTrip = false;

  String get url => 'http://127.0.0.1:${_http.port}';

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.toString();
    final body = await utf8.decodeStream(request);
    void reply(int status, Object json) {
      request.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(json));
      request.response.close().ignore();
    }

    if (path == '/api/devices') {
      registrations++;
      return reply(201, {'deviceId': 'me', 'token': _token});
    }
    if (gateway401) return reply(401, {'message': 'proxy'});
    if (revoked || request.headers.value('authorization') != 'Bearer $_token') {
      return reply(401, {'error': 'unauthorized'});
    }
    switch ('${request.method} $path') {
      case 'GET /ws':
        final socket = await WebSocketTransformer.upgrade(request);
        sockets.add(socket);
        socket.listen((data) =>
            messages.add(jsonDecode(data as String) as Map<String, dynamic>));
      case 'GET /api/pair':
        reply(200, {'partnerId': partnerId});
      case 'DELETE /api/pair':
        partnerId = null;
        reply(200, {'ok': true});
      case 'POST /api/pair/code':
        reply(200, {'code': '012345', 'expiresAt': '2030-01-01T00:00:00.000Z'});
      case 'POST /api/pair/join':
        if ((jsonDecode(body) as Map)['code'] != '012345') {
          return reply(403, {'error': 'forbidden'});
        }
        partnerId = 'partner-1';
        reply(200, {'partnerId': partnerId});
      case 'POST /api/presence':
        presence.add(jsonDecode(body) as Map<String, dynamic>);
        await presenceGate?.future;
        if (rejectsTrip && presence.last.containsKey('trip')) {
          return reply(400, {'error': 'invalid_presence'});
        }
        final status = presenceStatuses.isEmpty ? 200 : presenceStatuses.removeAt(0);
        reply(status, status == 200 ? {'ok': true} : {'error': 'internal_error'});
      default:
        reply(404, {'error': 'not_found'});
    }
  }

  void push(String type, Map<String, dynamic> data) =>
      sockets.last.add(jsonEncode({'type': type, 'data': data}));

  Future<void> stop() async {
    for (final socket in sockets) {
      socket.close().ignore();
    }
    await _http.close(force: true);
  }
}

class _FakeLocationEngine implements LocationEngine {
  LocationAccess access = LocationAccess.granted;
  final rates = <LocationRate>[];
  StreamController<LocationFix>? active;

  @override
  Future<LocationAccess> checkAccess() async => access;

  @override
  Future<LocationAccess> requestAccess() async => access;

  @override
  Stream<LocationFix> watch(LocationRate rate) {
    expect(active, isNull, reason: '旧订阅未取消就启动了新的定位');
    rates.add(rate);
    late final StreamController<LocationFix> controller;
    controller = StreamController(onCancel: () {
      if (identical(active, controller)) active = null;
    });
    return (active = controller).stream;
  }
}

/// 轮询等待异步链路达到预期状态。
Future<void> _until(bool Function() condition, String reason) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('等待超时：$reason');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 80));

void _mockPrefs(String serverUrl, {String? partnerId, bool registered = true}) {
  SharedPreferences.setMockInitialValues({
    'server_url': serverUrl,
    if (registered)
      'presence_credentials': jsonEncode(PairCredentials(
        serverUrl: serverUrl,
        deviceId: 'me',
        token: _token,
        partnerId: partnerId,
      ).toJson()),
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('坐标纠偏', () {
    test('WGS84 转 GCJ-02 与公开参考值一致', () {
      final gcj = ChinaCoordinates.wgs84ToGcj02(_beijing);
      expect(gcj.latitude, closeTo(39.91640428150164, 1e-9));
      expect(gcj.longitude, closeTo(116.41024449916938, 1e-9));
    });

    test('GCJ-02 可还原为 WGS84', () {
      for (final point in const [
        _beijing,
        LatLng(31.2304, 121.4737),
        LatLng(22.5431, 114.0579),
        LatLng(43.8256, 87.6168),
      ]) {
        final restored = ChinaCoordinates.gcj02ToWgs84(
          ChinaCoordinates.wgs84ToGcj02(point),
        );
        expect(distanceBetween(restored, point), lessThan(0.01));
      }
    });

    test('境外坐标不加偏', () {
      const paris = LatLng(48.8566, 2.3522);
      expect(ChinaCoordinates.wgs84ToGcj02(paris), paris);
      expect(ChinaCoordinates.gcj02ToWgs84(paris), paris);
    });

    test('切换底图时只有 GCJ-02 底图做换算', () {
      expect(MapTileSource.osm.toMap(_beijing), _beijing);
      final onAmap = MapTileSource.amap.toMap(_beijing);
      expect(distanceBetween(onAmap, _beijing), greaterThan(300));
      expect(
        distanceBetween(MapTileSource.amap.fromMap(onAmap), _beijing),
        lessThan(0.01),
      );
    });
  });

  group('距离与语义驻留点', () {
    test('计算球面距离', () {
      const shanghai = LatLng(31.2304, 121.4737);
      expect(distanceBetween(_beijing, _beijing), 0);
      expect(distanceBetween(_beijing, shanghai), closeTo(1067000, 5000));
    });

    test('距离文案考虑定位误差', () {
      expect(formatDistance(20), '就在身边');
      expect(formatDistance(324), '320 米');
      expect(formatDistance(998), '1.0 公里');
      expect(formatDistance(12340), '12.3 公里');
      expect(formatDistance(300000), '300 公里');
      expect(formatDistance(10, uncertainty: 1020), '2 公里内');
      expect(formatDistance(200, uncertainty: 350), '400 米内');
    });

    test('匹配半径内最近的驻留点', () {
      const company = SemanticPlace(
        id: 'company',
        kind: PlaceKind.company,
        name: '公司',
        point: LatLng(39.9155, 116.404),
      );
      final places = [_home, company];
      expect(matchPlace(_fix(_beijing), places)?.id, 'home');
      expect(matchPlace(_fix(const LatLng(39.9154, 116.404)), places)?.id, 'company');
      expect(matchPlace(_fix(const LatLng(39.93, 116.404)), places), isNull);
    });

    test('精度过低时不判断驻留点', () {
      expect(matchPlace(_fix(_beijing, accuracy: 2000), [_home]), isNull);
    });
  });

  group('隐私过滤', () {
    Map<String, dynamic> wire(PresenceSettings settings, {DevicePresence? device}) =>
        PresenceSnapshot.compose(
          settings: settings,
          device: device ?? _wechat,
          fix: _fix(const LatLng(39.91512, 116.40434)),
          place: _home,
        ).toWire(DateTime(2026, 1, 1, 12, 1));

    test('精确：完整字段与服务端协议一致', () {
      expect(
        wire(const PresenceSettings(
          locationPrivacy: PrivacyLevel.exact,
          appPrivacy: PrivacyLevel.exact,
        )),
        {
          'latitude': 39.91512,
          'longitude': 116.40434,
          'accuracy': 20.0,
          'place': '家',
          'packageName': 'com.tencent.mm',
          'appName': '微信',
          'durationSeconds': 60,
          'screenOn': true,
          'locked': false,
          'battery': 80,
          'charging': false,
          'silent': true,
          'headphones': true,
          'paused': false,
        },
      );
    });

    test('模糊：坐标落到约 1 公里网格，应用只剩分类', () {
      final data = wire(const PresenceSettings());
      expect(data['latitude'], 39.92);
      expect(data['longitude'], 116.4);
      expect(data['accuracy'], 1000);
      expect(data['appName'], '聊天');
      expect(data, isNot(contains('packageName')));
    });

    test('隐藏：不含任何位置或应用字段', () {
      final data = wire(const PresenceSettings(
        locationPrivacy: PrivacyLevel.hidden,
        appPrivacy: PrivacyLevel.hidden,
      ));
      for (final key in [
        'latitude', 'longitude', 'accuracy', 'place',
        'packageName', 'appName', 'durationSeconds', //
      ]) {
        expect(data, isNot(contains(key)));
      }
      expect(data['battery'], 80);
    });

    test('黑名单应用在任何可见粒度下都脱敏', () {
      const alipay = DevicePresence(
        packageName: 'com.eg.android.AlipayGphone',
        appName: '支付宝',
      );
      for (final level in [PrivacyLevel.exact, PrivacyLevel.fuzzy]) {
        final data = wire(PresenceSettings(appPrivacy: level), device: alipay);
        expect(data['appName'], PresenceSnapshot.maskedAppName);
        expect(data, isNot(contains('packageName')));
        expect(data, isNot(contains('durationSeconds')));
      }
      expect(
        wire(const PresenceSettings(appPrivacy: PrivacyLevel.hidden), device: alipay),
        isNot(contains('appName')),
      );
    });

    test('暂停快照只含 paused', () {
      expect(PresenceSnapshot.pausedSnapshot.toWire(DateTime.now()), {'paused': true});
    });

    test('文本清理控制字符且不截断表情', () {
      expect(cleanWireText(' 你好\n世界 ', 80), '你好 世界');
      expect(cleanWireText('${'a' * 79}😀', 80), 'a' * 79);
    });
  });

  group('状态模型', () {
    test('对方快照可解析，停留时长在失联后停止累加', () {
      final snapshot = PresenceSnapshot.fromWire({
        'latitude': 31,
        'longitude': 121.5,
        'appName': '听音乐',
        'durationSeconds': 60,
        'battery': null,
        'updatedAt': '2026-01-01T12:00:00.000Z',
      });
      final updatedAt = DateTime.utc(2026, 1, 1, 12);
      expect(snapshot.point, const LatLng(31, 121.5));
      expect(snapshot.appSemantics!.category, AppCategory.music);
      expect(
        snapshot.appDuration(updatedAt.add(const Duration(minutes: 1))),
        const Duration(minutes: 2),
      );
      expect(
        snapshot.appDuration(updatedAt.add(const Duration(hours: 5))),
        const Duration(minutes: 7),
      );
    });

    test('保留常见应用的语义映射', () {
      expect(AppSemantics.of(packageName: 'com.tencent.mobileqq').emoji, '🐧');
      expect(AppSemantics.of(packageName: 'com.MobileTicket').emoji, '🚄');
      expect(AppSemantics.of(appName: '某某音乐').category, AppCategory.music);
      expect(AppSemantics.of(packageName: 'x.y', appName: '未知').emoji, '📱');
    });

    test('解析原生快照', () {
      final device = DevicePresence.fromMap({
        'screenState': 'on',
        'foregroundApp': {
          'packageName': 'tv.danmaku.bili',
          'appName': '哔哩哔哩',
          'since': 1767268800000,
          'durationMs': 1000,
        },
        'battery': {'level': 42, 'charging': true},
        'audio': {'ringerMode': 'vibrate', 'mediaMuted': false, 'headphones': 'bluetooth'},
        'usagePermission': true,
        'timestamp': 1767268801000,
      });
      expect(device.screen, ScreenState.on);
      expect(device.appSince!.millisecondsSinceEpoch, 1767268800000);
      expect(device.battery, 42);
      expect(device.silent, isFalse);
      expect(device.headphones, isTrue);
    });
  });

  group('本地存储', () {
    test('设置可往返保存，未知粒度按隐藏处理', () async {
      SharedPreferences.setMockInitialValues({});
      final repository = PresenceRepository();
      await repository.saveSettings(const PresenceSettings(
        locationPrivacy: PrivacyLevel.exact,
        blockedPackages: {'a.b'},
        places: [_home],
      ));
      final loaded = await repository.loadSettings();
      expect(loaded.locationPrivacy, PrivacyLevel.exact);
      expect(loaded.blockedPackages, {'a.b'});
      expect(loaded.places.single.point, _beijing);
      expect(PrivacyLevel.parse('unknown'), PrivacyLevel.hidden);
    });

    test('设置损坏时抛错，不回退到默认粒度', () async {
      SharedPreferences.setMockInitialValues({'presence_settings': '{'});
      await expectLater(PresenceRepository().loadSettings(), throwsFormatException);
    });

    test('过期的暂停视为未暂停', () async {
      SharedPreferences.setMockInitialValues({});
      final repository = PresenceRepository();
      await repository.savePausedUntil(DateTime.now().add(const Duration(hours: 1)));
      expect(await repository.loadPausedUntil(), isNotNull);
      await repository.savePausedUntil(DateTime(2020));
      expect(await repository.loadPausedUntil(), isNull);
    });

    test('公网地址必须使用 https', () {
      expect(normalizeServerUrl(' https://a.example.com/ '), 'https://a.example.com');
      expect(normalizeServerUrl('http://192.168.1.2:3000'), 'http://192.168.1.2:3000');
      for (final url in ['http://a.example.com', 'http://8.8.8.8', 'a.example.com', 'https://u:p@a.com']) {
        expect(() => normalizeServerUrl(url), throwsFormatException, reason: url);
      }
    });
  });

  group('同步服务', () {
    late _FakeServer server;
    late PresenceSyncService sync;
    late List<SyncEvent> events;

    setUp(() async {
      // flutter_test 默认拦截 HttpClient，这里需要访问回环地址上的真实服务。
      HttpOverrides.global = null;
      server = await _FakeServer.start();
      _mockPrefs(server.url, partnerId: 'partner-1');
      sync = PresenceSyncService(
        PresenceRepository(),
        retryBase: const Duration(milliseconds: 20),
        invitePollInterval: const Duration(milliseconds: 20),
      );
      events = [];
      sync.events.listen(events.add);
    });

    tearDown(() async {
      sync.dispose();
      await server.stop();
    });

    Future<void> goOnline() async {
      await sync.restore();
      await sync.connect();
      await _until(() => server.sockets.isNotEmpty, '建立连接');
    }

    test('成功后才去重，失败会重试', () async {
      await goOnline();
      server.presenceStatuses.add(500);
      const snapshot = PresenceSnapshot(battery: 50);
      sync.report(snapshot);
      await _until(() => server.presence.length == 2, '失败后重试');
      await _settle();
      sync.report(const PresenceSnapshot(battery: 50));
      await _settle();
      expect(server.presence, hasLength(2));
      sync.report(const PresenceSnapshot(battery: 49));
      await _until(() => server.presence.length == 3, '内容变化后上报');
    });

    test('旧服务端拒收行程时给出提示，普通快照照常上报', () async {
      await goOnline();
      server.rejectsTrip = true;
      final trip = _trip();
      sync.report(PresenceSnapshot(battery: 50, trip: trip));
      await _until(() => events.whereType<TripSupportChanged>().isNotEmpty, '识别旧服务端');
      expect(events.whereType<TripSupportChanged>().single.supported, isFalse);
      expect(server.presence.last, {'battery': 50, 'paused': false});

      // 已知不支持后不再携带行程，内容未变也不重复上报。
      final count = server.presence.length;
      sync.report(PresenceSnapshot(battery: 50, trip: trip.withRemaining(100)));
      await _settle();
      expect(server.presence, hasLength(count));
      sync.report(PresenceSnapshot(battery: 49, trip: trip));
      await _until(() => server.presence.length == count + 1, '普通内容照常上报');
      expect(server.presence.last, {'battery': 49, 'paused': false});

      // 服务端升级后，强制上报会重新尝试。
      server.rejectsTrip = false;
      sync.report(PresenceSnapshot(battery: 49, trip: trip), force: true);
      await _until(() => events.whereType<TripSupportChanged>().length == 2, '恢复支持');
      expect(events.whereType<TripSupportChanged>().last.supported, isTrue);
      expect(server.presence.last['trip'], trip.toWire());
    });

    test('内容已被确认过时，加上行程被拒也能识别', () async {
      await goOnline();
      server.rejectsTrip = true;
      sync.report(const PresenceSnapshot(battery: 50));
      await _until(() => server.presence.length == 1, '普通上报');
      await _settle();
      sync.report(PresenceSnapshot(battery: 50, trip: _trip()));
      await _until(() => events.whereType<TripSupportChanged>().isNotEmpty, '识别旧服务端');
      expect(events.whereType<TripSupportChanged>().single.supported, isFalse);
    });

    test('上报串行且只保留最新一份', () async {
      await goOnline();
      final gate = server.presenceGate = Completer<void>();
      sync.report(const PresenceSnapshot(battery: 50));
      await _until(() => server.presence.length == 1, '首个上报');
      sync.report(const PresenceSnapshot(battery: 49));
      sync.report(PresenceSnapshot.pausedSnapshot);
      await _settle();
      expect(server.presence, hasLength(1));
      gate.complete();
      await _until(() => server.presence.length == 2, '最新一份');
      await _settle();
      expect(server.presence.last, {'paused': true});
    });

    test('收发即时信令，重连后重新声明查看状态和心情', () async {
      await goOnline();
      sync.setViewing(true);
      sync.setMood('想你');
      sync.sendNudge(NudgeKind.poke);
      await _until(() => server.messages.length == 3, '发送信令');
      expect(server.messages, [
        {'type': 'viewer_active', 'data': {'active': true}},
        {'type': 'mood', 'data': {'text': '想你'}},
        {'type': 'nudge', 'data': {'kind': 'poke'}},
      ]);

      server.push('presence_update', {'battery': 'bad', 'updatedAt': 'x'});
      server.push('viewer_active', {'active': true});
      server.push('nudge', {'kind': 'heartbeat'});
      await _until(() => events.whereType<NudgeReceived>().isNotEmpty, '收到心跳');
      expect(events.whereType<PartnerPresenceReceived>(), isEmpty);
      // 对方打开页面时补送一次心情。
      await _until(() => server.messages.length == 4, '补送心情');

      server.messages.clear();
      await server.sockets.last.close();
      await _until(() => server.sockets.length == 2, '自动重连');
      await _until(() => server.messages.length == 2, '重新声明');
      expect(server.messages.map((m) => m['type']), ['viewer_active', 'mood']);
      expect(events.whereType<PartnerViewingChanged>().last.active, isFalse);
    });

    test('并发连接只保留一条，销毁后不再重连', () async {
      await sync.restore();
      await Future.wait([sync.connect(), sync.connect(), sync.connect()]);
      await _settle();
      expect(server.sockets, hasLength(1));
      sync.dispose();
      await _settle();
      expect(server.sockets, hasLength(1));
      expect(server.sockets.single.closeCode, isNotNull);
    });

    test('上报途中销毁，不会残留重试定时器', () async {
      // 用远大于其他计时器的退避时长，从区域内的计时器中辨认出重试定时器。
      const retryBase = Duration(hours: 10);
      final retries = <Timer>[];
      await runZoned(
        () async {
          final service =
              PresenceSyncService(PresenceRepository(), retryBase: retryBase);
          await service.restore();

          // 对照：未销毁时上报失败会安排重试，销毁时取消。
          server.presenceStatuses.add(500);
          service.report(const PresenceSnapshot(battery: 50));
          await _until(() => retries.length == 1, '安排重试');

          final gate = server.presenceGate = Completer<void>();
          service.report(const PresenceSnapshot(battery: 49));
          await _until(() => server.presence.length == 2, '请求在途');
          service.dispose();
          await _settle();
          gate.complete();
          await _settle();
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            if (duration > retryBase ~/ 2) retries.add(timer);
            return timer;
          },
        ),
      );
      addTearDown(() {
        for (final timer in retries) {
          timer.cancel();
        }
      });
      expect(retries, hasLength(1));
      expect(retries.single.isActive, isFalse);
    });

    test('连接途中解绑，不会留下旧连接', () async {
      await sync.restore();
      final connecting = sync.connect();
      await sync.unpair();
      await connecting;
      await _settle();
      expect(server.sockets.where((s) => s.closeCode == null), isEmpty);
      expect(sync.credentials!.partnerId, isNull);
      expect(() => sync.sendNudge(NudgeKind.heartbeat), throwsA(isA<PresenceException>()));
    });

    test('对方解绑后停止重连并通知', () async {
      await goOnline();
      server.partnerId = null;
      await server.sockets.last.close(4003, 'unpaired');
      await _until(() => events.whereType<PairChanged>().isNotEmpty, '通知解绑');
      expect(events.whereType<PairChanged>().single.partnerId, isNull);
      await _settle();
      expect(server.sockets, hasLength(1));
    });

    test('令牌被吊销时清除凭证，网关的 401 不会误删', () async {
      server.gateway401 = true;
      await sync.restore();
      await sync.connect();
      await _settle();
      expect(sync.credentials, isNotNull);

      server
        ..gateway401 = false
        ..revoked = true;
      await _until(() => sync.credentials == null, '清除凭证');
      expect(await PresenceRepository().loadCredentials(), isNull);
    });

    test('生成邀请码后自动发现对方加入', () async {
      server.partnerId = null;
      _mockPrefs(server.url, registered: false);
      SharedPreferences.resetStatic();
      await sync.restore();
      final invites = await Future.wait([sync.createInvite(), sync.createInvite()]);
      expect(invites.first.code, '012345');
      expect(server.registrations, 1);
      server.partnerId = 'partner-1';
      await _until(() => server.sockets.isNotEmpty, '配对后连接');
      expect((await PresenceRepository().loadCredentials())!.partnerId, 'partner-1');
    });

    test('输入邀请码配对，错误码给出明确提示', () async {
      server.partnerId = null;
      _mockPrefs(server.url);
      SharedPreferences.resetStatic();
      await sync.restore();
      await expectLater(
        sync.joinWithCode('999999'),
        throwsA(isA<PresenceException>()
            .having((e) => e.message, 'message', '邀请码错误或已过期')),
      );
      await sync.joinWithCode('012345');
      await _until(() => server.sockets.isNotEmpty, '配对后连接');
    });

    test('已配对时不能更换服务器', () async {
      await sync.restore();
      await expectLater(
        sync.setServerUrl('https://other.example.com'),
        throwsA(isA<PresenceException>()),
      );
      expect(sync.credentials, isNotNull);
    });
  });

  group('PresenceNotifier', () {
    const channel = MethodChannel('com.ufomiao.love_time/presence');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late _FakeServer server;
    late _FakeLocationEngine engine;
    late ProviderContainer container;
    late List<MethodCall> calls;
    int? nativePausedUntil;
    var battery = 80;
    var companionRunning = true;
    String? foregroundPackage;
    // 以真实时间为起点，通过偏移推进，原生侧的暂停时间仍可比较。
    var offset = Duration.zero;
    DateTime now() => DateTime.now().add(offset);
    late List<String> alerts;

    Map<String, Object?> nativeState() => {
          'running': companionRunning,
          'paused': nativePausedUntil != null,
          'pausedUntil': nativePausedUntil,
        };

    Future<void> emit(String method, Map<String, Object?> arguments) =>
        messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(MethodCall(method, arguments)),
          (_) {},
        );

    Map<String, Object?> presence() => {
          'screenState': 'on',
          'foregroundApp': foregroundPackage == null
              ? null
              : {'packageName': foregroundPackage, 'appName': '应用'},
          'battery': {'level': battery, 'charging': false},
          'audio': {'ringerMode': 'normal', 'headphones': 'none'},
          'usagePermission': true,
          'timestamp': now().millisecondsSinceEpoch,
        };

    PresenceState state() => container.read(presenceProvider).requireValue;

    List<Override> overrides() => [
          locationEngineProvider.overrideWithValue(engine),
          presenceClockProvider.overrideWithValue(now),
          presenceTickProvider.overrideWithValue(const Duration(milliseconds: 10)),
          tripNotifierProvider
              .overrideWithValue((title, body) async => alerts.add(title)),
        ];

    setUp(() async {
      HttpOverrides.global = null;
      server = await _FakeServer.start();
      engine = _FakeLocationEngine();
      calls = [];
      nativePausedUntil = null;
      battery = 80;
      companionRunning = true;
      foregroundPackage = null;
      offset = Duration.zero;
      alerts = [];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        switch (call.method) {
          case 'getCompanionState':
            return nativeState();
          case 'getDevicePresence':
            return presence();
          case 'pauseCompanion':
            nativePausedUntil = DateTime.now().millisecondsSinceEpoch +
                ((call.arguments as Map)['durationMs'] as int);
            return nativeState();
          case 'resumeCompanion':
            nativePausedUntil = null;
            return nativeState();
          default:
            return true;
        }
      });
      _mockPrefs(server.url, partnerId: 'partner-1');
      container = ProviderContainer(overrides: overrides());
    });

    tearDown(() async {
      // 等在途请求结束；dio 在请求刚发出时被强制关闭会抛出未捕获的异常。
      await _settle();
      container.dispose();
      await server.stop();
      messenger.setMockMethodCallHandler(channel, null);
    });

    Future<void> start() async {
      container.listen(presenceProvider, (_, _) {});
      await container.read(presenceProvider.future);
      await _until(
        () =>
            state().connection == SyncConnection.online &&
            engine.active != null &&
            server.presence.isNotEmpty,
        '开始分享',
      );
    }

    test('清除旧版登录信息', () async {
      SharedPreferences.setMockInitialValues({'pair_data': '{"myId":"a"}'});
      await container.read(presenceProvider.future);
      await _settle();
      expect((await SharedPreferences.getInstance()).containsKey('pair_data'), isFalse);
      // 未配对时不定位、不采集。
      expect(engine.rates, isEmpty);
      expect(calls.map((c) => c.method), isNot(contains('getDevicePresence')));
    });

    test('上报脱敏后的位置并计算实时距离', () async {
      await start();
      engine.active!.add(_fix(_beijing));
      server.push('presence_update', {
        'latitude': 39.925,
        'longitude': 116.404,
        'updatedAt': '2026-01-01T12:00:00.000Z',
      });
      await _until(() => server.presence.last['latitude'] == 39.92, '上报模糊位置');
      await _until(() => state().distanceMeters != null, '计算距离');
      expect(state().distanceMeters, closeTo(1112, 5));
    });

    test('通知栏触发暂停时停止定位与上报，恢复后继续', () async {
      await start();
      engine.active!.add(_fix(_beijing));
      await _until(() => server.presence.last.containsKey('latitude'), '上报位置');

      nativePausedUntil =
          DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch;
      await emit('onCompanionState', nativeState());
      await _until(() => server.presence.last['paused'] == true, '上报暂停');
      await _until(() => engine.active == null, '停止定位');
      expect(state().myFix, isNull);

      final reports = server.presence.length;
      await emit('onDevicePresence', presence());
      await _settle();
      expect(server.presence, hasLength(reports));

      nativePausedUntil = null;
      await emit('onCompanionState', nativeState());
      await _until(() => engine.active != null, '恢复定位');
      await _until(() => server.presence.last['paused'] == false, '恢复上报');
      // 恢复时不能带出暂停前的旧位置。
      expect(server.presence.last, isNot(contains('latitude')));
    });

    test('应用内暂停与恢复', () async {
      await start();
      final notifier = container.read(presenceProvider.notifier);
      await notifier.pauseSharing(PauseDuration.threeHours);
      expect(
        state().pausedUntil!.difference(DateTime.now()).inMinutes,
        inInclusiveRange(178, 180),
      );
      await _until(() => server.presence.last['paused'] == true, '上报暂停');
      await notifier.resumeSharing();
      expect(state().isPaused, isFalse);
      await _until(() => engine.active != null, '恢复定位');
    });

    test('重启后仍处于暂停时不定位、不采集', () async {
      nativePausedUntil =
          DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch;
      container.listen(presenceProvider, (_, _) {});
      await container.read(presenceProvider.future);
      await _until(() => server.presence.isNotEmpty, '上报暂停');
      // 建立连接后会再确认一次，因此可能不止一份。
      await _settle();
      expect(server.presence, everyElement({'paused': true}));
      expect(engine.rates, isEmpty);
      expect(calls.map((c) => c.method), isNot(contains('getDevicePresence')));
    });

    test('对方查看时升频，离开或低电量时回落', () async {
      await start();
      String? mode() => (calls.lastWhere((c) => c.method == 'setCompanionMode').arguments
          as Map)['mode'] as String?;

      server.push('viewer_active', {'active': true});
      await _until(() => engine.rates.last == LocationRate.active, '定位升频');
      expect(mode(), 'active');

      battery = 10;
      await emit('onDevicePresence', presence());
      await _until(() => engine.rates.last == LocationRate.normal, '低电量回落');
      expect(mode(), 'normal');

      battery = 80;
      await emit('onDevicePresence', presence());
      await _until(() => engine.rates.last == LocationRate.active, '再次升频');
      server.push('viewer_active', {'active': false});
      await _until(() => engine.rates.last == LocationRate.normal, '离开后回落');
    });

    test('隐藏位置后立即重报且停止后台定位', () async {
      await start();
      engine.active!.add(_fix(_beijing));
      await _until(() => server.presence.last.containsKey('latitude'), '上报位置');
      await container.read(presenceProvider.notifier).updateSettings(
          (s) => s.copyWith(locationPrivacy: PrivacyLevel.hidden));
      await _until(() => !server.presence.last.containsKey('latitude'), '清除位置');
      await _until(() => engine.active == null, '停止定位');
    });

    test('定位权限缺失时记录原因，授权后自动启动', () async {
      engine.access = LocationAccess.denied;
      container.listen(presenceProvider, (_, _) {});
      await container.read(presenceProvider.future);
      await _until(() => state().locationAccess == LocationAccess.denied, '记录权限');
      expect(engine.rates, isEmpty);
      engine.access = LocationAccess.granted;
      await container.read(presenceProvider.notifier).requestLocationAccess();
      await _until(() => engine.active != null, '启动定位');
    });

    test('界面销毁后重新订阅定位', () async {
      await start();
      final binding = WidgetsBinding.instance;
      for (final lifecycle in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        binding.handleAppLifecycleStateChanged(lifecycle);
      }
      await _settle();
      expect(engine.rates, hasLength(1));
      binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
      await _until(() => engine.rates.length == 2, '重新订阅');
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });

    test('看台晚于首批快照启动时补刷摘要', () async {
      companionRunning = false;
      await start();
      server.push('presence_update', {
        'battery': 66,
        'updatedAt': now().toUtc().toIso8601String(),
      });
      await _until(() => state().partner != null, '收到快照');
      List<Object?> summaries() => [
            for (final call in calls)
              if (call.method == 'updateCompanion') (call.arguments as Map)['text'],
          ];
      expect(summaries(), isEmpty);

      companionRunning = true;
      await emit('onCompanionState', nativeState());
      await _until(() => summaries().isNotEmpty, '补刷摘要');
      expect(summaries(), ['电量 66%']);
    });

    // === 默契同频与见面 ===

    PresenceNotifier notifier() => container.read(presenceProvider.notifier);

    void pushPartner(Map<String, dynamic> data) => server.push('presence_update', {
          ...data,
          'updatedAt': now().toUtc().toIso8601String(),
        });

    LocationFix fixAt(LatLng point, {double accuracy = 20}) =>
        LocationFix(point: point, accuracy: accuracy, timestamp: now());

    Future<void> useSettings(PrivacyLevel level) => notifier().updateSettings((s) =>
        s.copyWith(locationPrivacy: level, appPrivacy: level, places: [_home]));

    test('双方使用同一应用时同频，快照过期后自动失效', () async {
      foregroundPackage = 'tv.danmaku.bili';
      await start();
      await useSettings(PrivacyLevel.exact);
      pushPartner({
        'packageName': 'tv.danmaku.bili', 'appName': 'B', //
        'screenOn': true, 'locked': false,
      });
      await _until(() => state().inSync, '同频');
      offset += const Duration(minutes: 8);
      await _until(() => !state().inSync, '过期失效');
    });

    test('相伴 15 分钟后提示一次，重启后不重复', () async {
      await start();
      await useSettings(PrivacyLevel.exact);
      Future<void> together() async {
        final fix = fixAt(_beijing);
        engine.active!.add(fix);
        pushPartner({'latitude': 39.915, 'longitude': 116.404, 'accuracy': 20});
        await _until(
          () =>
              state().myFix?.timestamp == fix.timestamp &&
              !(state().partner?.updatedAt?.isBefore(fix.timestamp) ?? true),
          '双方位置更新',
        );
      }

      // 步进小于定位有效期，否则恰在边界上的计时回调会让连续时长清零。
      for (var i = 0; i < 4; i++) {
        await together();
        offset += const Duration(minutes: 4);
        expect(state().encounter, isNull);
      }
      await together();
      await _until(() => state().encounter != null, '见面提示');
      expect(now().difference(state().encounter!).inMinutes, 16);

      // 未确认的提示可以恢复，确认后不再出现。
      container.dispose();
      engine.active = null;
      container = ProviderContainer(overrides: overrides());
      await start();
      expect(state().encounter, isNotNull);
      await notifier().clearEncounter();
      for (var i = 0; i < 5; i++) {
        await together();
        expect(state().distanceMeters, 0);
        offset += const Duration(minutes: 4);
      }
      expect(state().encounter, isNull);
    });

    // === 回家护航 ===

    const far = LatLng(39.945, 116.404);

    Future<void> startTrip([PrivacyLevel level = PrivacyLevel.exact]) async {
      await start();
      await useSettings(level);
      await notifier()
          .startTrip(placeId: 'home', expected: const Duration(minutes: 30));
      await _until(() => server.presence.last['trip'] != null, '上报行程');
      await _until(() => engine.rates.last == LocationRate.active && engine.active != null, '高频定位');
    }

    Map<String, dynamic>? lastTrip() =>
        server.presence.last['trip'] as Map<String, dynamic>?;

    Future<TripRecord?> savedTrip() => PresenceRepository().loadTrip();

    for (final level in [PrivacyLevel.hidden, PrivacyLevel.fuzzy]) {
      test('位置为${level.label}时，行程中不上报精确坐标', () async {
        await startTrip(level);
        for (var i = 0; i < 4; i++) {
          final point = LatLng(39.94512 - i * 0.00321, 116.40434);
          engine.active!.add(fixAt(point));
          await _until(() => state().myFix?.point == point, '本机定位');
          await _settle();
          offset += const Duration(minutes: 1);
        }
        await _until(() => lastTrip()?['remainingMeters'] != null, '上报剩余距离');
        for (final body in server.presence) {
          final trip = body['trip'] as Map<String, dynamic>?;
          if (trip != null) {
            expect(trip.keys, unorderedEquals([
              'id', 'status', 'destination', 'startedAt', //
              'etaAt', 'remainingMeters', 'endedAt',
            ]));
            expect((trip['remainingMeters'] as int? ?? 0) % 100, 0);
          }
        }
        // 切换粒度之前的上报与行程无关，只看行程开始后的内容。
        final during = server.presence.where((b) => b['trip'] != null);
        for (final body in during) {
          if (level == PrivacyLevel.hidden) {
            for (final key in ['latitude', 'longitude', 'accuracy', 'place']) {
              expect(body, isNot(contains(key)));
            }
          } else if (body['latitude'] != null) {
            expect(body['accuracy'], 1000);
            final latitude = body['latitude'] as double;
            expect(latitude, double.parse(latitude.toStringAsFixed(2)));
            expect(body['longitude'], 116.4);
          }
        }
        await notifier().cancelTrip();
        if (level == PrivacyLevel.hidden) {
          await _until(() => engine.active == null, '结束后停止定位');
        }
      });
    }

    test('到达后自动结束，粗略或过期的定位不算到达，终态 12 小时后清除', () async {
      await startTrip();
      engine.active!.add(fixAt(_beijing, accuracy: 400));
      await _settle();
      expect(state().tripPhase, TripPhase.ongoing);
      engine.active!.add(LocationFix(
        point: _beijing,
        accuracy: 10,
        timestamp: now().subtract(const Duration(minutes: 10)),
      ));
      await _settle();
      expect(state().tripPhase, TripPhase.ongoing);

      engine.active!.add(fixAt(_beijing));
      await _until(() => lastTrip()?['status'] == 'arrived', '上报到达');
      expect(lastTrip()!['endedAt'], isNotNull);
      expect(state().tripPhase, TripPhase.arrived);
      expect((await savedTrip())!.trip.status, TripStatus.arrived);

      offset += const Duration(hours: 12, minutes: 1);
      await _until(() => state().trip == null, '清除终态');
      await _until(() => !server.presence.last.containsKey('trip'), '清除上报');
      expect(await savedTrip(), isNull);
    });

    test('超时不会自动判为到达', () async {
      await startTrip();
      offset += const Duration(minutes: 31);
      await _until(() => state().tripPhase == TripPhase.overdue, '超时');
      await _until(() => server.presence.length > 2, '继续上报');
      await _settle();
      expect(state().trip!.status, TripStatus.active);
      expect(lastTrip()!['status'], 'active');
    });

    test('行程中内容不变也每 5 分钟强制上报', () async {
      await startTrip();
      await _settle();
      final count = server.presence.length;
      offset += const Duration(minutes: 4);
      await _settle();
      expect(server.presence, hasLength(count));
      offset += const Duration(minutes: 1, seconds: 1);
      await _until(() => server.presence.length == count + 1, '强制上报');
      await _settle();
      expect(server.presence, hasLength(count + 1));
    });

    test('取消后对方看到已取消，可以再次发起', () async {
      await startTrip();
      final first = state().trip!.id;
      await expectLater(
        notifier().startTrip(placeId: 'home', expected: const Duration(minutes: 5)),
        throwsA(isA<PresenceException>()),
      );
      await notifier().cancelTrip();
      await _until(() => lastTrip()?['status'] == 'cancelled', '上报取消');
      expect(lastTrip()!['remainingMeters'], isNull);
      // 已取消后到家也不会变成到达。
      engine.active?.add(fixAt(_beijing));
      await _settle();
      expect(state().tripPhase, TripPhase.cancelled);
      await notifier().startTrip(placeId: 'home', expected: const Duration(minutes: 5));
      expect(state().trip!.id, isNot(first));
    });

    test('暂停分享即结束行程，恢复后也不会显示已到达', () async {
      await startTrip();
      engine.active!.add(fixAt(far));
      await _settle();
      nativePausedUntil = now().add(const Duration(hours: 1)).millisecondsSinceEpoch;
      await emit('onCompanionState', nativeState());
      await _until(() => server.presence.last['paused'] == true, '上报暂停');
      expect(server.presence.last, {'paused': true});
      expect(state().tripPhase, TripPhase.cancelled);
      await expectLater(
        notifier().startTrip(placeId: 'home', expected: const Duration(minutes: 5)),
        throwsA(isA<PresenceException>()),
      );

      nativePausedUntil = null;
      await emit('onCompanionState', nativeState());
      await _until(() => lastTrip()?['status'] == 'cancelled', '恢复后为已取消');
      expect(
        server.presence.map((b) => (b['trip'] as Map?)?['status']),
        isNot(contains('arrived')),
      );
    });

    test('重启后恢复行程，暂停中重启则结束行程', () async {
      await startTrip();
      final id = state().trip!.id;
      await _settle();
      container.dispose();
      engine.active = null;
      container = ProviderContainer(overrides: overrides());
      await start();
      expect(state().trip!.id, id);
      expect(state().tripPhase, TripPhase.ongoing);
      await _until(() => engine.rates.last == LocationRate.active, '恢复高频定位');
      engine.active!.add(fixAt(_beijing));
      await _until(() => lastTrip()?['status'] == 'arrived', '恢复后仍能到达');

      await notifier().startTrip(placeId: 'home', expected: const Duration(minutes: 5));
      await _settle();
      container.dispose();
      engine.active = null;
      nativePausedUntil = now().add(const Duration(hours: 1)).millisecondsSinceEpoch;
      container = ProviderContainer(overrides: overrides());
      container.listen(presenceProvider, (_, _) {});
      await container.read(presenceProvider.future);
      await _until(() => state().isPaused, '恢复为暂停');
      expect(state().tripPhase, TripPhase.cancelled);
      await _until(() => server.presence.last['paused'] == true, '上报暂停');
      expect(server.presence.last, {'paused': true});
      expect((await savedTrip())!.trip.status, TripStatus.cancelled);
    });

    test('解绑后清除行程', () async {
      await startTrip();
      await notifier().unpair();
      await _until(() => state().trip == null, '清除行程');
      await _settle();
      expect(await savedTrip(), isNull);
    });

    test('旧服务端不支持行程时给出可读提示', () async {
      server.rejectsTrip = true;
      await start();
      await useSettings(PrivacyLevel.exact);
      await notifier()
          .startTrip(placeId: 'home', expected: const Duration(minutes: 30));
      await _until(() => state().tripError != null, '提示升级');
      expect(state().tripError, contains('服务端需要升级'));
      // 普通状态变化仍能送达。
      battery = 42;
      await emit('onDevicePresence', presence());
      await _until(() => server.presence.last['battery'] == 42, '普通上报');
      expect(server.presence.last, isNot(contains('trip')));
      expect(state().connection, SyncConnection.online);
    });

    test('守护方：超时、失联与到达各通知一次，失联不显示为已到达', () async {
      await start();
      final trip = _trip(startedAt: now(), eta: const Duration(minutes: 10));
      pushPartner({'trip': trip.toWire()});
      await _until(() => alerts.length == 1, '出发通知');
      expect(state().partnerTripPhase, TripPhase.ongoing);

      offset += const Duration(minutes: 11);
      await _until(() => state().partnerTripPhase == TripPhase.overdue, '超时');
      // 先确认一段时间，避免刚恢复运行时误报。
      await _settle();
      expect(alerts, hasLength(1));
      offset += const Duration(seconds: 91);
      await _until(() => alerts.length == 2, '超时通知');

      offset += const Duration(minutes: 4);
      await _until(() => state().partnerTripPhase == TripPhase.lost, '失联');
      await _settle();
      offset += const Duration(seconds: 91);
      await _until(() => alerts.length == 3, '失联通知');
      expect(alerts.join(), isNot(contains('已到达')));

      pushPartner({'trip': trip.ended(TripStatus.arrived, now()).toWire()});
      await _until(() => alerts.length == 4, '到达通知');
      expect(alerts.last, contains('已到达'));
      expect(state().partnerTripPhase, TripPhase.arrived);

      // 重启后收到同一份快照不再通知。
      await _settle();
      container.dispose();
      engine.active = null;
      container = ProviderContainer(overrides: overrides());
      await start();
      pushPartner({'trip': trip.ended(TripStatus.arrived, now()).toWire()});
      await _until(() => state().partnerTripPhase == TripPhase.arrived, '恢复到达');
      await _settle();
      expect(alerts, hasLength(4));
    });

    test('解绑后清空对方数据并停止看台', () async {
      await start();
      server.push('mood', {'text': '晚安'});
      await _until(() => state().partnerMood?.text == '晚安', '收到心情');
      await container.read(presenceProvider.notifier).unpair();
      await _until(() => engine.active == null, '停止定位');
      expect(state().isPaired, isFalse);
      expect(state().partnerMood, isNull);
      expect(calls.map((c) => c.method), contains('stopCompanion'));
    });
  });

  test('旧版无鉴权逻辑已清除', () {
    final sources = Directory('lib/')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart') && !f.path.endsWith('status_screen.dart'))
        .map((f) => f.readAsStringSync())
        .join('\n');
    for (final legacy in ['/api/login', '/api/status', 'ws?userId', 'love_time/usage_stats']) {
      expect(sources, isNot(contains(legacy)));
    }
  });
}
