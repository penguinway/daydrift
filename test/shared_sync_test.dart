import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_time/models/event_model.dart';
import 'package:love_time/models/presence_models.dart';
import 'package:love_time/models/wish_model.dart';
import 'package:love_time/providers/events_provider.dart';
import 'package:love_time/providers/presence_provider.dart';
import 'package:love_time/providers/shared_sync_provider.dart';
import 'package:love_time/providers/wishes_provider.dart';
import 'package:love_time/repositories/presence_repository.dart';
import 'package:love_time/services/presence_sync_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tz_data;

/// 按 server/README.md 的 POST /api/sync 语义在内存中模拟服务端。
class _SharedServer {
  String epoch = 'epoch-1';
  int revision = 0;
  final items = <String, ({int revision, Map<String, dynamic> wire})>{};
  final requests = <Map<String, dynamic>>[];
  PresenceException? failure;

  Map<String, dynamic> handle(Map<String, dynamic> body) {
    final request = jsonDecode(jsonEncode(body)) as Map<String, dynamic>;
    requests.add(request);
    if (request['epoch'] != epoch) return {'epoch': epoch, 'reset': true};
    for (final change in request['changes'] as List<dynamic>) {
      final c = change as Map<String, dynamic>;
      final key = '${c['kind']}/${c['id']}';
      if (c['ifAbsent'] == true && items.containsKey(key)) continue;
      put(
        c['kind'] as String,
        c['id'] as String,
        c['data'] as Map<String, dynamic>?,
      );
    }
    final since = request['since'] as int;
    final changes = items.values.where((i) => i.revision > since).toList()
      ..sort((a, b) => a.revision.compareTo(b.revision));
    return {
      'epoch': epoch,
      'revision': revision,
      'more': false,
      'changes': [for (final c in changes) c.wire],
    };
  }

  /// 模拟对方写入。
  void put(String kind, String id, Map<String, dynamic>? data) {
    items['$kind/$id'] = (
      revision: ++revision,
      wire: {'kind': kind, 'id': id, 'data': data},
    );
  }

  Map<String, dynamic>? data(String kind, String id) =>
      items['$kind/$id']?.wire['data'] as Map<String, dynamic>?;
}

class _FakeSync extends PresenceSyncService {
  _FakeSync(this.server) : super(PresenceRepository());

  final _SharedServer server;
  final controller = StreamController<SyncEvent>.broadcast();
  String? partnerId = 'partner-1';

  @override
  Stream<SyncEvent> get events => controller.stream;

  @override
  PairCredentials? get credentials => PairCredentials(
    serverUrl: 'https://example.com',
    deviceId: 'me',
    token: 't' * 43,
    partnerId: partnerId,
  );

  @override
  Future<({Map<String, dynamic> json, String partnerId})> syncShared(
    Map<String, dynamic> body,
  ) async {
    await Future<void>.delayed(Duration.zero);
    if (server.failure case final failure?) throw failure;
    return (json: server.handle(body), partnerId: partnerId!);
  }
}

Future<void> _until(bool Function() done, String what) async {
  for (var i = 0; i < 200; i++) {
    if (done()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('等待超时：$what');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const notifications = MethodChannel(
    'dexterous.com/flutter/local_notifications',
  );

  setUpAll(() {
    tz_data.initializeTimeZones();
    AndroidFlutterLocalNotificationsPlugin.registerWith();
  });

  late _SharedServer server;
  late _FakeSync sync;
  late ProviderContainer container;

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notifications, (_) async => null);
    server = _SharedServer();
    sync = _FakeSync(server);
  });

  tearDown(() {
    container.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notifications, null);
  });

  EventModel event(String id, String name) =>
      EventModel(id: id, name: name, date: DateTime(2024, 5, 20));

  WishModel wish(String id) => WishModel(
    id: id,
    title: '看极光',
    category: '旅行',
    createdAt: DateTime(2026, 1, 1),
  );

  Future<void> start(Map<String, Object> prefs) async {
    SharedPreferences.setMockInitialValues(prefs);
    container = ProviderContainer(
      overrides: [
        presenceSyncProvider.overrideWithValue(sync),
        sharedSyncDebounceProvider.overrideWithValue(Duration.zero),
      ],
    );
    container.listen(sharedSyncProvider, (_, _) {});
    await container.read(eventsProvider.future);
    await container.read(wishesProvider.future);
  }

  List<String> eventNames() => [
    for (final e in container.read(eventsProvider).value!) e.name,
  ];

  test('配对后首次同步取并集，冲突时以服务端为准', () async {
    server.put('event', 'shared', {
      ...event('shared', '对方的名字').toJson()..remove('id'),
    });
    server.put('event', 'theirs', event('theirs', 'TA 的纪念日').toJson());
    await start({
      'events': jsonEncode([
        event('shared', '我的名字').toJson(),
        event('mine', '我的纪念日').toJson(),
      ]),
      'wishes_data': jsonEncode([wish('w1').toJson()]),
    });

    sync.controller.add(const ConnectionChanged(SyncConnection.online));
    await _until(
      () => container.read(sharedSyncProvider).syncedAt != null,
      '首次同步',
    );

    expect(eventNames(), unorderedEquals(['对方的名字', '我的纪念日', 'TA 的纪念日']));
    expect(server.data('event', 'mine')?['name'], '我的纪念日');
    expect(server.data('event', 'shared')?['name'], '对方的名字');
    expect(server.data('wish', 'w1')?['title'], '看极光');
    expect(server.items.keys, contains('category/旅行'));
    // 首次请求没有 epoch，只取得 epoch，不带任何变更。
    expect(server.requests.first['changes'], isEmpty);
  });

  test('本地修改上报，对方的修改与删除经通知拉取', () async {
    await start({});
    sync.controller.add(const ConnectionChanged(SyncConnection.online));
    await _until(
      () => container.read(sharedSyncProvider).syncedAt != null,
      '首次同步',
    );

    await container.read(eventsProvider.notifier).addEvent(event('e1', '初见'));
    await container.read(wishCategoriesProvider.notifier).addCategory('露营');
    await _until(() => server.data('event', 'e1') != null, '上报新增');
    await _until(() => server.items.containsKey('category/露营'), '上报分类');

    server.put('event', 'e1', {
      ...event('e1', 'TA 改的名字').toJson()..remove('id'),
    });
    server.put('wish', 'w2', wish('w2').toJson()..remove('id'));
    sync.controller.add(const SharedDataChanged());
    await _until(() => eventNames().contains('TA 改的名字'), '拉取修改');
    await _until(
      () => container.read(wishesProvider).value!.any((w) => w.id == 'w2'),
      '拉取心愿',
    );

    server.put('event', 'e1', null);
    sync.controller.add(const SharedDataChanged());
    await _until(() => eventNames().isEmpty, '拉取删除');

    await container.read(wishesProvider.notifier).deleteWish('w2');
    await _until(
      () =>
          server.items.containsKey('wish/w2') &&
          server.data('wish', 'w2') == null,
      '上报删除',
    );
  });

  test('未配对时不记录，服务端过旧时停止重试并提示', () async {
    sync.partnerId = null;
    await start({});
    await container.read(eventsProvider.notifier).addEvent(event('e1', '初见'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(server.requests, isEmpty);

    sync.partnerId = 'partner-1';
    server.failure = const PresenceException(
      PresenceErrorKind.unsupported,
      '服务端需要升级，才能同步纪念日和心愿',
    );
    sync.controller.add(const ConnectionChanged(SyncConnection.online));
    await _until(
      () => container.read(sharedSyncProvider).error != null,
      '识别旧服务端',
    );
    expect(container.read(sharedSyncProvider).error, contains('升级'));

    // 服务端升级并重新连上后，补传配对前已有的数据。
    server.failure = null;
    sync.controller.add(const ConnectionChanged(SyncConnection.online));
    await _until(() => server.data('event', 'e1') != null, '补传本地数据');
  });

  test('切换配对对象后从头合并', () async {
    await start({
      'events': jsonEncode([event('e1', '初见').toJson()]),
    });
    sync.controller.add(const ConnectionChanged(SyncConnection.online));
    await _until(() => server.data('event', 'e1') != null, '首次同步');

    // 新的配对：服务端数据为空且 epoch 不同。
    server
      ..epoch = 'epoch-2'
      ..items.clear()
      ..revision = 0;
    sync.partnerId = 'partner-2';
    sync.controller.add(const PairChanged('partner-2'));
    sync.controller.add(const ConnectionChanged(SyncConnection.online));
    await _until(() => server.data('event', 'e1') != null, '向新配对补传');
    expect(eventNames(), ['初见']);
  });

  test('提醒只在本机设置，不随同步传给对方', () async {
    final mine = EventModel(
      id: 'e1',
      name: '初见',
      date: DateTime(2024, 5, 20),
      reminderEnabled: true,
      reminderDaysBefore: 3,
      reminderHour: 21,
    );
    await start({
      'events': jsonEncode([mine.toJson()]),
    });
    sync.controller.add(const ConnectionChanged(SyncConnection.online));
    await _until(() => server.data('event', 'e1') != null, '首次同步');
    expect(
      server.data('event', 'e1')!.keys,
      isNot(anyElement(isIn(EventModel.localKeys))),
    );

    // 只改提醒不上报。
    final count = server.requests.length;
    await container
        .read(eventsProvider.notifier)
        .updateEvent(mine.copyWith(reminderHour: 8));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(server.requests, hasLength(count));

    // 对方改名后，本机的提醒设置保持不变；对方新增的默认不提醒。
    server.put('event', 'e1', {
      'name': 'TA 改的名字',
      'date': '2024-05-20T00:00:00.000',
    });
    server.put('event', 'e2', {
      'name': 'TA 的纪念日',
      'date': '2024-06-01T00:00:00.000',
      'reminderEnabled': true,
    });
    sync.controller.add(const SharedDataChanged());
    await _until(() => eventNames().contains('TA 的纪念日'), '拉取');
    final events = {
      for (final e in container.read(eventsProvider).value!) e.id: e,
    };
    expect(events['e1']!.name, 'TA 改的名字');
    expect(events['e1']!.reminderEnabled, isTrue);
    expect(events['e1']!.reminderDaysBefore, 3);
    expect(events['e1']!.reminderHour, 8);
    expect(events['e2']!.reminderEnabled, isFalse);
  });

  test('同一心愿转化出的纪念日在两端合为一条', () async {
    final completed = wish(
      'w1',
    ).copyWith(status: WishStatus.completed, completedAt: DateTime(2026, 2, 1));
    // 由心愿推出的 ID 在两台手机上一致。
    expect(wishEventId('w1'), wishEventId('w1'));
    expect(wishEventId('w1'), isNot(wishEventId('w2')));

    // 配对前各自转化过：本机是旧版随机 ID，对方是另一个 ID。
    final legacy = EventModel(
      id: 'zzz-legacy',
      name: '看极光',
      date: DateTime(2026, 2, 1),
      reminderEnabled: true,
      sourceWishId: 'w1',
    );
    server.put('event', 'aaa-partner', {
      'name': '看极光',
      'date': '2026-02-01T00:00:00.000',
      'sourceWishId': 'w1',
    });
    await start({
      'events': jsonEncode([legacy.toJson()]),
      'wishes_data': jsonEncode([completed.toJson()]),
    });
    sync.controller.add(const ConnectionChanged(SyncConnection.online));
    await _until(
      () =>
          server.items.containsKey('event/zzz-legacy') &&
          server.data('event', 'zzz-legacy') == null,
      '上报去重后的删除',
    );
    final events = container.read(eventsProvider).value!;
    expect(events, hasLength(1));
    expect(events.single.id, 'aaa-partner');
    // 被去掉的那条开着提醒，保留的那条接过提醒设置。
    expect(events.single.reminderEnabled, isTrue);

    // 已转化过的心愿不会再转化。
    final result = await container
        .read(eventsProvider.notifier)
        .addEventFromWish(completed);
    expect(result.created, isFalse);
  });
}
