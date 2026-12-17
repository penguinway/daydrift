import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:love_time/models/event_model.dart';
import 'package:love_time/models/presence_models.dart';
import 'package:love_time/providers/events_provider.dart';
import 'package:love_time/providers/home_widget_provider.dart';
import 'package:love_time/providers/presence_provider.dart';

class _FakePresence extends PresenceNotifier {
  _FakePresence(this.initial);

  final PresenceState initial;

  @override
  Future<PresenceState> build() async => initial;

  void emit(PresenceState next) => state = AsyncData(next);
}

class _FakeEvents extends EventsNotifier {
  _FakeEvents(this.load);

  final Future<List<EventModel>> Function() load;

  @override
  Future<List<EventModel>> build() => load();

  void emit(List<EventModel> next) => state = AsyncData(next);
}

final _updatedAt = DateTime.utc(2026, 3, 1, 8, 30);

PresenceState _paired({
  String partnerId = 'partner',
  String app = '网易云音乐',
  bool paused = false,
}) =>
    PresenceState(
      partnerId: partnerId,
      connection: SyncConnection.online,
      partner: paused
          ? PresenceSnapshot(paused: true, updatedAt: _updatedAt)
          : PresenceSnapshot(
              point: const LatLng(31.24, 121.50),
              accuracy: 20,
              place: '公司',
              appName: app,
              updatedAt: _updatedAt,
            ),
      myFix: LocationFix(
          point: const LatLng(31.22, 121.47),
          accuracy: 15,
          timestamp: _updatedAt),
      distanceMeters: paused ? null : 3620,
    );

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.ufomiao.love_time/widget');

  late List<MethodCall> calls;
  late bool succeeds;

  setUp(() {
    calls = [];
    succeeds = true;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
        (call) async {
      calls.add(call);
      return succeeds;
    });
  });

  tearDown(() =>
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

  final together = EventModel(id: 'a', name: '在一起', date: DateTime(2024, 2, 9));

  late _FakePresence presence;
  late _FakeEvents events;

  List<Override> overrides(
    PresenceState state, {
    Future<List<EventModel>> Function()? load,
  }) {
    presence = _FakePresence(state);
    events = _FakeEvents(load ?? () async => [together]);
    return [
      presenceProvider.overrideWith(() => presence),
      eventsProvider.overrideWith(() => events),
      homeWidgetRetryProvider.overrideWithValue(const Duration(milliseconds: 5)),
    ];
  }

  Future<void> start(
    PresenceState state, {
    Future<List<EventModel>> Function()? load,
  }) async {
    final container =
        ProviderContainer(overrides: overrides(state, load: load));
    addTearDown(container.dispose);
    container.read(homeWidgetProvider);
    await pumpEventQueue();
  }

  List<String> methods() => [for (final call in calls) call.method];
  Map<Object?, Object?> last() => calls.last.arguments as Map<Object?, Object?>;

  group('推送', () {
    test('汇总伴侣状态、距离与纪念日，不含坐标', () async {
      await start(_paired());
      expect(methods(), ['update']);
      expect(last(), {
        'paired': true,
        'paused': false,
        'partnerStatus': '公司 · 🎵 网易云音乐',
        'distanceText': '3.6 公里',
        'updatedAt': _updatedAt.millisecondsSinceEpoch,
        'eventTitle': '在一起',
        'eventDate': '2024-02-09',
      });
    });

    test('状态与纪念日变化时更新，内容不变时不重复推送', () async {
      await start(_paired());
      presence.emit(_paired().copyWith(partnerViewing: true));
      await pumpEventQueue();
      expect(calls, hasLength(1));

      presence.emit(_paired(app: '微信'));
      await pumpEventQueue();
      expect(last()['partnerStatus'], contains('微信'));

      events.emit([]);
      await pumpEventQueue();
      expect(last()['eventTitle'], isNull);
      expect(calls, hasLength(3));
    });

    test('TA 暂停分享时标记暂停；我暂停时仍显示 TA 的状态', () async {
      await start(_paired(paused: true));
      expect(last()['paused'], isTrue);
      expect(last()['partnerStatus'], isNull);

      presence.emit(_paired().copyWith(
        pausedUntil: () => DateTime(2030),
        distanceMeters: () => null,
      ));
      await pumpEventQueue();
      expect(last()['paused'], isFalse);
      expect(last()['partnerStatus'], contains('网易云音乐'));
      expect(last()['distanceText'], isNull);
    });

    test('纪念日加载完成前不推送，读取失败时仍推送伴侣状态', () async {
      final gate = Completer<List<EventModel>>();
      await start(_paired(), load: () => gate.future);
      expect(calls, isEmpty);
      gate.completeError(const FormatException());
      await pumpEventQueue();
      expect(last()['partnerStatus'], contains('网易云音乐'));
      expect(last()['eventTitle'], isNull);
    });

    test('离线启动时保留上次内容，连上后更新', () async {
      const offline = PresenceState(partnerId: 'partner');
      await start(offline);
      expect(calls, isEmpty);
      presence.emit(offline.copyWith(connection: SyncConnection.online));
      await pumpEventQueue();
      expect(last()['paired'], isTrue);
      expect(last()['partnerStatus'], isNull);
    });

    test('失败后自动重试', () async {
      succeeds = false;
      await start(_paired());
      expect(calls, hasLength(1));
      succeeds = true;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(calls, hasLength(2));
    });
  });

  group('解绑', () {
    final unpaired = _paired().copyWith(
      partnerId: () => null,
      partner: () => null,
      distanceMeters: () => null,
    );

    test('立即清除，之后不再带伴侣数据，纪念日保留', () async {
      await start(_paired());
      presence.emit(unpaired);
      await pumpEventQueue();
      expect(methods(), ['update', 'clearPartner', 'update']);
      expect(last()['paired'], isFalse);
      expect(last()['partnerStatus'], isNull);
      expect(last()['updatedAt'], isNull);
      expect(last()['eventTitle'], '在一起');
    });

    test('推送途中解绑，清除排在旧更新之后', () async {
      await start(_paired());
      presence.emit(_paired(app: '微信'));
      presence.emit(_paired(app: '抖音'));
      presence.emit(unpaired);
      await pumpEventQueue();
      expect(methods(), ['update', 'update', 'clearPartner', 'update']);
      expect(calls.toString(), isNot(contains('抖音')));
      expect(last()['paired'], isFalse);
    });

    test('纪念日尚未加载也会清除', () async {
      await start(_paired(), load: () => Completer<List<EventModel>>().future);
      presence.emit(unpaired);
      await pumpEventQueue();
      expect(methods(), ['clearPartner']);
    });

    test('清除失败会重试，期间不推送其他内容', () async {
      await start(_paired());
      succeeds = false;
      presence.emit(unpaired);
      await pumpEventQueue();
      expect(methods(), ['update', 'clearPartner']);
      succeeds = true;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(methods().skip(2), ['clearPartner', 'update']);
    });

    test('更换配对对象时先清除旧对象', () async {
      await start(_paired());
      presence.emit(const PresenceState(partnerId: 'other'));
      await pumpEventQueue();
      expect(methods(), ['update', 'clearPartner', 'update']);
      expect(last()['partnerStatus'], isNull);
    });
  });

  testWidgets('没有帧时仍会更新与清除', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: overrides(_paired()),
      child: Consumer(builder: (_, ref, _) {
        ref.watch(homeWidgetProvider);
        return const SizedBox();
      }),
    ));
    await tester.pump();
    expect(methods(), ['update']);
    for (final state in const [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.detached,
    ]) {
      binding.handleAppLifecycleStateChanged(state);
    }
    addTearDown(() =>
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));

    // 以下只处理微任务，不触发任何帧。
    presence.emit(_paired(app: '微信'));
    await tester.idle();
    expect(last()['partnerStatus'], contains('微信'));

    events.emit([]);
    await tester.idle();
    expect(last()['eventTitle'], isNull);

    presence.emit(const PresenceState());
    await tester.idle();
    expect(methods().skip(3), ['clearPartner', 'update']);
  });

  test('最近的纪念日取下一个重要日子最早的', () {
    final today = DateTime(2026, 3, 1);
    final trip = EventModel(id: 'b', name: '旅行', date: DateTime(2026, 3, 20));
    final met = EventModel(id: 'c', name: '相识', date: DateTime(2023, 3, 5));
    expect(nearestEvent([together, trip, met], today)?.name, '相识');
    expect(nearestEvent([together, trip, met], DateTime(2026, 3, 10))?.name, '旅行');
    expect(nearestEvent([], today), isNull);
  });
}
