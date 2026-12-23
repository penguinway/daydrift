import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_time/models/event_model.dart';
import 'package:love_time/models/wish_model.dart';
import 'package:love_time/providers/events_provider.dart';
import 'package:love_time/providers/wishes_provider.dart';
import 'package:love_time/repositories/events_repository.dart';
import 'package:love_time/services/notification_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tz_data;

/// 首次读取失败，之后恢复正常。
class _FlakyEventsRepository extends EventsRepository {
  var _failed = false;

  @override
  Future<List<EventModel>> loadEvents() {
    if (!_failed) {
      _failed = true;
      throw StateError('读取失败');
    }
    return super.loadEvents();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const notificationsChannel =
      MethodChannel('dexterous.com/flutter/local_notifications');

  setUpAll(() {
    tz_data.initializeTimeZones();
    // 测试环境不会自动注册插件实现，不注册则调用到不了下面的 mock。
    AndroidFlutterLocalNotificationsPlugin.registerWith();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notificationsChannel, null);
  });

  test('loads saved events when notification rescheduling fails', () async {
    final event = EventModel(
      id: 'event-1',
      name: '纪念日',
      date: DateTime(2024, 5, 20),
    );
    SharedPreferences.setMockInitialValues({
      'events': jsonEncode([event.toJson()]),
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notificationsChannel, (call) async {
      if (call.method == 'cancelAll') {
        throw PlatformException(
          code: 'error',
          message: 'Missing type parameter.',
        );
      }
      return null;
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);

    final events = await container.read(eventsProvider.future);

    expect(events, hasLength(1));
    expect(events.first.id, 'event-1');
  });

  test('deletes event even when notification cancellation fails', () async {
    final event = EventModel(
      id: 'event-1',
      name: '纪念日',
      date: DateTime(2024, 5, 20),
    );
    SharedPreferences.setMockInitialValues({
      'events': jsonEncode([event.toJson()]),
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notificationsChannel, (call) async {
      if (call.method == 'cancel') {
        throw PlatformException(
          code: 'error',
          message: 'Missing type parameter.',
        );
      }
      return null;
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(eventsProvider.future);

    await container.read(eventsProvider.notifier).deleteEvent('event-1');

    expect(container.read(eventsProvider).valueOrNull, isEmpty);
    final prefs = await SharedPreferences.getInstance();
    expect(jsonDecode(prefs.getString('events')!) as List<dynamic>, isEmpty);
  });

  EventModel event(String id, {bool reminder = false, DateTime? date}) =>
      EventModel(
        id: id,
        name: id,
        date: date ?? DateTime(2024, 5, 20),
        reminderEnabled: reminder,
      );

  WishModel wish(String id, {WishStatus status = WishStatus.todo}) => WishModel(
        id: id,
        title: '看极光',
        category: '旅行',
        status: status,
        createdAt: DateTime(2026, 1, 1),
      );

  ProviderContainer createContainer([List<Override> overrides = const []]) {
    final container = ProviderContainer(overrides: overrides);
    addTearDown(container.dispose);
    return container;
  }

  Future<List<String>> storedIds(String key) async {
    final prefs = await SharedPreferences.getInstance();
    return [
      for (final item in jsonDecode(prefs.getString(key)!) as List<dynamic>)
        (item as Map<String, dynamic>)['id'] as String,
    ];
  }

  group('数据防覆盖', () {
    test('数据损坏时事件与心愿的写操作均报错且不改动原数据', () async {
      SharedPreferences.setMockInitialValues({
        'events': '{损坏',
        'wishes_data': '[{"id":"w"}]',
      });
      final container = createContainer();

      final events = container.read(eventsProvider.notifier);
      await expectLater(events.addEvent(event('new')), throwsA(anything));
      await expectLater(
        events.updateEvent(event('new'), from: event('new')),
        throwsA(anything),
      );
      await expectLater(events.deleteEvent('new'), throwsA(anything));
      final wishes = container.read(wishesProvider.notifier);
      await expectLater(wishes.addWish(wish('new')), throwsA(anything));
      await expectLater(
        wishes.updateWish(wish('new'), from: wish('new')),
        throwsA(anything),
      );
      await expectLater(wishes.deleteWish('new'), throwsA(anything));

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('events'), '{损坏');
      expect(prefs.getString('wishes_data'), '[{"id":"w"}]');
    });

    test('首次读取失败后恢复，写入保留旧数据', () async {
      SharedPreferences.setMockInitialValues({
        'events': jsonEncode([event('old').toJson()]),
      });
      final container = createContainer([
        eventsRepositoryProvider.overrideWithValue(_FlakyEventsRepository()),
      ]);

      await container.read(eventsProvider.notifier).addEvent(event('new'));

      expect(await storedIds('events'), ['old', 'new']);
      expect(container.read(eventsProvider).requireValue, hasLength(2));
    });

    test('加载中写入及并发写入均不丢数据', () async {
      SharedPreferences.setMockInitialValues({
        'events': jsonEncode([event('old').toJson()]),
        'wishes_data': jsonEncode([wish('old').toJson()]),
      });
      final container = createContainer();

      final events = container.read(eventsProvider.notifier);
      final wishes = container.read(wishesProvider.notifier);
      expect(container.read(eventsProvider).isLoading, isTrue);
      await Future.wait([
        events.addEvent(event('a')),
        events.addEvent(event('b')),
        wishes.addWish(wish('a')),
        wishes.addWish(wish('b')),
      ]);

      expect(await storedIds('events'), ['old', 'a', 'b']);
      expect(await storedIds('wishes_data'), ['old', 'a', 'b']);
      expect(container.read(eventsProvider).requireValue, hasLength(3));
    });

    test('invalidate 后可重新加载并继续写入', () async {
      SharedPreferences.setMockInitialValues({});
      final container = createContainer();
      await container.read(eventsProvider.notifier).addEvent(event('a'));
      await container.read(wishesProvider.notifier).addWish(wish('a'));
      await container.read(wishCategoriesProvider.future);

      container.invalidate(eventsProvider);
      container.invalidate(wishesProvider);
      container.invalidate(wishCategoriesProvider);

      expect(await container.read(eventsProvider.future), hasLength(1));
      expect(await container.read(wishesProvider.future), hasLength(1));
      expect(await container.read(wishCategoriesProvider.future), isNotEmpty);
      await container.read(eventsProvider.notifier).addEvent(event('b'));
      expect(await storedIds('events'), ['a', 'b']);
    });
  });

  group('心愿转纪念日', () {
    test('重复或并发转化只创建一次，编辑后仍可去重', () async {
      SharedPreferences.setMockInitialValues({});
      final container = createContainer();
      final notifier = container.read(eventsProvider.notifier);
      final done = wish('w', status: WishStatus.completed)
          .copyWith(completedAt: DateTime(2026, 3, 4, 21, 30));

      final results = await Future.wait([
        notifier.addEventFromWish(done),
        notifier.addEventFromWish(done),
      ]);
      expect(results.map((r) => r.created), [true, false]);
      final created = results.first.event;
      expect(results.last.event.id, created.id);
      expect(created.name, '看极光');
      expect(created.date, DateTime(2026, 3, 4));

      // 编辑页构造的事件不含 sourceWishId。
      await notifier.updateEvent(event(created.id), from: created);
      expect((await notifier.addEventFromWish(done)).created, isFalse);
      expect(await storedIds('events'), [created.id]);
    });

    test('未完成的心愿不能转化', () {
      SharedPreferences.setMockInitialValues({});
      final notifier = createContainer().read(eventsProvider.notifier);
      expect(() => notifier.addEventFromWish(wish('w')), throwsArgumentError);
    });

    test('完成时间随状态记录、保留与清除', () async {
      SharedPreferences.setMockInitialValues({});
      final container = createContainer();
      final notifier = container.read(wishesProvider.notifier);
      DateTime? completedAt() =>
          container.read(wishesProvider).requireValue.single.completedAt;

      await notifier.addWish(wish('w'));
      expect(completedAt(), isNull);
      final done = wish('w', status: WishStatus.completed);
      await notifier.updateWish(done, from: wish('w'));
      final first = completedAt();
      expect(first, isNotNull);
      await notifier.updateWish(done, from: done);
      expect(completedAt(), first);
      await notifier.updateWish(wish('w'), from: done);
      expect(completedAt(), isNull);
    });
  });

  group('rescheduleAll', () {
    late List<MethodCall> calls;

    void mockPending(List<int> ids) {
      calls = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(notificationsChannel, (call) async {
        calls.add(call);
        if (call.method == 'pendingNotificationRequests') {
          return [
            for (final id in ids)
              {'id': id, 'title': '', 'body': '', 'payload': ''},
          ];
        }
        return null;
      });
    }

    List<int> idsOf(String method) => [
          for (final call in calls)
            if (call.method == method)
              (call.arguments as Map<Object?, Object?>)['id']! as int,
        ];

    // zonedSchedule 会拒绝早于真实当前时间的时刻，因此使用远期日期。
    final target = event('e', reminder: true, date: DateTime(2090, 5, 20));

    test('取消失效提醒并排程，不调用 cancelAll', () async {
      mockPending([7]);
      await NotificationService()
          .rescheduleAll([target], now: DateTime(2090, 5, 20, 7));

      expect(idsOf('cancel'), [7]);
      expect(idsOf('zonedSchedule'), [target.notificationId]);
      expect(calls.map((c) => c.method), isNot(contains('cancelAll')));
    });

    test('今天已到点但尚未送达的提醒保持原样，次日再重排', () async {
      mockPending([target.notificationId]);
      await NotificationService()
          .rescheduleAll([target], now: DateTime(2090, 5, 20, 8, 5));
      expect(idsOf('cancel'), isEmpty);
      expect(idsOf('zonedSchedule'), isEmpty);

      await NotificationService()
          .rescheduleAll([target], now: DateTime(2090, 5, 21));
      expect(idsOf('zonedSchedule'), [target.notificationId]);
    });

    test('不申请精确闹钟权限', () async {
      mockPending([]);
      await NotificationService().requestPermission();
      expect(
        calls.map((c) => c.method),
        contains('requestNotificationsPermission'),
      );
      expect(
        calls.map((c) => c.method),
        isNot(contains('requestExactAlarmsPermission')),
      );
    });
  });
}
