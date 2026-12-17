import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_time/services/home_widget_service.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.ufomiao.love_time/widget');
  final messenger = binding.defaultBinaryMessenger;

  late List<MethodCall> calls;
  late bool pending;
  late HomeWidgetService service;

  /// 模拟原生侧：记录点按并发出提示。
  Future<void> tapWidget() async {
    pending = true;
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(const MethodCall('onOpenNow')),
      (_) {},
    );
    await pumpEventQueue();
  }

  setUp(() {
    calls = [];
    pending = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method != 'consumeOpenNow') return true;
      final value = pending;
      pending = false;
      return value;
    });
    service = HomeWidgetService();
  });

  tearDown(() {
    service.dispose();
    messenger.setMockMethodCallHandler(channel, null);
  });

  final updatedAt = DateTime.utc(2026, 3, 1, 8, 30);
  HomeWidgetData sample({bool paired = true, bool paused = false}) =>
      HomeWidgetData(
        partnerStatus: '正在听音乐',
        distanceText: '3.2 公里',
        updatedAt: updatedAt,
        paired: paired,
        paused: paused,
        eventTitle: '在一起',
        eventDate: DateTime(2024, 2, 9, 23, 59),
      );

  group('数据映射', () {
    test('传递全部字段，纪念日只保留日历日期', () async {
      expect(await service.update(sample()), isTrue);
      expect(calls.single.method, 'update');
      expect(calls.single.arguments, {
        'paired': true,
        'paused': false,
        'partnerStatus': '正在听音乐',
        'distanceText': '3.2 公里',
        'updatedAt': updatedAt.millisecondsSinceEpoch,
        'eventTitle': '在一起',
        'eventDate': '2024-02-09',
      });
    });

    test('未配对时不带任何伴侣数据，仍保留纪念日', () {
      final map = sample(paired: false, paused: true).toMap();
      expect(map['paired'], isFalse);
      expect(map['paused'], isFalse);
      expect(map['partnerStatus'], isNull);
      expect(map['distanceText'], isNull);
      expect(map['updatedAt'], isNull);
      expect(map['eventTitle'], '在一起');
    });

    test('暂停时不带状态与距离', () {
      final map = sample(paused: true).toMap();
      expect(map['paused'], isTrue);
      expect(map['partnerStatus'], isNull);
      expect(map['distanceText'], isNull);
      expect(map['updatedAt'], isNotNull);
    });

    test('纪念日缺少标题或日期时整体省略', () {
      expect(const HomeWidgetData(eventTitle: '在一起').toMap()['eventTitle'],
          isNull);
      expect(HomeWidgetData(eventDate: updatedAt).toMap()['eventDate'], isNull);
    });

    test('内容相同则相等', () {
      expect(sample(), sample());
      expect(sample().hashCode, sample().hashCode);
      expect(sample(), isNot(sample(paused: true)));
    });
  });

  test('clearPartner 通知原生侧清除', () async {
    expect(await service.clearPartner(), isTrue);
    expect(calls.single.method, 'clearPartner');
  });

  test('通道不可用或出错时返回 false', () async {
    messenger.setMockMethodCallHandler(
        channel, (_) async => throw PlatformException(code: 'failed'));
    expect(await service.clearPartner(), isFalse);
    messenger.setMockMethodCallHandler(channel, null);
    expect(await service.update(sample()), isFalse);
    expect(await service.consumeOpenNow(), isFalse);
  });

  group('从小组件打开此刻', () {
    test('冷启动：读取一次后清除', () async {
      pending = true;
      expect(await service.consumeOpenNow(), isTrue);
      expect(await service.consumeOpenNow(), isFalse);
    });

    test('冷启动：开始监听时补发', () async {
      pending = true;
      var opened = 0;
      service.openNowRequests.listen((_) => opened++);
      await pumpEventQueue();
      expect(opened, 1);
    });

    test('普通启动不触发', () async {
      var opened = 0;
      service.openNowRequests.listen((_) => opened++);
      await pumpEventQueue();
      expect(opened, 0);
    });

    test('热启动：每次点按触发一次', () async {
      var opened = 0;
      service.openNowRequests.listen((_) => opened++);
      await pumpEventQueue();
      await tapWidget();
      await tapWidget();
      expect(opened, 2);
    });

    test('尚无监听者时不丢失请求', () async {
      await tapWidget();
      expect(pending, isTrue);
      var opened = 0;
      service.openNowRequests.listen((_) => opened++);
      await pumpEventQueue();
      expect(opened, 1);
    });
  });
}
