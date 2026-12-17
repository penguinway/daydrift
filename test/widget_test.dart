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
import 'package:love_time/providers/presence_provider.dart';
import 'package:love_time/screens/now_screen.dart';
import 'package:love_time/services/presence_sync_service.dart';
import 'package:love_time/widgets/resonance_glow.dart';
import 'package:love_time/widgets/trip_card.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  group('我们', () {
    testWidgets('生成配对码与输入配对码', (tester) async {
      await pumpApp(tester,
          state: const PresenceState(serverUrl: 'https://example.com'));
      await openTab(tester, '我们');
      await tester.tap(find.byKey(const ValueKey('create-invite')));
      await tester.pumpAndSettle();
      expect(find.text('246810'), findsOneWidget);

      await tester.enterText(find.byKey(const ValueKey('pair-code')), '13579a0');
      await tester.pump();
      await tapCentered(tester, find.byKey(const ValueKey('join-pair')));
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
