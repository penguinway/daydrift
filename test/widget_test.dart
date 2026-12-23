import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:love_time/core/theme/soft_island_theme.dart';
import 'package:love_time/main.dart';
import 'package:love_time/models/event_model.dart';
import 'package:love_time/models/presence_models.dart';
import 'package:love_time/models/wish_model.dart';
import 'package:love_time/providers/events_provider.dart';
import 'package:love_time/providers/presence_provider.dart';
import 'package:love_time/providers/wishes_provider.dart';
import 'package:love_time/repositories/events_repository.dart';
import 'package:love_time/repositories/wishes_repository.dart';
import 'package:love_time/screens/now_screen.dart';
import 'package:love_time/services/presence_sync_service.dart';
import 'package:love_time/widgets/resonance_glow.dart';
import 'package:love_time/widgets/trip_card.dart';
import 'package:love_time/widgets/wish_card.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 设置 [gate] 后读取和写入都会等待：没有改动的保存可能只读取、不写入，
/// 只挡写入就停不在「保存中…」。[failure] 只在写入时抛出。
class _SlowEventsRepository extends EventsRepository {
  Completer<void>? gate;
  Object? failure;

  @override
  Future<List<EventModel>> loadEvents() async {
    await gate?.future;
    return super.loadEvents();
  }

  @override
  Future<void> saveEvents(List<EventModel> events) async {
    await gate?.future;
    if (failure case final error?) throw error;
    await super.saveEvents(events);
  }
}

/// 与 [_SlowEventsRepository] 相同，[gate] 同时挡住心愿的读取和写入。
class _SlowWishesRepository extends WishesRepository {
  Completer<void>? gate;
  Object? failure;
  Object? categoryFailure;
  int wishSaves = 0;

  @override
  Future<List<WishModel>> loadWishes() async {
    await gate?.future;
    return super.loadWishes();
  }

  @override
  Future<void> saveCategories(List<String> categories) async {
    if (categoryFailure case final error?) throw error;
    await super.saveCategories(categories);
  }

  @override
  Future<void> saveWishes(List<WishModel> wishes) async {
    await gate?.future;
    if (failure case final error?) throw error;
    wishSaves++;
    await super.saveWishes(wishes);
  }
}

class _BlankTileProvider extends TileProvider {
  static final _pixel = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');

  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) =>
      MemoryImage(_pixel);
}

class _FakePresence extends PresenceNotifier {
  _FakePresence(this.initial);

  final PresenceState initial;
  final visible = <bool>[];
  final nudges = <NudgeKind>[];
  final pauses = <PauseDuration>[];
  bool online = true;
  bool unpaired = false;
  String? joined;
  final trips = <(String, Duration)>[];
  Object? tripFailure;
  int encountersCleared = 0;

  PresenceState get _value => state.requireValue;

  @override
  Future<PresenceState> build() async => initial;

  @override
  void setPageVisible(bool visible) => this.visible.add(visible);

  @override
  void sendNudge(NudgeKind kind) {
    if (!online) {
      throw const PresenceException(PresenceErrorKind.network, '当前未连接，稍后再试');
    }
    nudges.add(kind);
  }

  @override
  void setMood(String text) => state =
      AsyncData(_value.copyWith(myMood: () => text.isEmpty ? null : text));

  @override
  Future<void> updateSettings(
      PresenceSettings Function(PresenceSettings current) change) async {
    state = AsyncData(_value.copyWith(settings: change(_value.settings)));
  }

  @override
  Future<void> pauseSharing(PauseDuration duration) async {
    pauses.add(duration);
    state = AsyncData(_value.copyWith(
        pausedUntil: () => DateTime.now().add(duration.value)));
  }

  @override
  Future<void> resumeSharing() async =>
      state = AsyncData(_value.copyWith(pausedUntil: () => null));

  void emit(PresenceState next) => state = AsyncData(next);

  @override
  Future<void> startTrip({
    required String placeId,
    required Duration expected,
  }) async {
    if (tripFailure case final error?) throw error;
    trips.add((placeId, expected));
    final place = _value.settings.places.singleWhere((p) => p.id == placeId);
    final now = DateTime.now();
    state = AsyncData(_value.copyWith(
      trip: () => Trip(
        id: 'mine',
        status: TripStatus.active,
        destination: place.name,
        startedAt: now,
        etaAt: now.add(expected),
        remainingMeters: 1200,
      ),
      tripPhase: () => TripPhase.ongoing,
    ));
  }

  @override
  Future<void> cancelTrip() async => state = AsyncData(_value.copyWith(
        trip: () => _value.trip!.ended(TripStatus.cancelled, DateTime.now()),
        tripPhase: () => TripPhase.cancelled,
      ));

  @override
  Future<void> clearEncounter() async {
    encountersCleared++;
    state = AsyncData(_value.copyWith(encounter: () => null));
  }

  @override
  Future<PairInvite> createInvite() async {
    final invite = PairInvite(
        code: '246810',
        expiresAt: DateTime.now().add(const Duration(minutes: 5)));
    state = AsyncData(_value.copyWith(invite: () => invite));
    return invite;
  }

  @override
  Future<void> joinWithCode(String code) async {
    joined = code;
    state = AsyncData(_value.copyWith(partnerId: () => 'partner'));
  }

  @override
  Future<void> unpair() async {
    unpaired = true;
    state = AsyncData(_value.copyWith(
        partnerId: () => null, partner: () => null, partnerMood: () => null));
  }
}

/// 已配对、双方都有位置。
PresenceState _paired() => PresenceState(
      serverUrl: 'https://example.com',
      partnerId: 'partner',
      connection: SyncConnection.online,
      settings: const PresenceSettings(
        locationPrivacy: PrivacyLevel.exact,
        appPrivacy: PrivacyLevel.exact,
      ),
      partner: PresenceSnapshot(
        point: const LatLng(31.24, 121.50),
        accuracy: 20,
        place: '公司',
        packageName: 'com.netease.cloudmusic',
        appName: '网易云音乐',
        appSince: DateTime.now().subtract(const Duration(minutes: 12)),
        screenOn: true,
        locked: false,
        battery: 18,
        charging: false,
        silent: true,
        headphones: true,
        updatedAt: DateTime.now(),
      ),
      partnerMood: PartnerMood(text: '想你了 🥺', receivedAt: DateTime.now()),
      device: const DevicePresence(
        screen: ScreenState.on,
        packageName: 'com.tencent.mm',
        appName: '微信',
        battery: 80,
      ),
      myFix: LocationFix(
        point: const LatLng(31.22, 121.47),
        timestamp: DateTime.now(),
        accuracy: 15,
      ),
      distanceMeters: 3620,
      locationAccess: LocationAccess.granted,
      companionRunning: true,
    );

const _home = SemanticPlace(
    id: 'home', kind: PlaceKind.home, name: '家', point: LatLng(31.2, 121.4));
const _cafe = SemanticPlace(
    id: 'cafe', kind: PlaceKind.other, name: '咖啡馆', point: LatLng(31.3, 121.4));

PresenceState _withPlaces() {
  final base = _paired();
  return base.copyWith(
      settings: base.settings.copyWith(places: const [_home, _cafe]));
}

/// 对方正在回家。
PresenceState _guarding(
  TripPhase phase, {
  SyncConnection connection = SyncConnection.online,
}) {
  final now = DateTime.now();
  final active = Trip(
    id: 'theirs',
    status: TripStatus.active,
    destination: '家',
    startedAt: now.subtract(const Duration(hours: 1)),
    etaAt: now.add(phase == TripPhase.overdue
        ? const Duration(minutes: -20)
        : const Duration(minutes: 20)),
    remainingMeters: 1200,
  );
  return _paired().copyWith(
    connection: connection,
    partner: () => PresenceSnapshot(
      trip: switch (phase) {
        TripPhase.arrived => active.ended(TripStatus.arrived, now),
        TripPhase.cancelled => active.ended(TripStatus.cancelled, now),
        _ => active,
      },
      updatedAt: phase == TripPhase.lost
          ? now.subtract(const Duration(minutes: 18))
          : now,
    ),
    partnerTripPhase: () => phase,
  );
}

DateTime _daysFromNow(int days) {
  final now = DateTime.now();
  return DateTime(now.year, now.month, now.day + days);
}

String _events(List<EventModel> events) =>
    jsonEncode(events.map((e) => e.toJson()).toList());

String _wishes(List<WishModel> wishes) =>
    jsonEncode(wishes.map((e) => e.toJson()).toList());

void main() {
  late _FakePresence presence;
  late bool openNowPending;
  const widgetChannel = MethodChannel('com.ufomiao.love_time/widget');

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    openNowPending = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(widgetChannel, (call) async {
      if (call.method != 'consumeOpenNow') return true;
      final pending = openNowPending;
      openNowPending = false;
      return pending;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('com.ufomiao.love_time/presence'),
      (call) async => call.method == 'checkPermissions'
          ? {
              'usageAccess': true,
              'notifications': false,
              'fineLocation': true,
              'coarseLocation': true,
              'locationServiceEnabled': true,
              'ignoringBatteryOptimizations': true,
            }
          : null,
    );
  });

  Future<void> pumpApp(
    WidgetTester tester, {
    PresenceState state = const PresenceState(),
    Map<String, Object> stored = const {},
    Size size = const Size(390, 844),
    List<Override> overrides = const [],
  }) async {
    SharedPreferences.setMockInitialValues(stored);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    presence = _FakePresence(state);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        presenceProvider.overrideWith(() => presence),
        mapTileProviderFactory.overrideWithValue(_BlankTileProvider.new),
        ...overrides,
      ],
      child: const LoveTimeApp(),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> openTab(WidgetTester tester, String label) async {
    await tester.tap(find.byKey(ValueKey('tab-$label')));
    await tester.pumpAndSettle();
  }

  /// 滚动到屏幕中部再点击，避开悬浮胶囊。
  Future<void> tapCentered(WidgetTester tester, Finder finder) async {
    await Scrollable.ensureVisible(tester.element(finder), alignment: 0.5);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  /// 模拟点按桌面小组件。
  Future<void> tapHomeWidget(WidgetTester tester) async {
    openNowPending = true;
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      widgetChannel.name,
      widgetChannel.codec.encodeMethodCall(const MethodCall('onOpenNow')),
      (_) {},
    );
    await tester.pumpAndSettle();
  }

  Future<void> expandDrawer(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('drawer-handle')));
    await tester.pumpAndSettle();
  }

  Future<void> tapVisible(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  /// 「时光 → 心愿清单」。
  Future<void> openWishes(WidgetTester tester) async {
    await openTab(tester, '时光');
    await tester.tap(find.text('心愿清单'));
    await tester.pumpAndSettle();
  }

  group('外壳', () {
    testWidgets('三个页签可切换，并驱动此刻页可见性', (tester) async {
      await pumpApp(tester);
      expect(find.text('还没有纪念日'), findsOneWidget);
      expect(find.text('还没有和 TA 连在一起'), findsNothing);
      expect(presence.visible, [false]);

      final tabs = [
        for (final label in ['时光', '此刻', '我们'])
          tester.getCenter(find.byKey(ValueKey('tab-$label'))).dx,
      ];
      expect(tabs[0], lessThan(tabs[1]));
      expect(tabs[1], lessThan(tabs[2]));

      await openTab(tester, '此刻');
      expect(find.text('还没有和 TA 连在一起'), findsOneWidget);
      expect(find.text('时光 · DayDrift'), findsOneWidget);
      expect(presence.visible, [false, true]);

      await openTab(tester, '我们');
      expect(find.text('先连接你们的服务器'), findsOneWidget);
      expect(presence.visible, [false, true, false]);

      await openTab(tester, '时光');
      expect(find.text('还没有纪念日'), findsOneWidget);
      expect(presence.visible, [false, true, false, false]);
    });

    testWidgets('昼夜切换全局生效并被记住', (tester) async {
      await pumpApp(tester);
      SoftIsland token() =>
          SoftIsland.of(tester.element(find.byKey(const ValueKey('tab-此刻'))));
      expect(token().canvas, const Color(0xFFEEF1F6));

      await tester.tap(find.byKey(const ValueKey('appearance-toggle')));
      await tester.pumpAndSettle();
      expect(token().canvas, const Color(0xFF0D111A));
      expect(token().berry, const Color(0xFFF48398));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('appearance_mode'), 'dark');
    });

    testWidgets('从小组件冷启动直接进入此刻', (tester) async {
      openNowPending = true;
      await pumpApp(tester, state: _paired());
      expect(presence.visible.last, isTrue);
      expect(find.byKey(const ValueKey('drawer-handle')), findsOneWidget);
    });

    testWidgets('从小组件热启动时关闭子页并进入此刻', (tester) async {
      await pumpApp(tester, state: _paired());
      await tester.tap(find.byKey(const ValueKey('add-button')));
      await tester.pumpAndSettle();
      expect(find.text('新的纪念日'), findsOneWidget);

      await tapHomeWidget(tester);
      expect(find.text('新的纪念日'), findsNothing);
      expect(find.byKey(const ValueKey('drawer-handle')), findsOneWidget);

      await openTab(tester, '我们');
      await tapHomeWidget(tester);
      expect(presence.visible.last, isTrue);
    });

    testWidgets('小屏与大字号下各页不溢出', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 1.6;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await pumpApp(
        tester,
        state: _guarding(TripPhase.overdue).copyWith(
          inSync: true,
          encounter: () => DateTime.now(),
          settings: _withPlaces().settings,
        ),
        size: const Size(320, 568),
        stored: {
          'events': _events([
            EventModel(id: 'a', name: '我们在一起的日子', date: _daysFromNow(-4321)),
            EventModel(id: 'b', name: '下一次一起去看海的旅行', date: _daysFromNow(45)),
          ]),
        },
      );
      await openTab(tester, '此刻');
      await tester.tap(find.byKey(const ValueKey('drawer-handle')));
      await tester.pumpAndSettle();
      await tapVisible(tester, find.byKey(const ValueKey('trip-open')));
      await tapVisible(tester, find.byKey(const ValueKey('trip-start')));
      expect(presence.trips, hasLength(1));
      await openTab(tester, '时光');
      await openTab(tester, '我们');
      for (var i = 0; i < 12; i++) {
        await tester.drag(find.byType(ListView).last, const Offset(0, -300));
        await tester.pump();
      }
      expect(tester.takeException(), isNull);
    });
  });

  group('此刻', () {
    testWidgets('展示距离、双人气泡与心情', (tester) async {
      await pumpApp(tester, state: _paired());
      await openTab(tester, '此刻');
      expect(find.text('3.6 公里'), findsOneWidget);
      expect(find.byKey(const ValueKey('bubble-partner')), findsOneWidget);
      expect(find.byKey(const ValueKey('bubble-me')), findsOneWidget);
      expect(find.text('想你了 🥺'), findsOneWidget);
      expect(find.textContaining('网易云音乐 · 12 分钟'), findsOneWidget);
    });

    testWidgets('双方重叠时气泡不互相遮挡', (tester) async {
      final base = _paired();
      await pumpApp(tester,
          state: base.copyWith(
            myFix: () => LocationFix(
                point: base.partner!.point!, timestamp: DateTime.now()),
            distanceMeters: () => 0,
          ));
      await openTab(tester, '此刻');
      expect(find.text('就在身边'), findsOneWidget);
      final partner =
          tester.getRect(find.byKey(const ValueKey('bubble-partner')));
      final me = tester.getRect(find.byKey(const ValueKey('bubble-me')));
      expect(partner.overlaps(me), isFalse);
      // 两枚水滴的尖端落在同一坐标点。
      expect(partner.bottom, closeTo(me.top, 0.01));
    });

    testWidgets('重建界面复用瓦片加载器，切换底图时才更换', (tester) async {
      await pumpApp(tester, state: _paired());
      await openTab(tester, '此刻');
      TileLayer layer() => tester.widget<TileLayer>(find.byType(TileLayer));
      final first = layer();
      presence.setMood('在忙 💼');
      await tester.pumpAndSettle();
      expect(layer(), isNot(same(first)));
      expect(layer().tileProvider, same(first.tileProvider));

      await tester.tap(find.byTooltip('切换底图，当前为高德地图'));
      await tester.pumpAndSettle();
      expect(layer().urlTemplate, contains('openstreetmap'));
      expect(layer().tileProvider, isNot(same(first.tileProvider)));
      expect(find.text('© OpenStreetMap contributors'), findsOneWidget);
    });

    testWidgets('展开抽屉查看微状态并挂上心情', (tester) async {
      await pumpApp(tester, state: _paired());
      await openTab(tester, '此刻');
      expect(find.text('电量 18%'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('drawer-handle')));
      await tester.pumpAndSettle();
      expect(find.text('电量 18%'), findsOneWidget);
      expect(find.text('静音中'), findsOneWidget);
      expect(find.text('戴着耳机'), findsOneWidget);

      await tester.ensureVisible(find.text('困了 😴'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('困了 😴'));
      await tester.pumpAndSettle();
      // 选项与我的气泡各一处。
      expect(find.text('困了 😴'), findsNWidgets(2));
    });

    testWidgets('传心跳与戳一下，离线时给出提示', (tester) async {
      await pumpApp(tester, state: _paired());
      await openTab(tester, '此刻');
      await tester.tap(find.byKey(const ValueKey('nudge-heartbeat')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('nudge-poke')));
      await tester.pumpAndSettle();
      expect(presence.nudges, [NudgeKind.heartbeat, NudgeKind.poke]);

      presence.online = false;
      await tester.tap(find.byKey(const ValueKey('nudge-poke')));
      await tester.pumpAndSettle();
      expect(find.text('当前未连接，稍后再试'), findsOneWidget);
      expect(presence.nudges, hasLength(2));
    });
  });

  group('默契同频', () {
    testWidgets('双方气泡亮光并显示文案，结束后熄灭', (tester) async {
      await pumpApp(tester, state: _paired());
      await openTab(tester, '此刻');
      expect(find.byType(ResonanceGlow), findsNothing);

      presence.emit(_paired().copyWith(inSync: true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      for (final bubble in ['bubble-partner', 'bubble-me']) {
        expect(
          find.descendant(
            of: find.byKey(ValueKey(bubble)),
            matching: find.byType(ResonanceGlow),
          ),
          findsOneWidget,
        );
      }
      expect(find.textContaining('默契同频 · 你们此刻都在用「网易云音乐」'), findsOneWidget);
      final glow = tester
          .state<ResonanceGlowState>(find.byType(ResonanceGlow).first);
      expect(glow.isBreathing, isTrue);
      await tester.pumpAndSettle();
      expect(glow.strength, closeTo(0.8, 0.01));

      presence.emit(_paired());
      await tester.pumpAndSettle();
      expect(find.byType(ResonanceGlow), findsNothing);
      expect(find.byKey(const ValueKey('in-sync')), findsNothing);
    });

    testWidgets('系统减少动效时直接常亮，不播放呼吸', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await pumpApp(tester, state: _paired());
      await openTab(tester, '此刻');
      presence.emit(_paired().copyWith(inSync: true));
      await tester.pump();
      await tester.pump();
      final glow = tester
          .state<ResonanceGlowState>(find.byType(ResonanceGlow).first);
      expect(glow.isBreathing, isFalse);
      expect(glow.strength, closeTo(0.8, 0.01));
    });
  });

  testWidgets('卡片撑高抽屉后重新取景，双方气泡不被遮挡', (tester) async {
    await pumpApp(tester, state: _paired());
    await openTab(tester, '此刻');
    final partner = _paired().partner!;
    presence.emit(_paired().copyWith(
      encounter: () => DateTime.now(),
      partner: () => PresenceSnapshot(
        point: partner.point,
        accuracy: partner.accuracy,
        trip: _guarding(TripPhase.overdue).partner!.trip,
        updatedAt: DateTime.now(),
      ),
      partnerTripPhase: () => TripPhase.overdue,
    ));
    await tester.pumpAndSettle();
    final drawer =
        tester.getRect(find.byKey(const ValueKey('drawer-handle'))).top;
    for (final bubble in ['bubble-partner', 'bubble-me']) {
      expect(tester.getRect(find.byKey(ValueKey(bubble))).bottom,
          lessThanOrEqualTo(drawer),
          reason: bubble);
    }
  });

  group('见面提示', () {
    final at = DateTime(2026, 3, 1, 14, 5);

    testWidgets('确认后存为纪念日，连点只存一次', (tester) async {
      await pumpApp(tester, state: _paired().copyWith(encounter: () => at));
      await openTab(tester, '此刻');
      expect(find.text('你们见面了吗？'), findsOneWidget);
      expect(find.textContaining('3月1日 14:05'), findsOneWidget);

      final save = find.byKey(const ValueKey('encounter-save'));
      await tester.tap(save);
      await tester.tap(save, warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(presence.encountersCleared, 1);
      expect(find.text('你们见面了吗？'), findsNothing);
      final prefs = await SharedPreferences.getInstance();
      final saved = jsonDecode(prefs.getString('events')!) as List;
      expect(saved.single['name'], '我们见面了');
      expect(saved.single['date'], startsWith('2026-03-01T00:00'));
    });

    testWidgets('忽略后不留记录', (tester) async {
      await pumpApp(tester, state: _paired().copyWith(encounter: () => at));
      await openTab(tester, '此刻');
      await tester.tap(find.byKey(const ValueKey('encounter-ignore')));
      await tester.pumpAndSettle();
      expect(presence.encountersCleared, 1);
      expect(find.text('你们见面了吗？'), findsNothing);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('events'), isNull);
    });

    testWidgets('保存失败时保留提示', (tester) async {
      await pumpApp(tester,
          state: _paired().copyWith(encounter: () => at),
          stored: {'events': '{损坏'});
      await openTab(tester, '此刻');
      await tester.tap(find.byKey(const ValueKey('encounter-save')));
      await tester.pumpAndSettle();
      expect(presence.encountersCleared, 0);
      expect(find.text('你们见面了吗？'), findsOneWidget);
      expect(find.textContaining('已停止读写'), findsWidgets);
    });
  });

  group('回家护航', () {
    testWidgets('没有常去地点时引导到「我们」页的对应卡片', (tester) async {
      await pumpApp(tester, state: _paired());
      await openTab(tester, '此刻');
      await expandDrawer(tester);
      expect(find.byKey(const ValueKey('trip-open')), findsNothing);
      await tapVisible(tester, find.byKey(const ValueKey('trip-add-place')));
      expect(presence.visible.last, isFalse);
      expect(find.text('常去的地方').hitTestable(), findsOneWidget);
    });

    testWidgets('选择目的地与时长，说明可见内容后发起并取消', (tester) async {
      await pumpApp(tester, state: _withPlaces());
      await openTab(tester, '此刻');
      await expandDrawer(tester);
      await tapVisible(tester, find.byKey(const ValueKey('trip-open')));

      Finder disclosed(String text) => find.descendant(
            of: find.byKey(const ValueKey('trip-disclosure')),
            matching: find.textContaining(text),
          );
      expect(disclosed('目的地名称「家」'), findsOneWidget);
      expect(disclosed('取整到 100 米的剩余距离'), findsOneWidget);
      expect(disclosed('行程不含坐标'), findsOneWidget);
      expect(disclosed('当前为「精确」'), findsOneWidget);

      await tapVisible(tester, find.byKey(const ValueKey('trip-place-cafe')));
      expect(disclosed('目的地名称「咖啡馆」'), findsOneWidget);
      await tapVisible(tester, find.byKey(const ValueKey('trip-minutes-45')));
      await tapVisible(tester, find.byKey(const ValueKey('trip-start')));
      expect(presence.trips, [('cafe', const Duration(minutes: 45))]);
      expect(find.text('我正在前往「咖啡馆」'), findsOneWidget);
      expect(find.textContaining('剩余约 1.2 公里'), findsOneWidget);

      await tapVisible(tester, find.byKey(const ValueKey('trip-cancel')));
      expect(find.textContaining('不会显示为已到达'), findsOneWidget);
      await tester.tap(find.text('取消护航').last);
      await tester.pumpAndSettle();
      expect(presence._value.trip!.status, TripStatus.cancelled);
      expect(find.text('前往「咖啡馆」的护航已取消'), findsOneWidget);
      expect(find.byKey(const ValueKey('trip-open')), findsOneWidget);
    });

    testWidgets('发起失败时在面板内说明原因，可重试', (tester) async {
      await pumpApp(tester, state: _withPlaces());
      presence.tripFailure = const PresenceException(
          PresenceErrorKind.forbidden, '需要开启定位，才能计算剩余距离和判断到达');
      await openTab(tester, '此刻');
      await expandDrawer(tester);
      await tapVisible(tester, find.byKey(const ValueKey('trip-open')));
      await tapVisible(tester, find.byKey(const ValueKey('trip-start')));
      expect(find.textContaining('需要开启定位'), findsOneWidget);
      presence.tripFailure = null;
      await tapVisible(tester, find.byKey(const ValueKey('trip-start')));
      expect(presence.trips, hasLength(1));
      expect(find.byKey(const ValueKey('trip-start')), findsNothing);
    });

    testWidgets('暂停分享时不能发起；旧服务端的限制会提示', (tester) async {
      await pumpApp(tester,
          state: _withPlaces().copyWith(
              pausedUntil: () =>
                  DateTime.now().add(const Duration(minutes: 30))));
      await openTab(tester, '此刻');
      await expandDrawer(tester);
      expect(
        tester
            .widget<OutlinedButton>(find.byKey(const ValueKey('trip-open')))
            .onPressed,
        isNull,
      );
      presence.emit(_withPlaces());
      await presence.startTrip(
          placeId: 'home', expected: const Duration(minutes: 30));
      presence.emit(presence._value
          .copyWith(tripError: () => '服务端需要升级，暂时无法共享行程'));
      await tester.pumpAndSettle();
      expect(find.text('服务端需要升级，暂时无法共享行程'), findsOneWidget);
    });

    for (final (phase, title, detail) in [
      (TripPhase.ongoing, 'TA 正在前往「家」', '剩余约 1.2 公里 · 预计'),
      (TripPhase.overdue, 'TA 还没有到「家」', '已超过 20 分钟'),
      (TripPhase.lost, '暂时联系不上 TA', '尚未确认到达'),
      (TripPhase.arrived, 'TA 已到达「家」', '可以放心了'),
      (TripPhase.cancelled, 'TA 结束了行程', '未确认到达'),
    ]) {
      testWidgets('守护方看到「${phase.label}」', (tester) async {
        await pumpApp(tester, state: _guarding(phase));
        await openTab(tester, '此刻');
        final card = find.byType(PartnerTripCard);
        Finder inCard(String text) =>
            find.descendant(of: card, matching: find.textContaining(text));
        expect(inCard(title), findsOneWidget);
        expect(inCard(detail), findsOneWidget);
        // 只有对方确认到达才显示已到达。
        expect(inCard('已到达'),
            phase == TripPhase.arrived ? findsOneWidget : findsNothing);
      });
    }

    testWidgets('本机离线导致看不到行程时不归因于对方', (tester) async {
      await pumpApp(tester,
          state: _guarding(TripPhase.lost, connection: SyncConnection.offline));
      await openTab(tester, '此刻');
      expect(find.text('暂时看不到 TA 的行程'), findsOneWidget);
      expect(find.text('这台手机没有连上服务器，请检查网络'), findsOneWidget);
    });
  });

  group('时光', () {
    testWidgets('正数日、倒数日与里程碑', (tester) async {
      await pumpApp(tester, stored: {
        'events': _events([
          EventModel(id: 'a', name: '在一起', date: _daysFromNow(-150)),
          EventModel(id: 'b', name: '下次旅行', date: _daysFromNow(20)),
        ]),
      });
      await openTab(tester, '时光');
      expect(find.text('150'), findsOneWidget);
      expect(find.textContaining('200 天 还有 50 天'), findsOneWidget);
      expect(find.textContaining('还有 20 天'), findsOneWidget);
      expect(find.textContaining('-20'), findsNothing);
    });

    testWidgets('纪念日可以选择未来日期', (tester) async {
      await pumpApp(tester, stored: {
        'events': _events(
            [EventModel(id: 'a', name: '旅行', date: _daysFromNow(400))]),
      });
      await openTab(tester, '时光');
      await tester.tap(find.text('旅行'));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.calendar_today_rounded));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final picker =
          tester.widget<DatePickerDialog>(find.byType(DatePickerDialog));
      expect(picker.lastDate.isAfter(_daysFromNow(3650)), isTrue);
      // 选择器文案为中文。
      expect(find.text('取消'), findsOneWidget);
      expect(find.textContaining('月'), findsWidgets);
    });

    testWidgets('编辑已过目标日期的心愿时选择器不崩溃', (tester) async {
      await pumpApp(tester, stored: {
        'wishes_data': _wishes([
          WishModel(
            id: 'w',
            title: '看极光',
            category: '旅行',
            targetDate: _daysFromNow(-30),
            createdAt: _daysFromNow(-60),
          ),
        ]),
      });
      await openWishes(tester);
      await tester.tap(find.text('看极光'));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.calendar_today_rounded));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(DatePickerDialog), findsOneWidget);
    });

    testWidgets('连点保存只新增一个心愿', (tester) async {
      await pumpApp(tester);
      await openWishes(tester);
      await tester.tap(find.byKey(const ValueKey('add-button')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '一起露营');
      final save = find.byKey(const ValueKey('save-button'));
      await tester.tap(save);
      await tester.tap(save, warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('一起露营'), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(jsonDecode(prefs.getString('wishes_data')!), hasLength(1));
    });

    testWidgets('心愿达成后一键转为纪念日', (tester) async {
      await pumpApp(tester, stored: {
        'wishes_data': _wishes([
          WishModel(
            id: 'w',
            title: '看极光',
            category: '旅行',
            status: WishStatus.planning,
            createdAt: _daysFromNow(-60),
          ),
        ]),
      });
      await openWishes(tester);
      await tester.tap(find.byTooltip('标记为已达成'));
      await tester.pumpAndSettle();
      expect(find.text('心愿达成'), findsOneWidget);

      await tester.tap(find.text('收进纪念日'));
      await tester.pumpAndSettle();
      expect(find.text('就是今天'), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      final saved = jsonDecode(prefs.getString('events')!) as List;
      expect(saved.single['sourceWishId'], 'w');

      await tester.tap(find.text('心愿清单'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('已达成 1 个'));
      await tester.pumpAndSettle();
      expect(find.text('已收进纪念日'), findsOneWidget);
      expect(find.text('转为纪念日'), findsNothing);
    });

    testWidgets('编辑期间纪念日被对方删除，保存时如实提示且不恢复', (tester) async {
      await pumpApp(tester, stored: {
        'events': _events(
            [EventModel(id: 'e1', name: '相识那天', date: _daysFromNow(-100))]),
      });
      await openTab(tester, '时光');
      await tester.tap(find.text('相识那天'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '相识纪念日');
      await tester.pump();

      final container =
          ProviderScope.containerOf(tester.element(find.text('编辑纪念日')));
      unawaited(container.read(eventsProvider.notifier).applyRemote(
        {'e1': null},
        valid: () => true,
        keep: (_) => true,
        confirmed: (_) => true,
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pumpAndSettle();

      expect(find.textContaining('已被 TA 删除'), findsOneWidget);
      expect(find.text('纪念日已保存'), findsNothing);
      expect(find.text('编辑纪念日'), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(jsonDecode(prefs.getString('events')!), isEmpty);
    });

    testWidgets('编辑期间心愿被对方删除，保存时如实提示且不恢复', (tester) async {
      await pumpApp(tester, stored: {
        'wishes_data': _wishes([
          WishModel(
            id: 'w1',
            title: '看极光',
            category: '旅行',
            createdAt: _daysFromNow(-30),
          ),
        ]),
      });
      await openWishes(tester);
      await tester.tap(find.text('看极光'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '去看极光');
      await tester.pump();

      final container =
          ProviderScope.containerOf(tester.element(find.text('编辑心愿')));
      unawaited(container
          .read(wishesProvider.notifier)
          .applyRemote({'w1': null}, keep: (_) => true));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pumpAndSettle();

      expect(find.textContaining('已被 TA 删除'), findsOneWidget);
      expect(find.text('心愿已保存'), findsNothing);
      expect(find.text('编辑心愿'), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(jsonDecode(prefs.getString('wishes_data')!), isEmpty);
    });

    /// 已配对时待发队列中的条目。
    Future<List<String>> queued() async {
      final prefs = await SharedPreferences.getInstance();
      final progress = jsonDecode(prefs.getString('shared_sync')!) as Map;
      return [
        for (final change in progress['outbox'] as List)
          '${change['kind']}/${change['id']}',
      ];
    }

    Future<void> pickNewCategory(WidgetTester tester, String name) async {
      await tapVisible(tester, find.text('+ 自定义'));
      await tester.enterText(find.byType(TextField).last, name);
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
    }

    final pairedProgress = jsonEncode({
      'format': 2,
      'partnerId': 'partner-1',
      'epoch': 'epoch-1',
      'revision': 0,
      'outbox': <Object>[],
    });

    testWidgets('心愿已保存而分类没存上时如实提示，再次保存只补分类', (tester) async {
      final repository = _SlowWishesRepository();
      await pumpApp(tester, stored: {
        'shared_sync': pairedProgress,
        'wishes_data': _wishes([
          WishModel(
            id: 'w1',
            title: '看极光',
            category: '旅行',
            createdAt: _daysFromNow(-30),
          ),
        ]),
      }, overrides: [wishesRepositoryProvider.overrideWithValue(repository)]);
      await openWishes(tester);
      await tester.tap(find.text('看极光'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '去看极光');
      await tester.pump();
      await pickNewCategory(tester, '露营');

      repository.categoryFailure = StateError('磁盘已满');
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pumpAndSettle();
      expect(find.textContaining('心愿已保存，但分类「露营」没有保存'), findsOneWidget);
      expect(find.text('编辑心愿'), findsOneWidget);
      expect(repository.wishSaves, 1);
      expect((await repository.loadWishes()).single.title, '去看极光');
      expect(await repository.loadCategories(), isNot(contains('露营')));
      expect(await queued(), ['wish/w1']);

      repository.categoryFailure = null;
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pumpAndSettle();
      expect(find.text('编辑心愿'), findsNothing);
      expect(repository.wishSaves, 1);
      expect(await repository.loadCategories(), contains('露营'));
      expect(await queued(), ['wish/w1', 'category/露营']);
    });

    testWidgets('补存分类前心愿被对方删除，不留下新分类', (tester) async {
      final repository = _SlowWishesRepository();
      await pumpApp(tester, stored: {
        'wishes_data': _wishes([
          WishModel(
            id: 'w1',
            title: '看极光',
            category: '旅行',
            createdAt: _daysFromNow(-30),
          ),
        ]),
      }, overrides: [wishesRepositoryProvider.overrideWithValue(repository)]);
      await openWishes(tester);
      await tester.tap(find.text('看极光'));
      await tester.pumpAndSettle();
      await pickNewCategory(tester, '露营');
      repository.categoryFailure = StateError('磁盘已满');
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pumpAndSettle();

      final container =
          ProviderScope.containerOf(tester.element(find.text('编辑心愿')));
      unawaited(container
          .read(wishesProvider.notifier)
          .applyRemote({'w1': null}, keep: (_) => true));
      await tester.pumpAndSettle();
      repository.categoryFailure = null;
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pumpAndSettle();
      expect(find.textContaining('已被 TA 删除'), findsOneWidget);
      expect(await repository.loadWishes(), isEmpty);
      expect(await repository.loadCategories(), isNot(contains('露营')));
    });

    testWidgets('新增时分类已保存而心愿没存上，如实提示并可重试', (tester) async {
      final repository = _SlowWishesRepository();
      await pumpApp(tester,
          stored: {'shared_sync': pairedProgress},
          overrides: [wishesRepositoryProvider.overrideWithValue(repository)]);
      await openWishes(tester);
      await tester.tap(find.byKey(const ValueKey('add-button')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '看星星');
      await tester.pump();
      await pickNewCategory(tester, '露营');

      repository.failure = StateError('磁盘已满');
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pumpAndSettle();
      expect(find.textContaining('分类「露营」已保存，但心愿没有保存'), findsOneWidget);
      expect(await repository.loadCategories(), contains('露营'));
      expect(await repository.loadWishes(), isEmpty);
      expect(await queued(), ['category/露营']);

      repository.failure = null;
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pumpAndSettle();
      expect(find.text('新的心愿'), findsNothing);
      final saved = (await repository.loadWishes()).single;
      expect((saved.title, saved.category), ('看星星', '露营'));
      expect(await queued(), ['category/露营', 'wish/${saved.id}']);
    });

    for (final action in const ['只改提醒', '只改名称', '什么都不改']) {
      testWidgets('编辑期间对方改了纪念日，$action后保存不会改回', (tester) async {
        await pumpApp(tester, stored: {
          'shared_sync': pairedProgress,
          'events': _events([
            EventModel(id: 'e1', name: '相识那天', date: _daysFromNow(-100)),
          ]),
        });
        await openTab(tester, '时光');
        await tester.tap(find.text('相识那天'));
        await tester.pumpAndSettle();
        final container =
            ProviderScope.containerOf(tester.element(find.text('编辑纪念日')));
        unawaited(container.read(eventsProvider.notifier).applyRemote(
          {
            'e1': EventModel(
                id: 'e1', name: 'TA 改的', date: _daysFromNow(-50)),
          },
          valid: () => true,
          keep: (_) => true,
          confirmed: (_) => true,
        ));
        await tester.pumpAndSettle();

        if (action == '只改提醒') await tester.tap(find.byType(Switch));
        if (action == '只改名称') {
          await tester.enterText(find.byType(TextField).first, '我改的');
        }
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('save-button')));
        await tester.pumpAndSettle();

        expect(find.text('编辑纪念日'), findsNothing);
        final prefs = await SharedPreferences.getInstance();
        final saved = EventModel.fromJson(
            (jsonDecode(prefs.getString('events')!) as List).single
                as Map<String, dynamic>);
        final renamed = action == '只改名称';
        expect(saved.name, renamed ? '我改的' : 'TA 改的');
        expect(saved.date, _daysFromNow(-50));
        expect(saved.reminderEnabled, action == '只改提醒');
        expect(await queued(), [if (renamed) 'event/e1']);
      });
    }

    testWidgets('编辑期间对方改了心愿，没有改动的保存不写回旧内容和旧分类', (tester) async {
      final opened = WishModel(
        id: 'w1',
        title: '看极光',
        category: '旅行',
        createdAt: _daysFromNow(-30),
      );
      await pumpApp(tester, stored: {
        'shared_sync': pairedProgress,
        'wishes_data': _wishes([opened]),
        'wish_categories': ['美食'],
      });
      await openWishes(tester);
      await tester.tap(find.text('看极光'));
      await tester.pumpAndSettle();
      final container =
          ProviderScope.containerOf(tester.element(find.text('编辑心愿')));
      unawaited(container.read(wishesProvider.notifier).applyRemote(
        {'w1': opened.copyWith(title: 'TA 改的', category: '美食')},
        keep: (_) => true,
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pumpAndSettle();

      expect(find.text('编辑心愿'), findsNothing);
      final repository = WishesRepository();
      final saved = (await repository.loadWishes()).single;
      expect((saved.title, saved.category), ('TA 改的', '美食'));
      expect(await repository.loadCategories(), ['美食']);
      expect(await queued(), isEmpty);
    });

    for (final (name, marks) in const [
      ('来历不明', {'ifAbsent': true, 'uncertain': true}),
      ('等待重发', {'op': 'o1'}),
    ]) {
      testWidgets('没有改动就保存心愿，不替换$name的待发内容', (tester) async {
        final wish = WishModel(
          id: 'w1',
          title: '看极光',
          category: '旅行',
          createdAt: _daysFromNow(-30),
        );
        final entry = {
          'kind': 'wish',
          'id': 'w1',
          'data': wish.toJson()..remove('id'),
          ...marks,
        };
        await pumpApp(tester, stored: {
          'shared_sync': jsonEncode({
            ...jsonDecode(pairedProgress) as Map<String, dynamic>,
            'outbox': [entry],
          }),
          'wishes_data': _wishes([wish]),
        });
        await openWishes(tester);
        await tester.tap(find.text('看极光'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('save-button')));
        await tester.pumpAndSettle();

        expect(find.text('编辑心愿'), findsNothing);
        final prefs = await SharedPreferences.getInstance();
        final progress = jsonDecode(prefs.getString('shared_sync')!) as Map;
        expect(progress['outbox'], [entry]);
      });
    }

    /// 首页已显示 [shown] 时应用对方的内容 [theirs]（null 为删除），不重建卡片就
    /// 触发旧卡片的状态按钮。返回保存后的列表和待发队列。
    Future<({List<dynamic> wishes, List<dynamic> outbox})> advanceStaleCard(
      WidgetTester tester, {
      required WishModel shown,
      required WishModel? theirs,
      List<Object> outbox = const [],
    }) async {
      await pumpApp(tester, stored: {
        'shared_sync': jsonEncode({
          ...jsonDecode(pairedProgress) as Map<String, dynamic>,
          'outbox': outbox,
        }),
        'wishes_data': _wishes([shown]),
      });
      await openWishes(tester);
      if (shown.status == WishStatus.completed) {
        await tester.tap(find.text('已达成 1 个'));
        await tester.pumpAndSettle();
      }
      final advance = tester.widget<WishCard>(find.byType(WishCard)).onAdvance;
      final container =
          ProviderScope.containerOf(tester.element(find.byType(WishCard)));
      await container
          .read(wishesProvider.notifier)
          .applyRemote({shown.id: theirs}, keep: (_) => true);
      // 对方的内容已经生效，而卡片还是旧的。
      expect(
        container.read(wishesProvider).requireValue.map((w) => w.toJson()),
        [if (theirs != null) theirs.toJson()],
      );
      expect(
        tester.widget<WishCard>(find.byType(WishCard)).wish.toJson(),
        shown.toJson(),
      );

      advance();
      await tester.pumpAndSettle();
      final prefs = await SharedPreferences.getInstance();
      final progress = jsonDecode(prefs.getString('shared_sync')!) as Map;
      return (
        wishes: jsonDecode(prefs.getString('wishes_data')!) as List<dynamic>,
        outbox: progress['outbox'] as List<dynamic>,
      );
    }

    WishModel shownWish(WishStatus status) => WishModel(
          id: 'w1',
          title: '看极光',
          description: '冬天去',
          category: '旅行',
          targetDate: _daysFromNow(30),
          status: status,
          createdAt: _daysFromNow(-30),
          completedAt:
              status == WishStatus.completed ? _daysFromNow(-3) : null,
        );

    WishModel editedByPartner(WishModel wish) => wish.copyWith(
          title: '去冰岛看极光',
          description: '带上三脚架',
          category: '体验',
          targetDate: _daysFromNow(60),
        );

    for (final (from, to) in const [
      (WishStatus.todo, WishStatus.planning),
      (WishStatus.planning, WishStatus.completed),
      (WishStatus.completed, WishStatus.todo),
    ]) {
      testWidgets('卡片未刷新时把${from.label}改为${to.label}，不改回对方刚改的内容',
          (tester) async {
        final shown = shownWish(from);
        final theirs = editedByPartner(shown);
        final start = DateTime.now();
        final result =
            await advanceStaleCard(tester, shown: shown, theirs: theirs);

        final saved = result.wishes.single as Map<String, dynamic>;
        final completedAt = saved['completedAt'] as String?;
        if (to == WishStatus.completed) {
          expect(DateTime.parse(completedAt!).isBefore(start), isFalse);
        } else {
          expect(completedAt, isNull);
        }
        // 除状态和完成时间外都是对方的内容。
        final expected = {
          ...theirs.toJson(),
          'status': to.name,
          'completedAt': completedAt,
        };
        expect(saved, expected);
        final change = result.outbox.single as Map;
        expect((change['kind'], change['id']), ('wish', 'w1'));
        expect(change['data'], {...expected}..remove('id'));
      });
    }

    for (final pending in const [false, true]) {
      testWidgets('卡片未刷新而对方已改为目标状态，${pending ? '不替换待发内容' : '不产生待发内容'}',
          (tester) async {
        final shown = shownWish(WishStatus.planning);
        final theirs = editedByPartner(shown).copyWith(
          status: WishStatus.completed,
          completedAt: _daysFromNow(-1),
        );
        final outbox = [
          if (pending)
            {
              'kind': 'wish',
              'id': 'w1',
              'data': shown.toJson()..remove('id'),
              'op': 'o1',
            },
        ];
        final result = await advanceStaleCard(
          tester,
          shown: shown,
          theirs: theirs,
          outbox: outbox,
        );
        expect(result.wishes, [theirs.toJson()]);
        expect(result.outbox, outbox);
      });
    }

    testWidgets('卡片未刷新而心愿已被对方删除，切换状态不会恢复', (tester) async {
      final result = await advanceStaleCard(
        tester,
        shown: shownWish(WishStatus.planning),
        theirs: null,
      );
      expect(result.wishes, isEmpty);
      expect(result.outbox, isEmpty);
      expect(find.byType(WishCard), findsNothing);
      expect(find.text('心愿达成'), findsNothing);
    });

    testWidgets('自定义分类含特殊字符时提示且不采用', (tester) async {
      await pumpApp(tester);
      await openWishes(tester);
      await tester.tap(find.byKey(const ValueKey('add-button')));
      await tester.pumpAndSettle();
      Future<void> enterCategory(String name) async {
        await tapVisible(tester, find.text('+ 自定义'));
        await tester.enterText(find.byType(TextField).last, name);
        await tester.tap(find.text('确定'));
        await tester.pumpAndSettle();
      }

      await enterCategory('露\t营');
      expect(find.textContaining('分类名称太长或含有特殊字符'), findsOneWidget);
      expect(find.text('露\t营'), findsNothing);

      await enterCategory('露营');
      expect(find.text('露营'), findsOneWidget);
    });

    testWidgets('本地数据损坏时友好提示且不覆盖', (tester) async {
      await pumpApp(tester, stored: {'events': '{损坏'});
      await openTab(tester, '时光');
      expect(find.text('没能读取内容'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('add-button')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '新的一天');
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pumpAndSettle();
      expect(find.textContaining('已停止读写'), findsWidgets);
      // 仍停留在编辑页，可以再次保存。
      expect(find.text('新的纪念日'), findsOneWidget);
      expect(find.text('保存'), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('events'), '{损坏');
    });
  });

  group('编辑页未保存内容离开确认', () {
    testWidgets('纪念日编辑页：无改动直接离开、改回原值不询问、有改动可继续编辑或放弃、保存成功不询问',
        (tester) async {
      await pumpApp(tester, stored: {
        'events': _events([
          EventModel(id: 'e1', name: '相识那天', date: _daysFromNow(-100)),
        ]),
      });

      // 新增页无改动：点返回按钮直接离开。
      await tester.tap(find.byKey(const ValueKey('add-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('新的纪念日'), findsNothing);

      // 编辑已有纪念日：修改名称后触发系统返回，选继续编辑保留内容，再改回原值直接离开。
      await tester.tap(find.text('相识那天'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '相识纪念日');
      await tester.pump();

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsOneWidget);
      expect(find.text('继续编辑'), findsOneWidget);
      expect(find.text('放弃'), findsOneWidget);

      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();
      expect(find.text('编辑纪念日'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField).first).controller!.text,
        '相识纪念日',
      );

      // 改回原值后返回不询问。
      await tester.enterText(find.byType(TextField).first, '相识那天');
      await tester.pump();
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('编辑纪念日'), findsNothing);

      // 仅切换提醒开关后关回原值不询问；改过提前天数后仅关开关仍会询问，全部还原才不询问。
      await tester.tap(find.text('相识那天'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('编辑纪念日'), findsNothing);

      await tester.tap(find.text('相识那天'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();
      await tester.tap(find.text('提前 3 天'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsOneWidget);

      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();
      await tester.tap(find.text('仅当天'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('编辑纪念日'), findsNothing);

      await tester.tap(find.text('相识那天'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '临时草稿');
      await tester.pump();
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsOneWidget);
      await tester.tap(find.text('放弃'));
      await tester.pumpAndSettle();
      expect(find.text('编辑纪念日'), findsNothing);
      expect(find.text('相识那天'), findsOneWidget);
      expect(find.text('临时草稿'), findsNothing);

      // 保存成功不询问。
      await tester.tap(find.text('相识那天'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '正式新名称');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('编辑纪念日'), findsNothing);
      expect(find.text('正式新名称'), findsOneWidget);
    });

    testWidgets('心愿编辑页：无改动直接离开、改回原值不询问、有改动可继续编辑或放弃、保存达成保留返回值语义',
        (tester) async {
      await pumpApp(tester, stored: {
        'wishes_data': _wishes([
          WishModel(
            id: 'w1',
            title: '看极光',
            description: '冬天去北欧',
            category: '旅行',
            status: WishStatus.planning,
            createdAt: _daysFromNow(-30),
          ),
        ]),
      });
      await openWishes(tester);

      // 新增心愿无改动直接离开。
      await tester.tap(find.byKey(const ValueKey('add-button')));
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('新的心愿'), findsNothing);

      // 编辑心愿：修改备注 -> 返回按钮询问 -> 继续编辑保留 -> 改回原值不询问。
      await tester.tap(find.text('看极光'));
      await tester.pumpAndSettle();
      final descField = find.byType(TextField).at(1);
      await tester.enterText(descField, '带上相机和三脚架');
      await tester.pump();
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsOneWidget);
      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();
      expect(find.text('编辑心愿'), findsOneWidget);
      expect(
        tester.widget<TextField>(descField).controller!.text,
        '带上相机和三脚架',
      );

      await tester.enterText(descField, '冬天去北欧');
      await tester.pump();
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('编辑心愿'), findsNothing);

      // 切换分类后选放弃，不保存更改。
      await tester.tap(find.text('看极光'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('美食'));
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsOneWidget);
      await tester.tap(find.text('放弃'));
      await tester.pumpAndSettle();
      expect(find.text('编辑心愿'), findsNothing);

      // 修改状态为已达成并保存：不询问，且弹出心愿达成仪式卡（返回值语义保持不变）。
      await tester.tap(find.text('看极光'));
      await tester.pumpAndSettle();
      await tapVisible(tester, find.text('已达成'));
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('编辑心愿'), findsNothing);
      expect(find.text('心愿达成'), findsOneWidget);
      expect(find.text('收进纪念日'), findsOneWidget);
    });

    testWidgets('从小组件进入遇未保存纪念日：继续编辑留原页、放弃切此刻，重复点击仅一个确认框',
        (tester) async {
      await pumpApp(tester, state: _paired());
      await tester.tap(find.byKey(const ValueKey('add-button')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '还没存的纪念日');
      await tester.pump();

      // 连续两次点击小组件，只出现一个确认框。
      await tapHomeWidget(tester);
      await tapHomeWidget(tester);
      expect(find.text('放弃修改？'), findsOneWidget);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(presence.visible.last, isFalse);

      // 选继续编辑：留在原页、内容不变、不切换页签。
      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();
      expect(find.text('新的纪念日'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField).first).controller!.text,
        '还没存的纪念日',
      );
      expect(presence.visible.last, isFalse);

      // 先点返回弹出确认框，再点小组件也不叠加或绕过；选放弃后关闭并切到此刻。
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsOneWidget);
      await tapHomeWidget(tester);
      expect(find.text('放弃修改？'), findsOneWidget);
      expect(find.byType(AlertDialog), findsOneWidget);

      await tester.tap(find.text('放弃'));
      await tester.pumpAndSettle();
      expect(find.text('新的纪念日'), findsNothing);
      expect(presence.visible.last, isTrue);
      expect(find.byKey(const ValueKey('drawer-handle')), findsOneWidget);
    });

    testWidgets('从小组件进入时编辑页上有选择器或弹窗：先关上层再询问', (tester) async {
      await pumpApp(tester, state: _paired());

      // 纪念日编辑页上有日期选择器。
      await tester.tap(find.byKey(const ValueKey('add-button')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '带选择器的草稿');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.calendar_today_rounded));
      await tester.pumpAndSettle();
      expect(find.byType(DatePickerDialog), findsOneWidget);

      await tapHomeWidget(tester);
      expect(find.byType(DatePickerDialog), findsNothing);
      expect(find.text('放弃修改？'), findsOneWidget);

      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();
      expect(find.text('新的纪念日'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField).first).controller!.text,
        '带选择器的草稿',
      );
      expect(presence.visible.last, isFalse);

      await tapHomeWidget(tester);
      await tester.tap(find.text('放弃'));
      await tester.pumpAndSettle();
      expect(find.text('新的纪念日'), findsNothing);
      expect(presence.visible.last, isTrue);

      // 心愿编辑页上有自定义分类输入弹窗。
      await openWishes(tester);
      await tester.tap(find.byKey(const ValueKey('add-button')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '带弹窗的心愿');
      await tester.pump();
      await tapVisible(tester, find.text('+ 自定义'));
      expect(find.text('自定义分类'), findsOneWidget);

      await tapHomeWidget(tester);
      expect(find.text('自定义分类'), findsNothing);
      expect(find.text('放弃修改？'), findsOneWidget);

      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();
      expect(find.text('新的心愿'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField).first).controller!.text,
        '带弹窗的心愿',
      );
      expect(presence.visible.last, isFalse);

      await tapHomeWidget(tester);
      await tester.tap(find.text('放弃'));
      await tester.pumpAndSettle();
      expect(find.text('新的心愿'), findsNothing);
      expect(presence.visible.last, isTrue);
    });

    testWidgets('保存进行中点击小组件：不丢弃内容、不卡死、不误关后续页面', (tester) async {
      final slowEvents = _SlowEventsRepository();
      final slowWishes = _SlowWishesRepository();
      await pumpApp(
        tester,
        state: _paired(),
        stored: {
          'wishes_data': _wishes([
            WishModel(
              id: 'w1',
              title: '一起看海',
              category: '旅行',
              status: WishStatus.planning,
              createdAt: _daysFromNow(-10),
            ),
          ]),
        },
        overrides: [
          eventsRepositoryProvider.overrideWithValue(slowEvents),
          wishesRepositoryProvider.overrideWithValue(slowWishes),
        ],
      );

      // 1. 纪念日保存中点小组件：不弹确认框、不丢内容，保存完成后正常落盘。
      await tester.tap(find.byKey(const ValueKey('add-button')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '保存中的纪念日');
      await tester.pump();

      slowEvents.gate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pump();
      expect(find.text('保存中…'), findsOneWidget);

      await tapHomeWidget(tester);
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('新的纪念日'), findsOneWidget);
      expect(presence.visible.last, isFalse);

      slowEvents.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('新的纪念日'), findsNothing);
      expect(find.text('保存中的纪念日'), findsOneWidget);
      expect(presence.visible.last, isFalse);

      // 2. 心愿标记已达成保存中点小组件：保存完成后不误关「心愿达成」仪式卡。
      await openWishes(tester);
      await tester.tap(find.text('一起看海'));
      await tester.pumpAndSettle();
      await tapVisible(tester, find.text('已达成'));

      slowWishes.gate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pump();
      expect(find.text('保存中…'), findsOneWidget);

      await tapHomeWidget(tester);
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('编辑心愿'), findsOneWidget);

      slowWishes.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('编辑心愿'), findsNothing);
      expect(find.text('心愿达成'), findsOneWidget);
      expect(presence.visible.last, isFalse);
    });

    testWidgets('下一帧重建前触发小组件：首次输入会询问，未改动点击保存也不被打断',
        (tester) async {
      final slowEvents = _SlowEventsRepository();
      final slowWishes = _SlowWishesRepository();
      await pumpApp(
        tester,
        state: _paired(),
        stored: {
          'events': _events([
            EventModel(id: 'e1', name: '相识那天', date: _daysFromNow(-100)),
          ]),
          'wishes_data': _wishes([
            WishModel(
              id: 'w1',
              title: '一起看海',
              category: '旅行',
              status: WishStatus.planning,
              createdAt: _daysFromNow(-10),
            ),
          ]),
        },
        overrides: [
          eventsRepositoryProvider.overrideWithValue(slowEvents),
          wishesRepositoryProvider.overrideWithValue(slowWishes),
        ],
      );

      // 1. 纪念日首次输入后不先 pump，直接触发 onOpenNow -> 必须询问且保留草稿。
      await tester.tap(find.byKey(const ValueKey('add-button')));
      await tester.pumpAndSettle();
      tester
          .widget<TextField>(find.byType(TextField).first)
          .controller!
          .text = '未重建的纪念日草稿';
      await tapHomeWidget(tester);
      expect(find.text('放弃修改？'), findsOneWidget);
      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();
      expect(find.text('新的纪念日'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField).first).controller!.text,
        '未重建的纪念日草稿',
      );
      expect(presence.visible.last, isFalse);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      await tester.tap(find.text('放弃'));
      await tester.pumpAndSettle();

      // 2. 已有纪念日未修改就点击保存，不先 pump 直接触发 onOpenNow -> 不得中断保存。
      await tester.tap(find.text('相识那天'));
      await tester.pumpAndSettle();
      slowEvents.gate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tapHomeWidget(tester);
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('编辑纪念日'), findsOneWidget);
      expect(find.text('保存中…'), findsOneWidget);
      expect(presence.visible.last, isFalse);
      slowEvents.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('编辑纪念日'), findsNothing);
      expect(presence.visible.last, isFalse);

      // 3. 心愿首次输入后不先 pump，直接触发 onOpenNow -> 必须询问且保留草稿。
      await openWishes(tester);
      await tester.tap(find.byKey(const ValueKey('add-button')));
      await tester.pumpAndSettle();
      tester
          .widget<TextField>(find.byType(TextField).first)
          .controller!
          .text = '未重建的心愿草稿';
      await tapHomeWidget(tester);
      expect(find.text('放弃修改？'), findsOneWidget);
      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();
      expect(find.text('新的心愿'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField).first).controller!.text,
        '未重建的心愿草稿',
      );
      expect(presence.visible.last, isFalse);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      await tester.tap(find.text('放弃'));
      await tester.pumpAndSettle();

      // 4. 已有心愿未修改就点击保存，不先 pump 直接触发 onOpenNow -> 不得中断保存。
      await tester.tap(find.text('一起看海'));
      await tester.pumpAndSettle();
      slowWishes.gate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tapHomeWidget(tester);
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('编辑心愿'), findsOneWidget);
      expect(find.text('保存中…'), findsOneWidget);
      expect(presence.visible.last, isFalse);
      slowWishes.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('编辑心愿'), findsNothing);
      expect(presence.visible.last, isFalse);
    });

    testWidgets('慢保存完成前压入上层路由：保留上层、编辑页移除不重复提交、心愿结果不丢失',
        (tester) async {
      final slowEvents = _SlowEventsRepository();
      final slowWishes = _SlowWishesRepository();
      await pumpApp(
        tester,
        state: _paired(),
        stored: {
          'wishes_data': _wishes([
            WishModel(
              id: 'w1',
              title: '一起看海',
              category: '旅行',
              status: WishStatus.planning,
              createdAt: _daysFromNow(-10),
            ),
          ]),
        },
        overrides: [
          eventsRepositoryProvider.overrideWithValue(slowEvents),
          wishesRepositoryProvider.overrideWithValue(slowWishes),
        ],
      );

      // 1. 新增纪念日慢保存期间压入上层页面：保存完成后上层仍在，关闭上层直接回到列表且不询问、不重复写入。
      await tester.tap(find.byKey(const ValueKey('add-button')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '压栈保存纪念日');
      await tester.pump();
      slowEvents.gate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pump();

      Navigator.of(tester.element(find.text('新的纪念日'))).push(
        MaterialPageRoute<void>(
          builder: (_) => Scaffold(
            appBar: AppBar(title: const Text('上层临时页')),
            body: const Text('上层内容'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('上层临时页'), findsOneWidget);

      slowEvents.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('上层临时页'), findsOneWidget);
      expect(find.text('新的纪念日'), findsNothing);

      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('上层临时页'), findsNothing);
      expect(find.text('新的纪念日'), findsNothing);
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('压栈保存纪念日'), findsOneWidget);
      final prefsAfterEvent = await SharedPreferences.getInstance();
      expect(jsonDecode(prefsAfterEvent.getString('events')!), hasLength(1));

      // 2. 心愿改为已达成慢保存期间压入上层页面：保存完成后仍传递 _id 触发仪式卡，上层保留，编辑页已移除。
      await openWishes(tester);
      await tester.tap(find.text('一起看海'));
      await tester.pumpAndSettle();
      await tapVisible(tester, find.text('已达成'));
      slowWishes.gate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pump();

      Navigator.of(tester.element(find.text('编辑心愿'))).push(
        MaterialPageRoute<void>(
          builder: (_) => Scaffold(
            appBar: AppBar(title: const Text('心愿上层页')),
            body: const Text('上层内容'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('心愿上层页'), findsOneWidget);

      slowWishes.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('心愿达成'), findsOneWidget);
      expect(find.text('编辑心愿'), findsNothing);

      await tester.tap(find.text('以后再说'));
      await tester.pumpAndSettle();
      expect(find.text('心愿上层页'), findsOneWidget);

      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('心愿上层页'), findsNothing);
      expect(find.text('编辑心愿'), findsNothing);
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('已达成 1 个'), findsOneWidget);
    });

    testWidgets('下一帧重建前触发系统或页内返回：首次修改会询问、改回原值直接离开、慢保存不中断',
        (tester) async {
      final slowEvents = _SlowEventsRepository();
      final slowWishes = _SlowWishesRepository();
      await pumpApp(
        tester,
        state: _paired(),
        stored: {
          'events': _events([
            EventModel(id: 'e1', name: '相识那天', date: _daysFromNow(-100)),
          ]),
          'wishes_data': _wishes([
            WishModel(
              id: 'w1',
              title: '一起看海',
              category: '旅行',
              status: WishStatus.planning,
              createdAt: _daysFromNow(-10),
            ),
          ]),
        },
        overrides: [
          eventsRepositoryProvider.overrideWithValue(slowEvents),
          wishesRepositoryProvider.overrideWithValue(slowWishes),
        ],
      );

      // 1. 纪念日编辑页：首次修改不先 pump 直接系统返回 -> 询问；改回原值不先 pump 直接点返回 -> 不询问。
      await tester.tap(find.text('相识那天'));
      await tester.pumpAndSettle();
      tester.widget<TextField>(find.byType(TextField).first).controller!.text =
          '刚改的名称';
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsOneWidget);

      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();
      tester.widget<TextField>(find.byType(TextField).first).controller!.text =
          '相识那天';
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('编辑纪念日'), findsNothing);

      // 纪念日未改动开始慢保存，不先 pump 直接系统返回 -> 阻止离开、不询问。
      await tester.tap(find.text('相识那天'));
      await tester.pumpAndSettle();
      slowEvents.gate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('编辑纪念日'), findsOneWidget);
      expect(find.text('保存中…'), findsOneWidget);
      slowEvents.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('编辑纪念日'), findsNothing);

      // 2. 心愿编辑页：首次修改不先 pump 直接点返回 -> 询问；改回原值不先 pump 直接系统返回 -> 不询问。
      await openWishes(tester);
      await tester.tap(find.text('一起看海'));
      await tester.pumpAndSettle();
      tester.widget<TextField>(find.byType(TextField).first).controller!.text =
          '刚改的心愿';
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsOneWidget);

      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();
      tester.widget<TextField>(find.byType(TextField).first).controller!.text =
          '一起看海';
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('编辑心愿'), findsNothing);

      // 心愿未改动开始慢保存，不先 pump 直接点返回 -> 阻止离开、不询问。
      await tester.tap(find.text('一起看海'));
      await tester.pumpAndSettle();
      slowWishes.gate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.tap(find.byType(BackButton));
      await tester.pump();
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('编辑心愿'), findsOneWidget);
      expect(find.text('保存中…'), findsOneWidget);
      slowWishes.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('编辑心愿'), findsNothing);
    });

    testWidgets('慢保存期间屏蔽键盘输入，避免可见修改被静默丢弃；失败后恢复可编辑',
        (tester) async {
      final slowEvents = _SlowEventsRepository();
      final slowWishes = _SlowWishesRepository();
      await pumpApp(
        tester,
        state: _paired(),
        overrides: [
          eventsRepositoryProvider.overrideWithValue(slowEvents),
          wishesRepositoryProvider.overrideWithValue(slowWishes),
        ],
      );

      // 1. 纪念日慢保存期间输入法更新不生效；保存失败后恢复可编辑并可再次保存。
      await tester.tap(find.byKey(const ValueKey('add-button')));
      await tester.pumpAndSettle();
      final eventNameField = find.byType(TextField).first;
      await tester.enterText(eventNameField, '提交版本');
      await tester.pump();

      slowEvents.gate = Completer<void>();
      slowEvents.failure = StateError('磁盘已满');
      await tester.tap(find.byKey(const ValueKey('save-button')));
      tester.testTextInput.enterText('保存中被改掉');
      await tester.pump();
      tester.testTextInput.enterText('保存中再次改掉');
      await tester.pump();

      expect(tester.testTextInput.isVisible, isFalse);
      final savingEventField = tester.widget<TextField>(eventNameField);
      expect(savingEventField.enabled, isFalse);
      expect(savingEventField.readOnly, isTrue);
      expect(savingEventField.controller!.text, '提交版本');

      slowEvents.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('新的纪念日'), findsOneWidget);
      final recoveredEventField = tester.widget<TextField>(eventNameField);
      expect(recoveredEventField.enabled, isTrue);
      expect(recoveredEventField.readOnly, isFalse);

      slowEvents.failure = null;
      slowEvents.gate = Completer<void>();
      await tester.enterText(eventNameField, '重试版本');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('save-button')));
      tester.testTextInput.enterText('不会落盘的后缀');
      await tester.pump();
      expect(
        tester.widget<TextField>(eventNameField).controller!.text,
        '重试版本',
      );
      slowEvents.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('重试版本'), findsOneWidget);
      final prefsAfterEvent = await SharedPreferences.getInstance();
      final savedEvents = jsonDecode(prefsAfterEvent.getString('events')!) as List;
      expect(savedEvents.single['name'], '重试版本');

      // 2. 心愿慢保存期间输入法更新不生效；保存失败后恢复可编辑并可再次保存。
      await openWishes(tester);
      await tester.tap(find.byKey(const ValueKey('add-button')));
      await tester.pumpAndSettle();
      final wishTitleField = find.byType(TextField).at(0);
      final wishDescField = find.byType(TextField).at(1);
      await tester.enterText(wishTitleField, '心愿初稿');
      await tester.enterText(wishDescField, '备注初稿');
      await tester.pump();

      slowWishes.gate = Completer<void>();
      slowWishes.failure = StateError('磁盘已满');
      await tester.tap(find.byKey(const ValueKey('save-button')));
      tester.testTextInput.enterText('保存中被改掉的备注');
      await tester.pump();
      tester.testTextInput.enterText('保存中再次改掉的备注');
      await tester.pump();

      expect(tester.testTextInput.isVisible, isFalse);
      expect(tester.widget<TextField>(wishTitleField).enabled, isFalse);
      expect(tester.widget<TextField>(wishTitleField).readOnly, isTrue);
      expect(tester.widget<TextField>(wishDescField).enabled, isFalse);
      expect(tester.widget<TextField>(wishDescField).readOnly, isTrue);
      expect(
        tester.widget<TextField>(wishDescField).controller!.text,
        '备注初稿',
      );

      slowWishes.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('新的心愿'), findsOneWidget);
      expect(tester.widget<TextField>(wishTitleField).enabled, isTrue);
      expect(tester.widget<TextField>(wishDescField).enabled, isTrue);

      slowWishes.failure = null;
      slowWishes.gate = Completer<void>();
      await tester.enterText(wishTitleField, '重试心愿');
      await tester.enterText(wishDescField, '重试备注');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('save-button')));
      tester.testTextInput.enterText('不会落盘的备注');
      await tester.pump();
      expect(
        tester.widget<TextField>(wishDescField).controller!.text,
        '重试备注',
      );
      slowWishes.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('重试心愿'), findsOneWidget);
      final prefsAfterWish = await SharedPreferences.getInstance();
      final savedWishes =
          jsonDecode(prefsAfterWish.getString('wishes_data')!) as List;
      expect(savedWishes.single['title'], '重试心愿');
      expect(savedWishes.single['description'], '重试备注');
    });

    testWidgets('保存前按下、保存中松开的多指手势不改变表单状态与心愿返回值', (tester) async {
      final slowEvents = _SlowEventsRepository();
      final slowWishes = _SlowWishesRepository();
      await pumpApp(
        tester,
        state: _paired(),
        stored: {
          'events': _events([
            EventModel(
              id: 'e1',
              name: '相识那天',
              date: _daysFromNow(-100),
              reminderEnabled: true,
              reminderDaysBefore: 1,
            ),
          ]),
          'wishes_data': _wishes([
            WishModel(
              id: 'w1',
              title: '一起看海',
              category: '旅行',
              targetDate: _daysFromNow(30),
              status: WishStatus.planning,
              createdAt: _daysFromNow(-10),
            ),
          ]),
        },
        overrides: [
          eventsRepositoryProvider.overrideWithValue(slowEvents),
          wishesRepositoryProvider.overrideWithValue(slowWishes),
        ],
      );

      // 1. 心愿页：改为已达成，一指按住「计划中」，另一指点慢保存，保存中松开第一指 ->
      //    状态不变、分类/清除日期同样不受影响、写入结果与达成返回值一致（仍弹「心愿达成」）。
      await openWishes(tester);
      await tester.tap(find.text('一起看海'));
      await tester.pumpAndSettle();
      await tapVisible(tester, find.text('已达成'));

      final planningCenter = tester.getCenter(find.text('计划中'));
      final categoryCenter = tester.getCenter(find.text('美食'));
      final clearDateCenter = tester.getCenter(find.byTooltip('清除日期'));
      final statusGesture = await tester.startGesture(planningCenter);
      final categoryGesture = await tester.startGesture(categoryCenter);
      final clearDateGesture = await tester.startGesture(clearDateCenter);

      slowWishes.gate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pump();
      expect(find.text('保存中…'), findsOneWidget);

      await statusGesture.up();
      await categoryGesture.up();
      await clearDateGesture.up();
      await tester.pump();

      expect(
        tester
            .widget<IslandSegmented<WishStatus>>(
                find.byType(IslandSegmented<WishStatus>))
            .value,
        WishStatus.completed,
      );
      expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '旅行'))
            .selected,
        isTrue,
      );
      expect(find.byTooltip('清除日期'), findsOneWidget);

      slowWishes.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('编辑心愿'), findsNothing);
      expect(find.text('心愿达成'), findsOneWidget);
      final prefsAfterWish = await SharedPreferences.getInstance();
      final savedWish =
          (jsonDecode(prefsAfterWish.getString('wishes_data')!) as List).single
              as Map<String, dynamic>;
      expect(savedWish['status'], 'completed');
      expect(savedWish['category'], '旅行');
      expect(savedWish['targetDate'], isNotNull);

      await tester.tap(find.text('以后再说'));
      await tester.pumpAndSettle();

      // 2. 纪念日页：一指按住提醒开关与提前天数，另一指点慢保存，保存中松开 -> 控件状态不变。
      await tester.tap(find.text('纪念日'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('相识那天'));
      await tester.pumpAndSettle();

      final switchGesture =
          await tester.startGesture(tester.getCenter(find.byType(Switch)));
      final daysGesture =
          await tester.startGesture(tester.getCenter(find.text('提前 7 天')));

      slowEvents.gate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('save-button')));
      await tester.pump();
      expect(find.text('保存中…'), findsOneWidget);

      await switchGesture.up();
      await daysGesture.up();
      await tester.pump();

      expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
      expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '提前 1 天'))
            .selected,
        isTrue,
      );

      slowEvents.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('编辑纪念日'), findsNothing);
      final prefsAfterEvent = await SharedPreferences.getInstance();
      final savedEvent =
          (jsonDecode(prefsAfterEvent.getString('events')!) as List).single
              as Map<String, dynamic>;
      expect(savedEvent['reminderEnabled'], isTrue);
      expect(savedEvent['reminderDaysBefore'], 1);
    });
  });

  group('我们', () {
    Future<void> openAppPicker(WidgetTester tester) async {
      final add = find.byKey(const ValueKey('add-blocked'));
      await tester.scrollUntilVisible(add, 200,
          scrollable: find.byType(Scrollable).last);
      await tapCentered(tester, add);
    }

    testWidgets('按需读取本机应用，按名称和包名搜索，添加后显示名称并过滤重复项', (tester) async {
      var reads = 0;
      const apps = {
        'com.example.music': '音乐盒',
        'com.example.news': '今日新闻',
        'com.unionpay': '云闪付',
      };
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('com.ufomiao.love_time/presence'),
        (call) async {
          if (call.method == 'getLaunchableApps') {
            reads++;
            return apps;
          }
          if (call.method == 'getAppName') return apps[call.arguments];
          return null;
        },
      );
      await pumpApp(tester);
      await openTab(tester, '我们');
      expect(reads, 0);
      await openAppPicker(tester);
      expect(find.text('com.unionpay'), findsNothing);
      expect(find.text('今日新闻'), findsOneWidget);

      final search = find.widgetWithText(TextField, '搜索应用名或包名');
      await tester.enterText(search, ' 新闻 ');
      await tester.pumpAndSettle();
      expect(find.text('今日新闻'), findsOneWidget);
      expect(find.text('音乐盒'), findsNothing);
      await tester.enterText(search, 'MUSIC');
      await tester.pumpAndSettle();
      expect(find.text('今日新闻'), findsNothing);
      expect(reads, 1);
      await tester.tap(find.text('音乐盒'));
      await tester.pumpAndSettle();
      expect(presence._value.settings.blockedPackages,
          {...PresenceSettings.defaultBlockedPackages, 'com.example.music'});
      expect(find.widgetWithText(InputChip, '音乐盒'), findsOneWidget);

      await openAppPicker(tester);
      expect(reads, 2);
      expect(find.text('com.example.music'), findsNothing);
      expect(find.text('今日新闻'), findsOneWidget);
    });

    testWidgets('读取应用失败时保留常用应用和手动输入，可重试', (tester) async {
      var reads = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('com.ufomiao.love_time/presence'),
        (call) async {
          if (call.method != 'getLaunchableApps') return null;
          if (++reads == 1) throw PlatformException(code: 'collect_failed');
          return {'com.example.camera': '相机'};
        },
      );
      await pumpApp(tester);
      await openTab(tester, '我们');
      await openAppPicker(tester);
      expect(find.textContaining('无法读取应用列表'), findsOneWidget);
      expect(find.text('微信'), findsOneWidget);
      expect(find.text('手动输入包名'), findsOneWidget);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(find.text('相机'), findsOneWidget);
      expect(find.text('微信'), findsNothing);
      expect(presence._value.settings.blockedPackages,
          PresenceSettings.defaultBlockedPackages);
    });

    testWidgets('生成配对码与输入配对码', (tester) async {
      await pumpApp(tester,
          state: const PresenceState(serverUrl: 'https://example.com'));
      await openTab(tester, '我们');
      expect(find.textContaining('都会共享给对方'), findsOneWidget);

      // 生成与加入前都要先同意共享本机内容，取消则什么都不做。
      await tester.tap(find.byKey(const ValueKey('create-invite')));
      await tester.pumpAndSettle();
      expect(find.textContaining('以前和别人配对时留下的'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('246810'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('create-invite')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('同意并继续'));
      await tester.pumpAndSettle();
      expect(find.text('246810'), findsOneWidget);

      await tester.enterText(find.byKey(const ValueKey('pair-code')), '13579a0');
      await tester.pump();
      await tapCentered(tester, find.byKey(const ValueKey('join-pair')));
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(presence.joined, isNull);

      await tapCentered(tester, find.byKey(const ValueKey('join-pair')));
      await tester.tap(find.text('同意并继续'));
      await tester.pumpAndSettle();
      expect(presence.joined, '135790');
      await tester.drag(find.byType(ListView).last, const Offset(0, 600));
      await tester.pumpAndSettle();
      expect(find.text('已和 TA 连在一起'), findsOneWidget);
    });

    testWidgets('解除配对需要确认', (tester) async {
      await pumpApp(tester, state: _paired());
      await openTab(tester, '我们');
      await tester.tap(find.byKey(const ValueKey('unpair')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(presence.unpaired, isFalse);

      await tester.tap(find.byKey(const ValueKey('unpair')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('解除配对').last);
      await tester.pumpAndSettle();
      expect(presence.unpaired, isTrue);
    });

    testWidgets('切换隐私粒度并移出敏感应用', (tester) async {
      await pumpApp(tester, state: _paired());
      await openTab(tester, '我们');
      await tester.scrollUntilVisible(find.text('TA 能看到具体的应用名称'), 200,
          scrollable: find.byType(Scrollable).last);
      await tapCentered(
        tester,
        find.descendant(
          of: find.byKey(const ValueKey('privacy-位置')),
          matching: find.text('隐藏'),
        ),
      );
      final settings = presence._value.settings;
      expect(settings.locationPrivacy, PrivacyLevel.hidden);
      expect(settings.appPrivacy, PrivacyLevel.exact);

      await tester.scrollUntilVisible(
          find.byKey(const ValueKey('add-blocked')), 200,
          scrollable: find.byType(Scrollable).last);
      await tapCentered(
        tester,
        find.descendant(
          of: find.widgetWithText(InputChip, '支付宝'),
          matching: find.byIcon(Icons.close_rounded),
        ),
      );
      expect(presence._value.settings.blockedPackages,
          isNot(contains('com.eg.android.AlipayGphone')));
    });

    testWidgets('看台预览、暂停一小时与权限自检', (tester) async {
      await pumpApp(tester, state: _paired());
      await openTab(tester, '我们');
      final scrollable = find.byType(Scrollable).last;
      await tester.scrollUntilVisible(
          find.byKey(const ValueKey('pause-oneHour')), 200,
          scrollable: scrollable);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('companion-preview')),
          matching: find.textContaining('“想你了 🥺” 公司'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('pause-oneHour')));
      await tester.pumpAndSettle();
      expect(presence.pauses, [PauseDuration.oneHour]);
      expect(find.textContaining('已暂停分享我的状态'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('resume-sharing')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('pause-oneHour')), findsOneWidget);

      await tester.scrollUntilVisible(find.text('去开启'), 200,
          scrollable: scrollable);
      expect(find.text('还有 1 项需要处理。'), findsOneWidget);
    });
  });
}
