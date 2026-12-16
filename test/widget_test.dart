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

  setUp(() {
    SharedPreferences.setMockInitialValues({});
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

    testWidgets('小屏与大字号下各页不溢出', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 1.6;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await pumpApp(
        tester,
        state: _paired(),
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
