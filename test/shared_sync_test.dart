import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
import 'package:love_time/repositories/events_repository.dart';
import 'package:love_time/repositories/presence_repository.dart';
import 'package:love_time/repositories/shared_sync_repository.dart';
import 'package:love_time/repositories/wishes_repository.dart';
import 'package:love_time/services/presence_sync_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tz_data;

/// 按 server/README.md 的 POST /api/sync 语义在内存中模拟服务端。
class _SharedServer {
  String epoch = 'epoch-1';
  int revision = 0;
  final items = <String, ({int revision, Map<String, dynamic> wire})>{};
  final requests = <Map<String, dynamic>>[];
  final ops = <String>{};
  int capacity = 5000;
  PresenceException? failure;

  /// 下一次请求照常写入，但响应丢失。
  bool loseResponse = false;

  /// 请求处理完、响应返回前调用，参数为请求中的条目。抛错表示响应丢失。
  void Function(Set<String> keys)? onHandled;

  /// 反向代理对请求体的限制，超出时返回 413。
  int? proxyLimit;

  Map<String, dynamic> handle(Map<String, dynamic> body) {
    final raw = jsonEncode(body);
    expect(utf8.encode(raw).length, lessThanOrEqualTo(64 * 1024));
    if (proxyLimit case final limit? when utf8.encode(raw).length > limit) {
      throw const PresenceException(
        PresenceErrorKind.tooLarge,
        '同步内容超过服务器允许的大小',
      );
    }
    final request = jsonDecode(raw) as Map<String, dynamic>;
    requests.add(request);
    if (request['epoch'] != epoch) return {'epoch': epoch, 'reset': true};
    final incoming = (request['changes'] as List<dynamic>)
        .cast<Map<String, dynamic>>();
    expect(incoming.length, lessThanOrEqualTo(100));
    for (final c in incoming) {
      final data = c['data'];
      if ((c['id'] as String).codeUnits.any((u) => u < 32) ||
          (data != null && utf8.encode(jsonEncode(data)).length > 8192)) {
        throw const PresenceException(
          PresenceErrorKind.unsupported,
          '服务端需要升级，才能同步纪念日和心愿',
        );
      }
    }
    final rejected = <Map<String, dynamic>>[];
    final skipped = <String>{};
    for (final c in incoming) {
      final key = '${c['kind']}/${c['id']}';
      final op = c['op'] as String?;
      if (op != null) {
        expect(op.length, inInclusiveRange(1, 64));
        expect(op.codeUnits, everyElement(greaterThanOrEqualTo(32)));
      }
      if (op != null && ops.contains(op)) {
        skipped.add(key);
        continue;
      }
      if (c['ifAbsent'] == true) {
        if (items.containsKey(key)) {
          skipped.add(key);
          continue;
        }
        if (c['data'] == null) continue;
      }
      if (!items.containsKey(key) && items.length >= capacity) {
        rejected.add({'kind': c['kind'], 'id': c['id']});
        continue;
      }
      put(
        c['kind'] as String,
        c['id'] as String,
        c['data'] as Map<String, dynamic>?,
      );
      if (op != null) ops.add(op);
    }
    final since = request['since'] as int;
    final changes = items.values.where((i) => i.revision > since).toList()
      ..sort((a, b) => a.revision.compareTo(b.revision));
    final page = changes.take(200).toList();
    final more = changes.length > page.length;
    final response = {
      'epoch': epoch,
      'revision': more ? page.last.revision : revision,
      'more': more,
      'changes': [
        for (final c in page) c.wire,
        for (final key in skipped)
          if (!page.contains(items[key])) items[key]!.wire,
      ],
      'rejected': rejected,
    };
    onHandled?.call({for (final c in incoming) '${c['kind']}/${c['id']}'});
    return response;
  }

  /// 模拟对方写入。真实服务端返回的键按字母排序。
  void put(String kind, String id, Map<String, dynamic>? data) {
    items['$kind/$id'] = (
      revision: ++revision,
      wire: {
        'kind': kind,
        'id': id,
        'data': data == null
            ? null
            : {for (final key in data.keys.toList()..sort()) key: data[key]},
      },
    );
  }

  /// 解绑后重新配对，旧数据已清除。
  void renew(String next) {
    epoch = next;
    revision = 0;
    items.clear();
    ops.clear();
  }

  /// 最近一次请求中某个条目的内容。
  Map<String, dynamic>? sent(String kind, String id) => requests.reversed
      .expand((r) => (r['changes'] as List<dynamic>))
      .cast<Map<String, dynamic>>()
      .where((c) => c['kind'] == kind && c['id'] == id)
      .firstOrNull;

  Map<String, dynamic>? data(String kind, String id) =>
      items['$kind/$id']?.wire['data'] as Map<String, dynamic>?;
}

class _FakeSync extends PresenceSyncService {
  _FakeSync(this.server) : super(PresenceRepository());

  final _SharedServer server;
  final controller = StreamController<SyncEvent>.broadcast();
  String? partnerId = 'partner-1';
  int round = 0;

  /// 服务端已处理，响应在它完成前不返回。
  Completer<void>? hold;

  /// 与 [hold] 配合，迟到的失败。
  PresenceException? lateFailure;

  @override
  int get pairEpoch => round;

  /// 解绑后与 [partner] 重新配对。
  void repair(String partner) {
    round += 2;
    partnerId = partner;
    controller
      ..add(const PairChanged(null))
      ..add(PairChanged(partner))
      ..add(const ConnectionChanged(SyncConnection.online));
  }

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
    final partner = partnerId!;
    final hold = this.hold;
    await Future<void>.delayed(Duration.zero);
    if (server.failure case final failure?) throw failure;
    final json = server.handle(body);
    if (server.loseResponse) {
      server.loseResponse = false;
      throw const PresenceException(PresenceErrorKind.network, '无法连接服务器');
    }
    if (hold != null) {
      await hold.future;
      if (lateFailure case final failure?) throw failure;
    }
    return (json: json, partnerId: partner);
  }
}

class _FlakySyncRepository extends SharedSyncRepository {
  bool failing = false;
  bool unreadable = false;

  @override
  Future<SharedSyncState> load() async {
    if (unreadable) throw PlatformException(code: 'io');
    return super.load();
  }

  @override
  Future<void> save(SharedSyncState state) async {
    if (failing) throw StateError('同步进度保存失败');
    await super.save(state);
  }
}

class _GatedEventsRepository extends EventsRepository {
  Completer<void>? gate;

  @override
  Future<void> saveEvents(List<EventModel> events) async {
    await gate?.future;
    await super.saveEvents(events);
  }
}

class _FlakyWishesRepository extends WishesRepository {
  bool failing = false;

  /// 在保存失败的同时发生，用来让随后的队列写入也失败。
  void Function()? onFailure;

  @override
  Future<void> saveWishes(List<WishModel> wishes) async {
    if (failing) {
      onFailure?.call();
      throw StateError('本地数据保存失败');
    }
    await super.saveWishes(wishes);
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
    // 供不启动应用的用例在 tearDown 中销毁。
    container = ProviderContainer();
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

  /// 沿用当前的本地存储启动，用来模拟重启。
  Future<void> open({
    PresenceSyncService? service,
    Duration retry = const Duration(milliseconds: 5),
    List<Override> overrides = const [],
  }) async {
    container = ProviderContainer(
      overrides: [
        presenceSyncProvider.overrideWithValue(service ?? sync),
        sharedSyncDebounceProvider.overrideWithValue(Duration.zero),
        sharedSyncRetryProvider.overrideWithValue(retry),
        ...overrides,
      ],
    );
    container.listen(sharedSyncProvider, (_, _) {});
    await container.read(eventsProvider.future);
    await container.read(wishesProvider.future);
  }

  Future<void> start(
    Map<String, Object> prefs, {
    PresenceSyncService? service,
    Duration retry = const Duration(milliseconds: 5),
    List<Override> overrides = const [],
  }) async {
    SharedPreferences.setMockInitialValues(prefs);
    await open(service: service, retry: retry, overrides: overrides);
  }

  void goOnline() =>
      sync.controller.add(const ConnectionChanged(SyncConnection.online));

  /// 触发一次同步，等到没有遗留的待发内容。
  Future<void> syncNow() async {
    final before = server.requests.length;
    goOnline();
    await _until(() {
      final status = container.read(sharedSyncProvider);
      return server.requests.length > before &&
          !status.syncing &&
          status.syncedAt != null;
    }, '同步完成');
  }

  /// 等待可能的多余请求或写入发生，用于断言「没有发生」。
  Future<void> pause() => Future<void>.delayed(const Duration(milliseconds: 40));

  EventModel? eventOf(String id) => container
      .read(eventsProvider)
      .value!
      .where((e) => e.id == id)
      .firstOrNull;

  WishModel? wishOf(String id) => container
      .read(wishesProvider)
      .value!
      .where((w) => w.id == id)
      .firstOrNull;

  Map<String, dynamic> wireOf(SharedChange change) =>
      jsonDecode(jsonEncode(change.data)) as Map<String, dynamic>;

  Future<List<dynamic>> storedOutbox() async {
    final raw = (await SharedPreferences.getInstance()).getString(
      'shared_sync',
    );
    return (jsonDecode(raw!) as Map<String, dynamic>)['outbox']
        as List<dynamic>;
  }

  /// 已与 partner-1 合并过的同步进度。
  String progress({
    String? epoch = 'epoch-1',
    int revision = 0,
    bool merge = false,
    List<Map<String, dynamic>> outbox = const [],
  }) => jsonEncode({
    'format': 2,
    'partnerId': 'partner-1',
    'epoch': epoch,
    'revision': revision,
    'merge': merge,
    'outbox': outbox,
  });

  /// v2.1.0 写入的同步进度，待发条目没有操作标识。
  String legacyProgress(int revision, List<Map<String, dynamic>> outbox) =>
      jsonEncode({
        'partnerId': 'partner-1',
        'epoch': 'epoch-1',
        'revision': revision,
        'outbox': outbox,
      });

  const offline = PresenceException(PresenceErrorKind.network, '无法连接服务器');

  /// 让取消通知的调用停住，返回的 hit 在第一次停住时完成。
  ({Completer<void> hit, Completer<void> gate}) blockCancel() {
    final hit = Completer<void>();
    final gate = Completer<void>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notifications, (call) async {
          if (call.method == 'cancel') {
            if (!hit.isCompleted) hit.complete();
            await gate.future;
          }
          return null;
        });
    return (hit: hit, gate: gate);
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
        .updateEvent(mine.copyWith(reminderHour: 8), from: mine);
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

  group('首次合并分批', () {
    test('超过一批且跨页时，采用服务端已有的版本与墓碑', () async {
      server
        ..put('event', 'e110', wireOf(eventChange(event('e110', 'TA 改的名字'))))
        ..put('event', 'e115', null);
      for (var i = 0; i < 205; i++) {
        server.put('wish', 'theirs-$i', wireOf(wishChange(wish('x'))));
      }
      await start({
        'events': jsonEncode([
          for (var i = 0; i < 120; i++) event('e$i', '纪念日 $i').toJson(),
        ]),
      });
      await syncNow();

      void check() {
        expect(eventOf('e110')!.name, 'TA 改的名字');
        expect(eventOf('e115'), isNull);
        expect(eventOf('e119')!.name, '纪念日 119');
        expect(container.read(eventsProvider).value, hasLength(119));
        expect(container.read(wishesProvider).value, hasLength(205));
      }

      check();
      expect(server.data('event', 'e110')!['name'], 'TA 改的名字');
      expect(server.data('event', 'e115'), isNull);
      expect(server.data('event', 'e119')!['name'], '纪念日 119');

      container.dispose();
      await open();
      await syncNow();
      check();
      expect(server.data('event', 'e115'), isNull);
    });

    test('按字节分批时同样采用服务端版本，期间的本机修改仍然优先', () async {
      WishModel long(int i) =>
          wish('w$i').copyWith(description: '很长的备注' * 300);
      server
        ..put('wish', 'w18', wireOf(wishChange(wish('w18'))))
        ..put('wish', 'w19', wireOf(wishChange(wish('w19'))));
      await start({
        'wishes_data': jsonEncode([
          for (var i = 0; i < 20; i++) long(i).toJson(),
        ]),
      });
      // 首次合并前改过 w19，这是真实修改。
      sync.hold = Completer();
      goOnline();
      await _until(() => server.requests.isNotEmpty, '首个请求');
      await container
          .read(wishesProvider.notifier)
          .updateWish(long(19).copyWith(title: '我刚改的'), from: long(19));
      final hold = sync.hold!;
      sync.hold = null;
      hold.complete();
      await _until(
        () => server.data('wish', 'w19')?['title'] == '我刚改的',
        '本机修改送达',
      );
      await syncNow();
      expect(server.requests.length, greaterThan(3));
      expect(wishOf('w18')!.description, isNull);
      expect(wishOf('w19')!.title, '我刚改的');
      expect(await storedOutbox(), isEmpty);
    });
  });

  group('同步期间的本机修改', () {
    test('应用纪念日时删除心愿，不会被同一响应中的旧内容复活', () async {
      await start({
        'events': jsonEncode([event('e1', '初见').toJson()]),
        'wishes_data': jsonEncode([wish('w1').toJson()]),
      });
      await syncNow();
      server
        ..put('event', 'e1', wireOf(eventChange(event('e1', '改名'))))
        ..put(
          'wish',
          'w1',
          wireOf(wishChange(wish('w1').copyWith(title: 'TA 改的'))),
        );
      final blocked = blockCancel();
      sync.controller.add(const SharedDataChanged());
      await blocked.hit.future;
      await container.read(wishesProvider.notifier).deleteWish('w1');
      blocked.gate.complete();

      await _until(
        () =>
            server.items.containsKey('wish/w1') &&
            server.data('wish', 'w1') == null,
        '删除送达',
      );
      await syncNow();
      expect(eventOf('e1')!.name, '改名');
      expect(wishOf('w1'), isNull);
      expect(server.data('wish', 'w1'), isNull);
      expect(await storedOutbox(), isEmpty);
    });

    test('纪念日正在删除时收到它的旧修改，不会复活', () async {
      final repository = _GatedEventsRepository();
      await start({
        'events': jsonEncode([event('e1', '初见').toJson()]),
      }, overrides: [eventsRepositoryProvider.overrideWithValue(repository)]);
      await syncNow();
      server.put('event', 'e1', wireOf(eventChange(event('e1', '改名'))));

      final gate = repository.gate = Completer();
      final deleting = container.read(eventsProvider.notifier).deleteEvent('e1');
      final before = server.requests.length;
      sync.controller.add(const SharedDataChanged());
      await _until(() => server.requests.length > before, '拉取');
      await pause();
      // 列表还没写完，删除不能先发出去。
      expect(server.data('event', 'e1'), isNotNull);
      repository.gate = null;
      gate.complete();
      await deleting;
      await _until(() => server.data('event', 'e1') == null, '删除送达');
      await syncNow();
      expect(eventOf('e1'), isNull);
      expect(await storedOutbox(), isEmpty);
    });

    test('请求在途时再次修改，最后一次为准', () async {
      await start({
        'wishes_data': jsonEncode([wish('w1').toJson()]),
      });
      await syncNow();
      final notifier = container.read(wishesProvider.notifier);
      final hold = sync.hold = Completer();
      await notifier.updateWish(
        wish('w1').copyWith(title: '第一次'),
        from: wish('w1'),
      );
      await _until(() => server.data('wish', 'w1')!['title'] == '第一次', '送达');
      await notifier.updateWish(
        wish('w1').copyWith(title: '第二次'),
        from: wish('w1'),
      );
      sync.hold = null;
      hold.complete();
      await _until(() => server.data('wish', 'w1')!['title'] == '第二次', '再次送达');
      await syncNow();
      expect(wishOf('w1')!.title, '第二次');
      expect(await storedOutbox(), isEmpty);
    });
  });

  group('配对变化', () {
    test('与同一对象快速重新配对，旧响应不生效', () async {
      await start({});
      await syncNow();
      server.put('event', 'old', wireOf(eventChange(event('old', '旧配对的'))));
      final hold = sync.hold = Completer();
      final before = server.requests.length;
      sync.controller.add(const SharedDataChanged());
      await _until(() => server.requests.length > before, '旧请求');

      server.renew('epoch-2');
      sync
        ..hold = null
        ..repair('partner-1');
      hold.complete();
      await _until(() => server.items.containsKey('category/旅行'), '新配对合并');
      await syncNow();
      expect(eventOf('old'), isNull);
      expect(server.items, isNot(contains('event/old')));
    });

    test('旧响应正在写入时换人，其余内容不再写入', () async {
      await start({
        'events': jsonEncode([event('e1', '初见').toJson()]),
      });
      await syncNow();
      server
        ..put('event', 'e1', wireOf(eventChange(event('e1', '改名'))))
        ..put('wish', 'old', wireOf(wishChange(wish('old'))))
        ..put('category', '旧分类', {});
      final blocked = blockCancel();
      sync.controller.add(const SharedDataChanged());
      await blocked.hit.future;
      server.renew('epoch-2');
      sync.repair('partner-2');
      blocked.gate.complete();
      await _until(() => server.items.containsKey('event/e1'), '新配对合并');
      await syncNow();
      expect(wishOf('old'), isNull);
      expect(
        await container.read(wishCategoriesProvider.future),
        isNot(contains('旧分类')),
      );
      expect(server.items, isNot(contains('wish/old')));
      expect(server.items, isNot(contains('category/旧分类')));
    });

    test('旧请求迟到的失败不影响新配对', () async {
      await start({});
      await syncNow();
      final hold = sync.hold = Completer();
      sync.lateFailure = const PresenceException(
        PresenceErrorKind.unsupported,
        '需要升级',
      );
      final before = server.requests.length;
      sync.controller.add(const SharedDataChanged());
      await _until(() => server.requests.length > before, '旧请求');
      server.renew('epoch-2');
      sync
        ..hold = null
        ..repair('partner-2');
      await pause();
      hold.complete();
      await _until(() => server.items.containsKey('category/旅行'), '新配对合并');
      // 不再触发重连，否则会清除误设的暂停状态，掩盖问题。
      await container.read(wishesProvider.notifier).addWish(wish('after'));
      await _until(() => server.data('wish', 'after') != null, '新配对仍在同步');
      await _until(
        () => container.read(sharedSyncProvider).syncedAt != null,
        '同步完成',
      );
      expect(container.read(sharedSyncProvider).error, isNull);
    });

    for (final (name, partner) in const [
      ('与同一对象重新配对', 'partner-1'),
      ('换人', 'partner-2'),
      ('服务端更换周期', null),
    ]) {
      void change() {
        if (partner == null) {
          sync.controller.add(const SharedDataChanged());
        } else {
          sync.repair(partner);
        }
      }

      test('$name时仍在写入的删除不带入新周期', () async {
        final repository = _GatedEventsRepository();
        await start({
          'events': jsonEncode([event('x', '旧的').toJson()]),
        }, overrides: [eventsRepositoryProvider.overrideWithValue(repository)]);
        await syncNow();
        final gate = repository.gate = Completer();
        final deleting = container
            .read(eventsProvider.notifier)
            .deleteEvent('x');
        await pause();
        expect(await storedOutbox(), hasLength(1));

        server
          ..renew('epoch-2')
          ..put('event', 'x', wireOf(eventChange(event('x', '新周期的'))));
        final before = server.requests.length;
        change();
        await _until(() => server.requests.length > before, '得知新周期');
        await pause();
        repository.gate = null;
        gate.complete();
        await deleting;
        await _until(() => eventOf('x')?.name == '新周期的', '采用新周期的内容');
        await syncNow();
        expect(server.data('event', 'x')!['name'], '新周期的');
        expect(server.ops, isEmpty);
        expect(await storedOutbox(), isEmpty);
      });

      test('$name时仍在写入的修改只作为现存内容补传', () async {
        final repository = _GatedEventsRepository();
        await start({
          'events': jsonEncode([
            event('x', '旧的').toJson(),
            event('y', '旧的').toJson(),
          ]),
        }, overrides: [eventsRepositoryProvider.overrideWithValue(repository)]);
        await syncNow();
        final gate = repository.gate = Completer();
        final editing = container
            .read(eventsProvider.notifier)
            .updateEvent(event('x', '我改的'), from: event('x', '旧的'));
        await pause();
        server
          ..renew('epoch-2')
          ..put('event', 'y', wireOf(eventChange(event('y', '新周期的'))));
        final before = server.requests.length;
        change();
        await _until(() => server.requests.length > before, '得知新周期');
        await pause();
        repository.gate = null;
        gate.complete();
        expect(await editing, isTrue);
        // 新周期没有 x，补传的是改过之后的内容；已有的 y 以对方为准。
        await _until(() => server.data('event', 'x')?['name'] == '我改的', '补传');
        await syncNow();
        expect(eventOf('x')!.name, '我改的');
        expect(eventOf('y')!.name, '新周期的');
        expect(server.ops, isEmpty);
        expect(await storedOutbox(), isEmpty);
      });

      test('$name时还在排队的删除和修改不带入新周期', () async {
        final repository = _GatedEventsRepository();
        await start({
          'events': jsonEncode([
            for (final id in ['x', 'y', 'z']) event(id, '旧的').toJson(),
          ]),
        }, overrides: [eventsRepositoryProvider.overrideWithValue(repository)]);
        await syncNow();
        final gate = repository.gate = Completer();
        final notifier = container.read(eventsProvider.notifier);
        // 第一项停在写入列表，后两项还没轮到，也还没有进入待发队列。
        final writes = [
          notifier.updateEvent(event('y', '我改的'), from: event('y', '旧的')),
          notifier.deleteEvent('x'),
          notifier.updateEvent(event('z', '我改的'), from: event('z', '旧的')),
        ];
        await pause();
        expect(await storedOutbox(), hasLength(1));

        server
          ..renew('epoch-2')
          ..put('event', 'x', wireOf(eventChange(event('x', '新周期的'))))
          ..put('event', 'z', wireOf(eventChange(event('z', '新周期的'))));
        final before = server.requests.length;
        change();
        await _until(() => server.requests.length > before, '得知新周期');
        await pause();
        repository.gate = null;
        gate.complete();
        await Future.wait(writes);
        await _until(() => server.data('event', 'y')?['name'] == '我改的', '补传');
        await syncNow();
        for (final id in ['x', 'z']) {
          expect(server.data('event', id)?['name'], '新周期的');
          expect(eventOf(id)?.name, '新周期的');
        }
        expect(eventOf('y')!.name, '我改的');
        expect(server.ops, isEmpty);
        expect(await storedOutbox(), isEmpty);
        expect(
          container.read(sharedSyncProvider).error,
          allOf(contains('冲突'), contains('新周期的'), contains('我改的')),
        );
      });
    }

    // 同一条目已有没送达的 A1，再排队删除或改为 A2，期间才得知新周期。
    for (final first in const [false, true]) {
      for (final deleting in const [false, true]) {
        for (final exists in const [false, true]) {
          test('${first ? '首次取得周期' : '服务端更换周期'}时，排队的'
              '${deleting ? '删除' : '修改'}不会被更早的待发内容取代'
              '（新周期${exists ? '已有' : '没有'}该条目）', () async {
            final repository = _GatedEventsRepository();
            final overrides = [
              eventsRepositoryProvider.overrideWithValue(repository),
            ];
            const retry = Duration(hours: 1);
            if (first) {
              server.failure = offline;
              final a1 = event('x', 'A1');
              await start(
                {
                  'events': jsonEncode([
                    a1.toJson(),
                    event('y', '旧的').toJson(),
                  ]),
                  'shared_sync': progress(
                    epoch: null,
                    outbox: [eventChange(a1).toWire()],
                  ),
                },
                retry: retry,
                overrides: overrides,
              );
              await pause();
            } else {
              await start(
                {
                  'events': jsonEncode([
                    event('x', '旧的').toJson(),
                    event('y', '旧的').toJson(),
                  ]),
                },
                retry: retry,
                overrides: overrides,
              );
              await syncNow();
              server.failure = offline;
              await container
                  .read(eventsProvider.notifier)
                  .updateEvent(event('x', 'A1'), from: event('x', '旧的'));
              await pause();
              server.renew('epoch-2');
            }
            if (exists) {
              server.put('event', 'x', wireOf(eventChange(event('x', '新的'))));
            }
            final gate = repository.gate = Completer();
            final notifier = container.read(eventsProvider.notifier);
            final writes = <Future<void>>[
              notifier.updateEvent(event('y', '我改的'), from: event('y', '旧的')),
              if (deleting)
                notifier.deleteEvent('x')
              else
                notifier.updateEvent(event('x', 'A2'), from: event('x', '旧的')),
            ];
            await pause();
            final before = server.requests.length;
            server.failure = null;
            goOnline();
            await _until(() => server.requests.length > before, '得知新周期');
            await pause();
            repository.gate = null;
            gate.complete();
            await Future.wait(writes);
            await syncNow();

            final name = exists
                ? '新的'
                : deleting
                ? null
                : 'A2';
            void check() {
              expect(eventOf('x')?.name, name);
              expect(server.data('event', 'x')?['name'], name);
              expect(server.data('event', 'y')!['name'], '我改的');
              expect(server.ops, isEmpty);
              expect(
                container.read(sharedSyncProvider).error,
                exists ? contains('冲突') : isNull,
              );
            }

            check();
            expect(await storedOutbox(), isEmpty);
            final sent = [
              for (final request in server.requests.skip(before))
                for (final c in request['changes'] as List<dynamic>)
                  ((c as Map)['data'] as Map?)?['name'],
            ];
            expect(sent, isNot(contains('A1')));
            container.dispose();
            await open();
            await syncNow();
            check();
          });
        }
      }
    }

    test('得知新周期之后的修改是真实修改，不受更早的待发内容影响', () async {
      final repository = _GatedEventsRepository();
      await start({
        'events': jsonEncode([
          event('x', '旧的').toJson(),
          event('y', '旧的').toJson(),
        ]),
      }, retry: const Duration(hours: 1), overrides: [
        eventsRepositoryProvider.overrideWithValue(repository),
      ]);
      await syncNow();
      final notifier = container.read(eventsProvider.notifier);
      server.failure = offline;
      await notifier.updateEvent(event('x', 'A1'), from: event('x', '旧的'));
      await pause();
      server
        ..renew('epoch-2')
        ..put('event', 'x', wireOf(eventChange(event('x', '新的'))))
        ..failure = null;
      final gate = repository.gate = Completer();
      final first = notifier.updateEvent(
        event('y', '我改的'),
        from: event('y', '旧的'),
      );
      final before = server.requests.length;
      goOnline();
      await _until(() => server.requests.length > before, '得知新周期');
      await pause();
      final second = notifier.updateEvent(
        event('x', 'A3'),
        from: event('x', 'A1'),
      );
      repository.gate = null;
      gate.complete();
      await first;
      await second;
      await _until(() => server.data('event', 'x')!['name'] == 'A3', '送达');
      await syncNow();
      expect(eventOf('x')!.name, 'A3');
      expect(server.data('event', 'x')!['name'], 'A3');
      expect(server.ops, hasLength(1));
      expect(await storedOutbox(), isEmpty);
    });

    test('首次合并前来历不明的删除和修改不破坏已有内容，并提示', () async {
      server
        ..put('wish', 'x', wireOf(wishChange(wish('x'))))
        ..put(
          'wish',
          'y',
          wireOf(wishChange(wish('y').copyWith(title: 'TA 的'))),
        );
      final mine = wish('y').copyWith(title: '我改的');
      // 重启前的修改，配对周期可能已经重建，而配对对象不变。
      await start({
        'wishes_data': jsonEncode([mine.toJson()]),
        'shared_sync': progress(
          epoch: null,
          outbox: [
            {'kind': 'wish', 'id': 'x', 'data': null, 'op': 'o1'},
            {...wishChange(mine).toWire(), 'op': 'o2'},
          ],
        ),
      });
      await syncNow();
      expect(server.data('wish', 'x'), isNotNull);
      expect(server.data('wish', 'y')!['title'], 'TA 的');
      expect(wishOf('x'), isNotNull);
      expect(wishOf('y')!.title, 'TA 的');
      expect(server.ops, isEmpty);
      expect(await storedOutbox(), isEmpty);
      final error = container.read(sharedSyncProvider).error;
      expect(error, allOf(contains('冲突'), contains('我改的')));
    });

    test('本次运行中配对后、首次合并前的修改和删除仍然送达', () async {
      sync.partnerId = null;
      await start({
        'wishes_data': jsonEncode([wish('x').toJson(), wish('y').toJson()]),
      });
      server
        ..put('wish', 'x', wireOf(wishChange(wish('x'))))
        ..put('wish', 'y', wireOf(wishChange(wish('y'))))
        ..failure = offline;
      sync.repair('partner-1');
      await _until(
        () => container.read(sharedSyncProvider).error != null,
        '离线',
      );
      final notifier = container.read(wishesProvider.notifier);
      await notifier.deleteWish('x');
      await notifier.updateWish(
        wish('y').copyWith(title: '我改的'),
        from: wish('y'),
      );
      server.failure = null;
      await syncNow();
      expect(server.data('wish', 'x'), isNull);
      expect(server.data('wish', 'y')!['title'], '我改的');
      expect(wishOf('x'), isNull);
      expect(wishOf('y')!.title, '我改的');
      expect(server.ops, hasLength(2));
      expect(container.read(sharedSyncProvider).error, isNull);
    });

    for (final renewed in const [false, true]) {
      test('另一项修改保存失败并重启后，离线删除${renewed ? '不带入新周期' : '在原周期仍然送达'}', () async {
        final repository = _FlakyWishesRepository();
        await start({
          'wishes_data': jsonEncode([wish('x').toJson(), wish('y').toJson()]),
        }, overrides: [wishesRepositoryProvider.overrideWithValue(repository)]);
        await syncNow();
        server.failure = offline;
        final notifier = container.read(wishesProvider.notifier);
        await notifier.deleteWish('x');
        repository.failing = true;
        await expectLater(
          notifier.updateWish(
            wish('y').copyWith(title: '没存上'),
            from: wish('y'),
          ),
          throwsStateError,
        );
        await pause();
        container.dispose();

        server.failure = null;
        if (renewed) {
          server
            ..renew('epoch-2')
            ..put('wish', 'x', wireOf(wishChange(wish('x'))));
        }
        await open();
        await syncNow();
        expect(wishOf('x'), renewed ? isNotNull : isNull);
        expect(server.data('wish', 'x'), renewed ? isNotNull : isNull);
        expect(server.data('wish', 'y')!['title'], '看极光');
        expect(server.ops, hasLength(renewed ? 0 : 1));
        expect(await storedOutbox(), isEmpty);
      });
    }

    test('旧周期的删除和覆盖不带入新周期', () async {
      server
        ..put('event', 'deleted', wireOf(eventChange(event('deleted', '保留'))))
        ..put('event', 'edited', wireOf(eventChange(event('edited', 'TA 的'))));
      await start({
        'events': jsonEncode([event('edited', '我的').toJson()]),
        'shared_sync': progress(
          epoch: 'epoch-0',
          revision: 9,
          outbox: [
            {'kind': 'event', 'id': 'deleted', 'data': null, 'op': 'o1'},
            {
              ...eventChange(event('edited', '我的')).toWire(),
              'op': 'o2',
            },
          ],
        ),
      });
      await syncNow();
      expect(eventOf('deleted')!.name, '保留');
      expect(eventOf('edited')!.name, 'TA 的');
      expect(server.data('event', 'deleted'), isNotNull);
      expect(server.ops, isEmpty);
    });
  });

  group('修改不丢失', () {
    test('待发队列保存失败时报错并保持原样，恢复后可以再试', () async {
      final repository = _FlakySyncRepository();
      await start({
        'wishes_data': jsonEncode([wish('w1').toJson()]),
      }, overrides: [
        sharedSyncRepositoryProvider.overrideWithValue(repository),
      ]);
      await syncNow();
      repository.failing = true;
      final notifier = container.read(wishesProvider.notifier);
      await expectLater(notifier.deleteWish('w1'), throwsStateError);
      expect(wishOf('w1'), isNotNull);
      await _until(
        () => container.read(sharedSyncProvider).error != null,
        '提示保存失败',
      );
      expect(server.data('wish', 'w1'), isNotNull);

      repository.failing = false;
      await notifier.deleteWish('w1');
      await _until(() => server.data('wish', 'w1') == null, '删除送达');
      expect(wishOf('w1'), isNull);
    });

    test('列表保存失败时撤销待发内容，不会发给对方', () async {
      final repository = _FlakyWishesRepository();
      await start({
        'wishes_data': jsonEncode([wish('w1').toJson()]),
      }, overrides: [wishesRepositoryProvider.overrideWithValue(repository)]);
      await syncNow();
      repository.failing = true;
      final notifier = container.read(wishesProvider.notifier);
      await expectLater(notifier.deleteWish('w1'), throwsStateError);
      repository.failing = false;
      await syncNow();
      expect(wishOf('w1'), isNotNull);
      expect(server.data('wish', 'w1'), isNotNull);
      expect(await storedOutbox(), isEmpty);
    });

    test('入队后、写入列表前退出，重启后不执行，也不覆盖对方的新修改', () async {
      server
        ..put('event', 'e1', wireOf(eventChange(event('e1', '初见'))))
        ..put('wish', 'w1', wireOf(wishChange(wish('w1'))))
        ..put('event', 'e1', wireOf(eventChange(event('e1', 'TA 改的'))));
      await start({
        'events': jsonEncode([event('e1', '初见').toJson()]),
        'wishes_data': jsonEncode([wish('w1').toJson()]),
        'shared_sync': progress(
          revision: 2,
          outbox: [
            {
              'kind': 'wish',
              'id': 'w1',
              'data': null,
              'op': 'o1',
              'draft': true,
            },
            {
              ...eventChange(event('e1', '改名')).toWire(),
              'op': 'o2',
              'draft': true,
            },
          ],
        ),
      });
      await syncNow();
      expect(wishOf('w1'), isNotNull);
      expect(eventOf('e1')!.name, 'TA 改的');
      expect(server.data('wish', 'w1'), isNotNull);
      expect(server.data('event', 'e1')!['name'], 'TA 改的');
      expect(server.ops, isEmpty);
      expect(await storedOutbox(), isEmpty);
    });

    test('列表写完、确认前退出，重启后以原标识发送', () async {
      final reminding = event('e1', '改名').copyWith(
        reminderEnabled: true,
        reminderDaysBefore: 3,
      );
      server
        ..put('event', 'e1', wireOf(eventChange(event('e1', '初见'))))
        ..put('wish', 'w1', wireOf(wishChange(wish('w1'))));
      await start({
        'events': jsonEncode([reminding.toJson()]),
        'wishes_data': '[]',
        'shared_sync': progress(
          revision: 2,
          outbox: [
            {
              'kind': 'wish',
              'id': 'w1',
              'data': null,
              'op': 'o1',
              'draft': true,
            },
            {
              ...eventChange(event('e1', '改名')).toWire(),
              'op': 'o2',
              'draft': true,
            },
          ],
        ),
      });
      await syncNow();
      expect(wishOf('w1'), isNull);
      expect(eventOf('e1')!.reminderEnabled, isTrue);
      expect(eventOf('e1')!.reminderDaysBefore, 3);
      expect(server.data('wish', 'w1'), isNull);
      expect(server.data('event', 'e1')!['name'], '改名');
      expect(server.ops, {'o1', 'o2'});
    });

    for (final edited in const [false, true]) {
      test('列表与撤销都没能写入时退出，重启后不执行已报失败的删除'
          '${edited ? '，此前的修改仍送达' : '，并采用对方的新修改'}', () async {
        final queue = _FlakySyncRepository();
        final list = _FlakyWishesRepository()
          ..onFailure = () => queue.failing = true;
        await start({
          'wishes_data': jsonEncode([wish('w1').toJson()]),
        }, overrides: [
          sharedSyncRepositoryProvider.overrideWithValue(queue),
          wishesRepositoryProvider.overrideWithValue(list),
        ]);
        await syncNow();
        server.failure = offline;
        final notifier = container.read(wishesProvider.notifier);
        if (edited) {
          await notifier.updateWish(
            wish('w1').copyWith(title: '存上了'),
            from: wish('w1'),
          );
          await pause();
        }
        list.failing = true;
        await expectLater(notifier.deleteWish('w1'), throwsStateError);
        await pause();
        expect(wishOf('w1'), isNotNull);
        // 磁盘上仍留着没撤销成功的删除。
        final stored = (await storedOutbox()).single as Map<String, dynamic>;
        expect(stored['draft'], isTrue);
        expect(stored['data'], isNull);
        container.dispose();

        server.failure = null;
        if (!edited) {
          server.put(
            'wish',
            'w1',
            wireOf(wishChange(wish('w1').copyWith(title: 'TA 改的'))),
          );
        }
        await open();
        await syncNow();
        final title = edited ? '存上了' : 'TA 改的';
        expect(wishOf('w1')!.title, title);
        expect(server.data('wish', 'w1')!['title'], title);
        expect(server.ops, hasLength(edited ? 1 : 0));
        expect(await storedOutbox(), isEmpty);
      });
    }

    test('离线删除后重启，联网后仍会送达', () async {
      await start({
        'wishes_data': jsonEncode([wish('w1').toJson()]),
      });
      await syncNow();
      server.failure = const PresenceException(
        PresenceErrorKind.network,
        '无法连接服务器',
      );
      await container.read(wishesProvider.notifier).deleteWish('w1');
      final op = ((await storedOutbox()).single as Map)['op'];
      expect(op, isNotNull);
      container.dispose();

      server.failure = null;
      await open();
      await syncNow();
      expect(wishOf('w1'), isNull);
      expect(server.data('wish', 'w1'), isNull);
      expect(server.ops, contains(op));
    });

    test('凭证恢复前的修改和删除不遗漏', () async {
      server
        ..put('wish', 'w1', wireOf(wishChange(wish('w1'))))
        ..put('wish', 'w2', wireOf(wishChange(wish('w2'))));
      sync.partnerId = null;
      await start({
        'wishes_data': jsonEncode([wish('w1').toJson(), wish('w2').toJson()]),
        'shared_sync': progress(revision: 2),
      });
      final notifier = container.read(wishesProvider.notifier);
      await notifier.deleteWish('w1');
      await notifier.updateWish(
        wish('w2').copyWith(title: '改过'),
        from: wish('w2'),
      );
      await pause();
      expect(server.requests, isEmpty);

      sync.partnerId = 'partner-1';
      await syncNow();
      expect(server.data('wish', 'w1'), isNull);
      expect(server.data('wish', 'w2')!['title'], '改过');
    });

    test('待发条目缺少 data 时不当作删除，重新合并', () async {
      server.put('wish', 'w1', wireOf(wishChange(wish('w1'))));
      await start({
        'wishes_data': jsonEncode([wish('w1').toJson()]),
        'shared_sync': progress(
          revision: 1,
          outbox: [
            {'kind': 'wish', 'id': 'w1'},
          ],
        ),
      });
      await syncNow();
      expect(wishOf('w1'), isNotNull);
      expect(server.data('wish', 'w1'), isNotNull);
      expect(SharedChange.fromWire({'kind': 'wish', 'id': 'w1'}), isNull);
    });

    test('一条待发内容损坏时，其余的删除仍然送达，重启后也不复活', () async {
      server
        ..put('wish', 'x', wireOf(wishChange(wish('x'))))
        ..put('wish', 'y', wireOf(wishChange(wish('y'))));
      await start({
        'wishes_data': jsonEncode([wish('y').toJson()]),
        'shared_sync': progress(
          revision: 2,
          outbox: [
            {'kind': 'wish', 'id': 'y', 'op': 'bad'},
            {'kind': 'wish', 'id': 'x', 'data': null, 'op': 'o1'},
            {'kind': 'wish', 'id': 'y', 'data': null, 'op': 1},
          ],
        ),
      });
      await syncNow();
      void check() {
        expect(wishOf('x'), isNull);
        expect(server.data('wish', 'x'), isNull);
        expect(wishOf('y'), isNotNull);
        expect(server.data('wish', 'y'), isNotNull);
        expect(server.ops, {'o1'});
      }

      check();
      container.dispose();
      await open();
      await syncNow();
      check();
      expect(await storedOutbox(), isEmpty);
    });

    for (final (name, invalid) in [
      ('为空', {'op': ''}),
      ('过长', {'op': 'a' * 65}),
      ('含控制字符', {'op': 'a\nb'}),
      ('缺失', const <String, Object?>{}),
    ]) {
      for (final nested in const [false, true]) {
        test('${nested ? '草稿顶替的' : ''}待发条目标识$name时单独隔离，不影响其他删除', () async {
          server
            ..put('wish', 'x', wireOf(wishChange(wish('x'))))
            ..put('wish', 'y', wireOf(wishChange(wish('y'))));
          final broken = {
            'kind': 'wish',
            'id': 'y',
            'data': wishChange(wish('y').copyWith(title: '改过')).data,
            ...invalid,
          };
          await start({
            'wishes_data': jsonEncode([wish('y').toJson()]),
            'shared_sync': progress(
              revision: 2,
              outbox: [
                if (nested)
                  // 列表没写成的删除，会恢复成它顶替的那一项。
                  {
                    'kind': 'wish',
                    'id': 'y',
                    'data': null,
                    'op': 'o2',
                    'draft': true,
                    'previous': broken,
                  }
                else
                  broken,
                {'kind': 'wish', 'id': 'x', 'data': null, 'op': 'o1'},
              ],
            ),
          });
          await syncNow();
          expect(container.read(sharedSyncProvider).error, isNull);
          expect(server.data('wish', 'x'), isNull);
          expect(wishOf('x'), isNull);
          expect(server.data('wish', 'y')!['title'], '看极光');
          expect(wishOf('y')!.title, '看极光');
          // 没有换成新标识发送。
          expect(server.ops, {'o1'});
          expect(await storedOutbox(), isEmpty);
        });
      }

      test('待发条目标识$name且内容与服务端不同时，采用服务端版本并提示', () async {
        final mine = wish('y').copyWith(title: '改过');
        server
          ..put('wish', 'y', wireOf(wishChange(wish('y'))))
          ..put('wish', 'z', wireOf(wishChange(wish('z'))));
        await start({
          'wishes_data': jsonEncode([mine.toJson(), wish('z').toJson()]),
          'shared_sync': progress(
            revision: 2,
            outbox: [
              {
                'kind': 'wish',
                'id': 'y',
                'data': wishChange(mine).data,
                ...invalid,
              },
            ],
          ),
        });
        await syncNow();
        expect(wishOf('y')!.title, '看极光');
        expect(server.data('wish', 'y')!['title'], '看极光');
        expect(server.ops, isEmpty);
        expect(await storedOutbox(), isEmpty);
        expect(
          container.read(sharedSyncProvider).error,
          allOf(contains('冲突'), contains('改过')),
        );
      });
    }

    for (final (name, op) in [
      ('为空', ''),
      ('过长', 'a' * 65),
      ('含控制字符', 'a\nb'),
    ]) {
      for (final uncertain in const [false, true]) {
        test('${uncertain ? '来历不明的' : ''}补传条目标识$name时不阻塞其他内容，也不覆盖对方', () async {
          server
            ..put(
              'wish',
              'y',
              wireOf(wishChange(wish('y').copyWith(title: 'TA 的'))),
            )
            ..put('wish', 'gone', null)
            ..put('wish', 'z', wireOf(wishChange(wish('z'))))
            ..failure = offline;
          final mine = [
            for (final id in ['x', 'y', 'gone'])
              wish(id).copyWith(title: '我的 $id'),
          ];
          await start({
            'wishes_data': jsonEncode([for (final w in mine) w.toJson()]),
            'shared_sync': progress(
              revision: 3,
              outbox: [
                for (final w in mine)
                  {
                    ...wishChange(w, ifAbsent: true).toWire(),
                    'op': op,
                    if (uncertain) 'uncertain': true,
                  },
                {'kind': 'wish', 'id': 'z', 'data': null, 'op': 'o1'},
              ],
            ),
          });
          await _until(
            () => container.read(sharedSyncProvider).error != null,
            '离线',
          );
          container.dispose();
          server.failure = null;
          await open();
          await syncNow();
          expect(server.data('wish', 'x')!['title'], '我的 x');
          expect(server.data('wish', 'y')!['title'], 'TA 的');
          expect(server.items['wish/gone']!.wire['data'], isNull);
          expect(server.data('wish', 'z'), isNull);
          expect(wishOf('y')!.title, 'TA 的');
          expect(wishOf('gone'), isNull);
          expect(server.ops, {'o1'});
          expect(
            [
              for (final request in server.requests)
                for (final c in request['changes'] as List<dynamic>)
                  ?(c as Map)['op'],
            ],
            ['o1'],
          );
          expect(await storedOutbox(), isEmpty);
          expect(
            container.read(sharedSyncProvider).error,
            uncertain
                ? allOf(contains('我的 y'), contains('我的 gone'))
                : isNull,
          );
        });
      }
    }

    test('暂时读不到进度时不覆盖原内容，恢复后继续', () async {
      server.put('wish', 'x', wireOf(wishChange(wish('x'))));
      final stored = progress(
        revision: 1,
        outbox: [
          {'kind': 'wish', 'id': 'x', 'data': null, 'op': 'o1'},
        ],
      );
      final repository = _FlakySyncRepository()..unreadable = true;
      await start({'shared_sync': stored}, overrides: [
        sharedSyncRepositoryProvider.overrideWithValue(repository),
      ]);
      goOnline();
      await _until(
        () => container.read(sharedSyncProvider).error != null,
        '提示失败',
      );
      final notifier = container.read(wishesProvider.notifier);
      await expectLater(
        notifier.addWish(wish('new')),
        throwsA(isA<PlatformException>()),
      );
      await pause();
      expect(wishOf('new'), isNull);
      expect(server.requests, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('shared_sync'), stored);

      // 不需要重连，退避重试即可恢复。
      repository.unreadable = false;
      await _until(() => server.data('wish', 'x') == null, '删除送达');
      await notifier.addWish(wish('new'));
      await _until(() => server.data('wish', 'new') != null, '恢复写入');
      expect(wishOf('x'), isNull);
      expect(server.ops, contains('o1'));
    });
  });

  group('v2.1.0 遗留的待发内容', () {
    // v2.1.0 先写列表、再写队列，队列可能停留在更早的内容。
    final old = wish('w1').copyWith(title: '版本 A');
    final latest = wish('w1').copyWith(title: '版本 B');
    for (final (name, queued, listed) in [
      ('队列较旧、列表已改', old, latest),
      ('队列较旧、列表已删除', old, null),
      ('队列为删除、列表又有内容', null, latest),
    ]) {
      for (final ifAbsent in [false, if (queued != null) true]) {
        for (final (remote, exists, title) in [
          ('没有该条目', false, listed?.title),
          ('已有内容', true, '看极光'),
          ('是墓碑', true, null),
        ]) {
          test('$name${ifAbsent ? '（补传）' : ''}，服务端$remote', () async {
            if (exists) {
              server.put(
                'wish',
                'w1',
                title == null ? null : wireOf(wishChange(wish('w1'))),
              );
            }
            await start({
              'wishes_data': jsonEncode([?listed?.toJson()]),
              'shared_sync': legacyProgress(server.revision, [
                {
                  'kind': 'wish',
                  'id': 'w1',
                  'data': queued == null ? null : wishChange(queued).data,
                  if (ifAbsent) 'ifAbsent': true,
                },
              ]),
            });
            await syncNow();
            expect(wishOf('w1')?.title, title);
            expect(server.data('wish', 'w1')?['title'], title);
            if (exists) expect(server.items['wish/w1']!.revision, 1);
            expect(server.ops, isEmpty);
            expect(await storedOutbox(), isEmpty);
            expect(
              container.read(sharedSyncProvider).error,
              title == listed?.title
                  ? isNull
                  : allOf(contains('冲突'), contains(listed?.title ?? '看极光')),
            );
          });
        }
      }
    }

    // 旧版会跳过待发条目的远端修改，却照常推进修订号。
    for (final (name, revision) in const [('等于', 2), ('大于', 5)]) {
      for (final deleted in const [false, true]) {
        for (final deleting in const [false, true]) {
          // 两端都已删除，没有冲突。
          if (deleted && deleting) continue;
          test('旧进度$name对方的修订号时，旧${deleting ? '删除' : '修改'}'
              '不覆盖对方的${deleted ? '删除' : '修改'}，并提示', () async {
            final mine = wish('w1').copyWith(title: '我改的');
            server
              ..put('wish', 'w1', wireOf(wishChange(wish('w1'))))
              ..put(
                'wish',
                'w1',
                deleted
                    ? null
                    : wireOf(wishChange(wish('w1').copyWith(title: 'TA 改的'))),
              );
            final others = [for (var i = 0; i < 3; i++) wish('other$i')];
            for (final w in others) {
              server.put('wish', w.id, wireOf(wishChange(w)));
            }
            server.failure = offline;
            await start({
              'wishes_data': jsonEncode([
                if (!deleting) mine.toJson(),
                for (final w in others) w.toJson(),
              ]),
              'shared_sync': legacyProgress(revision, [
                {
                  'kind': 'wish',
                  'id': 'w1',
                  'data': deleting ? null : wishChange(mine).data,
                },
              ]),
            });
            goOnline();
            await _until(
              () => container.read(sharedSyncProvider).error != null,
              '离线',
            );
            await pause();
            // 升级后离线重启，再联网重试。
            container.dispose();
            server.failure = null;
            for (var i = 0; i < 2; i++) {
              if (i > 0) container.dispose();
              await open();
              await syncNow();
              final title = deleted ? null : 'TA 改的';
              expect(wishOf('w1')?.title, title);
              expect(server.data('wish', 'w1')?['title'], title);
              expect(server.items['wish/w1']!.revision, 2);
              expect(server.ops, isEmpty);
              expect(await storedOutbox(), isEmpty);
              expect(
                container.read(sharedSyncProvider).error,
                allOf(contains('冲突'), contains(deleting ? 'TA 改的' : '我改的')),
              );
            }
          });
        }
      }
    }

    for (final merged in const [true, false]) {
      test('旧版漏记队列的修改遇到对方的新版本时，采用后者并提示'
          '${merged ? '' : '（还没有合并过）'}', () async {
        server
          ..put('wish', 'w1', wireOf(wishChange(wish('w1'))))
          ..put(
            'wish',
            'w1',
            wireOf(wishChange(wish('w1').copyWith(title: 'TA 改的'))),
          );
        await start({
          'wishes_data': jsonEncode([
            wish('w1').copyWith(title: '漏记的').toJson(),
          ]),
          'shared_sync': merged
              ? legacyProgress(1, [])
              : jsonEncode({
                  'partnerId': 'partner-1',
                  'epoch': null,
                  'revision': 0,
                  'outbox': <Object>[],
                }),
        });
        await syncNow();
        expect(wishOf('w1')!.title, 'TA 改的');
        expect(server.data('wish', 'w1')!['title'], 'TA 改的');
        expect(
          container.read(sharedSyncProvider).error,
          allOf(contains('冲突'), contains('漏记的')),
        );
      });
    }

    for (final deleted in const [false, true]) {
      test('升级后离线打开旧内容、不作改动就保存，不覆盖对方的${deleted ? '删除' : '修改'}', () async {
        final mine = wish('w1').copyWith(title: '我改的');
        server
          ..put('wish', 'w1', wireOf(wishChange(wish('w1'))))
          ..put(
            'wish',
            'w1',
            deleted
                ? null
                : wireOf(wishChange(wish('w1').copyWith(title: 'TA 改的'))),
          )
          ..failure = offline;
        await start({
          'wishes_data': jsonEncode([mine.toJson()]),
          'shared_sync': legacyProgress(1, [
            {'kind': 'wish', 'id': 'w1', 'data': wishChange(mine).data},
          ]),
        });
        final notifier = container.read(wishesProvider.notifier);
        expect(await notifier.updateWish(mine, from: mine), isTrue);
        await pause();
        server.failure = null;
        await syncNow();
        final title = deleted ? null : 'TA 改的';
        expect(server.data('wish', 'w1')?['title'], title);
        expect(server.items['wish/w1']!.revision, 2);
        expect(server.ops, isEmpty);
        expect(wishOf('w1')?.title, title);
        expect(await storedOutbox(), isEmpty);
        expect(
          container.read(sharedSyncProvider).error,
          allOf(contains('冲突'), contains('我改的')),
        );
      });
    }

    for (final deleted in const [false, true]) {
      test('已提交但没收到响应时，不覆盖对方随后的${deleted ? '删除' : '修改'}，并提示', () async {
        final mine = wish('w1').copyWith(title: '我改的');
        server
          ..put('wish', 'w1', wireOf(wishChange(wish('w1'))))
          ..put('wish', 'w1', wireOf(wishChange(mine)))
          ..put(
            'wish',
            'w1',
            deleted
                ? null
                : wireOf(wishChange(wish('w1').copyWith(title: 'TA 后改的'))),
          )
          ..failure = offline;
        await start({
          'wishes_data': jsonEncode([mine.toJson()]),
          'shared_sync': legacyProgress(1, [
            {'kind': 'wish', 'id': 'w1', 'data': wishChange(mine).data},
          ]),
        });
        goOnline();
        await _until(
          () => container.read(sharedSyncProvider).error != null,
          '离线',
        );
        // 升级后离线重启，仍然记得这一项来历不明。
        container.dispose();
        server.failure = null;

        for (final warned in const [true, true, false]) {
          await open();
          await syncNow();
          final title = deleted ? null : 'TA 后改的';
          expect(server.data('wish', 'w1')?['title'], title);
          expect(wishOf('w1')?.title, title);
          expect(server.ops, isEmpty);
          expect(await storedOutbox(), isEmpty);
          // 发生冲突的这次和下一次运行都提示，之后不再提示。
          expect(
            container.read(sharedSyncProvider).error,
            warned ? allOf(contains('冲突'), contains('我改的')) : isNull,
          );
          container.dispose();
        }
        // 供 tearDown 销毁。
        container = ProviderContainer();
      });
    }

    // 服务端与旧队列内容相同，也不能证明那是本机提交的。
    for (final deleted in const [false, true]) {
      for (final restart in const [false, true]) {
        test('服务端恰为旧队列内容时不会随后覆盖对方的'
            '${deleted ? '删除' : '修改'}${restart ? '（断网重启）' : ''}', () async {
          final first = wish('w1').copyWith(title: '第一次');
          final second = wish('w1').copyWith(title: '第二次');
          server
            ..put('wish', 'w1', wireOf(wishChange(wish('w1'))))
            ..put('wish', 'w1', wireOf(wishChange(first)));
          var changed = false;
          void change() {
            if (changed) return;
            changed = true;
            server.put(
              'wish',
              'w1',
              deleted
                  ? null
                  : wireOf(wishChange(wish('w1').copyWith(title: 'TA 后改的'))),
            );
            if (restart) server.failure = offline;
          }

          // 若核对时发送过该条目，对方正好在此刻改动；否则在核对之后改动。
          server.onHandled = (keys) {
            if (keys.contains('wish/w1')) change();
          };
          await start({
            'wishes_data': jsonEncode([second.toJson()]),
            'shared_sync': legacyProgress(1, [
              {'kind': 'wish', 'id': 'w1', 'data': wishChange(first).data},
            ]),
          });
          await _until(
            () => changed || wishOf('w1')?.title == '第一次',
            '核对',
          );
          await pause();
          change();
          await pause();
          if (restart) {
            container.dispose();
            server.failure = null;
            await open();
          }
          await syncNow();
          final title = deleted ? null : 'TA 后改的';
          expect(server.data('wish', 'w1')?['title'], title);
          expect(wishOf('w1')?.title, title);
          expect(server.items['wish/w1']!.revision, server.revision);
          expect(server.ops, isEmpty);
          expect(await storedOutbox(), isEmpty);
          expect(
            container.read(sharedSyncProvider).error,
            allOf(contains('冲突'), contains('第二次')),
          );
        });
      }
    }

    // 进度有效、队列为空，但本机的 aaa-mine 其实不在服务端。
    for (final (name, capacity, tombstone) in const [
      ('未满', 5000, false),
      ('已满', 1, false),
      ('保留项已被删除', 5000, true),
    ]) {
      test('去重前先核对保留项是否在服务端：$name', () async {
        final mine = event('aaa-mine', '看极光').copyWith(
          sourceWishId: 'w1',
          reminderEnabled: true,
          reminderDaysBefore: 3,
        );
        if (tombstone) server.put('event', 'aaa-mine', null);
        final revision = server.revision;
        server
          ..put('event', 'zzz-theirs', {
            'name': '看极光',
            'date': '2024-05-20T00:00:00.000',
            'sourceWishId': 'w1',
          })
          ..capacity = capacity;
        await start({
          'events': jsonEncode([mine.toJson()]),
          'shared_sync': legacyProgress(revision, []),
        });

        Future<void> check() async {
          await syncNow();
          final full = capacity == 1;
          final kept = tombstone ? 'zzz-theirs' : 'aaa-mine';
          expect(server.data('event', full ? 'zzz-theirs' : kept), isNotNull);
          expect(eventOf(kept)!.reminderEnabled, isTrue);
          expect(eventOf(kept)!.reminderDaysBefore, 3);
          expect(
            container.read(eventsProvider).value,
            hasLength(full ? 2 : 1),
          );
          expect(
            container.read(sharedSyncProvider).error,
            full
                ? contains('已满')
                : tombstone
                ? contains('冲突')
                : isNull,
          );
          // 核对只做一次，不会反复请求。
          await pause();
          final count = server.requests.length;
          await pause();
          expect(server.requests, hasLength(count));
        }

        await check();
        container.dispose();
        await open();
        await check();
      });
    }
  });

  group('编辑保存只写入改动的部分', () {
    test('打开编辑页期间对方改过，没有改动的保存不会写回旧内容', () async {
      final opened = wish('w1').copyWith(
        targetDate: DateTime(2026, 5, 1, 9, 30),
      );
      await start({
        'wishes_data': jsonEncode([opened.toJson()]),
      });
      await syncNow();
      server.put(
        'wish',
        'w1',
        wireOf(
          wishChange(
            opened.copyWith(
              title: 'TA 改的',
              status: WishStatus.completed,
              completedAt: DateTime(2026, 3, 1),
            ),
          ),
        ),
      );
      await syncNow();
      final revision = server.revision;
      // 表单会去掉空白、把空备注当作没有，日期只到天。
      final form = WishModel(
        id: 'w1',
        title: '${opened.title} ',
        description: '',
        category: opened.category,
        targetDate: DateTime(2026, 5, 1),
        createdAt: opened.createdAt,
      );
      final notifier = container.read(wishesProvider.notifier);
      expect(await notifier.updateWish(form, from: opened), isTrue);
      await pause();
      await syncNow();
      expect(server.revision, revision);
      expect(server.ops, isEmpty);
      expect(wishOf('w1')!.title, 'TA 改的');
      expect(wishOf('w1')!.completedAt, DateTime(2026, 3, 1));
    });

    test('只改名称时保留对方刚改的日期，同一字段后写者为准', () async {
      final opened = event('e1', '初见');
      await start({
        'events': jsonEncode([opened.toJson()]),
      });
      await syncNow();
      server.put(
        'event',
        'e1',
        wireOf(
          eventChange(
            opened.copyWith(name: 'TA 改的', date: DateTime(2024, 6, 1)),
          ),
        ),
      );
      await syncNow();
      await container
          .read(eventsProvider.notifier)
          .updateEvent(opened.copyWith(name: '我改的'), from: opened);
      await _until(() => server.data('event', 'e1')!['name'] == '我改的', '送达');
      await syncNow();
      expect(server.data('event', 'e1')!['date'], '2024-06-01T00:00:00.000');
      expect(eventOf('e1')!.date, DateTime(2024, 6, 1));
      expect(server.ops, hasLength(1));
    });

    test('响应丢失后没有改动的保存沿用原标识，不覆盖对方随后的修改', () async {
      await start({
        'wishes_data': jsonEncode([wish('w1').toJson()]),
      }, retry: const Duration(hours: 1));
      await syncNow();
      final notifier = container.read(wishesProvider.notifier);
      final mine = wish('w1').copyWith(title: '我改的');
      server.loseResponse = true;
      await notifier.updateWish(mine, from: wish('w1'));
      await _until(() => !server.loseResponse, '响应丢失');
      await pause();
      final op = ((await storedOutbox()).single as Map)['op'];
      server.put(
        'wish',
        'w1',
        wireOf(wishChange(wish('w1').copyWith(title: 'TA 后改的'))),
      );
      expect(await notifier.updateWish(mine, from: mine), isTrue);
      expect(((await storedOutbox()).single as Map)['op'], op);
      await syncNow();
      expect(server.data('wish', 'w1')!['title'], 'TA 后改的');
      expect(wishOf('w1')!.title, 'TA 后改的');
      expect(server.ops, {op});
      expect(await storedOutbox(), isEmpty);
    });
  });

  group('操作标识', () {
    for (final deleted in const [false, true]) {
      for (final restart in const [false, true]) {
        test('重发后没能写入本机时，${restart ? '重启' : '重试'}'
            '仍会采用对方的${deleted ? '删除' : '修改'}', () async {
          final repository = _FlakyWishesRepository();
          final overrides = [
            wishesRepositoryProvider.overrideWithValue(repository),
          ];
          await start(
            {
              'wishes_data': jsonEncode([wish('w1').toJson()]),
            },
            retry: const Duration(hours: 1),
            overrides: overrides,
          );
          await syncNow();
          server.loseResponse = true;
          await container
              .read(wishesProvider.notifier)
              .updateWish(wish('w1').copyWith(title: '我改的'), from: wish('w1'));
          await _until(() => !server.loseResponse, '响应丢失');
          await pause();
          final op = ((await storedOutbox()).single as Map)['op'];
          server.put(
            'wish',
            'w1',
            deleted
                ? null
                : wireOf(wishChange(wish('w1').copyWith(title: 'TA 后改的'))),
          );

          repository.failing = true;
          goOnline();
          await _until(
            () =>
                container.read(sharedSyncProvider).error?.contains('自动重试') ??
                false,
            '写入失败',
          );
          expect(wishOf('w1')!.title, '我改的');
          expect(((await storedOutbox()).single as Map)['op'], op);
          repository.failing = false;
          if (restart) {
            container.dispose();
            await open(overrides: overrides);
          }
          await syncNow();
          final title = deleted ? null : 'TA 后改的';
          expect(wishOf('w1')?.title, title);
          expect(server.data('wish', 'w1')?['title'], title);
          expect(server.ops, {op});
          expect(await storedOutbox(), isEmpty);
        });
      }
    }

    for (final deleted in const [false, true]) {
      test('响应丢失后重启重发，不覆盖对方随后的${deleted ? '删除' : '修改'}', () async {
        await start({
          'wishes_data': jsonEncode([wish('w1').toJson()]),
        }, retry: const Duration(hours: 1));
        await syncNow();
        server.loseResponse = true;
        await container
            .read(wishesProvider.notifier)
            .updateWish(wish('w1').copyWith(title: '我改的'), from: wish('w1'));
        await _until(() => !server.loseResponse, '响应丢失');
        expect(server.data('wish', 'w1')!['title'], '我改的');
        final op = ((await storedOutbox()).single as Map)['op'];
        expect(server.ops, contains(op));
        server.put(
          'wish',
          'w1',
          deleted
              ? null
              : wireOf(wishChange(wish('w1').copyWith(title: 'TA 后改的'))),
        );
        container.dispose();

        final before = server.requests.length;
        await open();
        await syncNow();
        final resent = [
          for (final request in server.requests.skip(before))
            for (final change in request['changes'] as List<dynamic>)
              (change as Map<String, dynamic>)['op'],
        ];
        expect(resent, [op]);
        final title = deleted ? null : 'TA 后改的';
        expect(server.data('wish', 'w1')?['title'], title);
        expect(wishOf('w1')?.title, title);
        expect(await storedOutbox(), isEmpty);
      });
    }

    for (final deleted in const [false, true]) {
      test('其他批次先拉过对方的${deleted ? '删除' : '修改'}，重发后仍会采用', () async {
        // 上次修改 x 已写入但响应丢失，对方随后又改了 x。
        server
          ..ops.add('op-x')
          ..put('wish', 'x', wireOf(wishChange(wish('x'))))
          ..put(
            'wish',
            'x',
            deleted
                ? null
                : wireOf(wishChange(wish('x').copyWith(title: 'TA 后改的'))),
          );
        final mine = wish('x').copyWith(title: '我改的');
        await start({
          'wishes_data': jsonEncode([
            mine.toJson(),
            for (var i = 0; i < 120; i++) wish('w$i').toJson(),
          ]),
          'shared_sync': progress(
            merge: true,
            outbox: [
              {...wishChange(mine).toWire(), 'op': 'op-x'},
            ],
          ),
        });
        await syncNow();
        // 补传的一批先发出，进度已越过对方对 x 的修改。
        final resent = server.requests.firstWhere(
          (r) => (r['changes'] as List).any((c) => (c as Map)['op'] == 'op-x'),
        );
        expect(resent['since'], greaterThan(2));

        final title = deleted ? null : 'TA 后改的';
        void check() {
          expect(wishOf('x')?.title, title);
          expect(server.data('wish', 'x')?['title'], title);
          expect(server.data('wish', 'w119'), isNotNull);
        }

        check();
        expect(await storedOutbox(), isEmpty);
        container.dispose();
        await open();
        await syncNow();
        check();
      });
    }

    test('响应丢失后本机又改过，以本机最后一次为准', () async {
      await start({
        'wishes_data': jsonEncode([wish('w1').toJson()]),
      }, retry: const Duration(hours: 1));
      await syncNow();
      server.loseResponse = true;
      final notifier = container.read(wishesProvider.notifier);
      await notifier.updateWish(
        wish('w1').copyWith(title: '第一次'),
        from: wish('w1'),
      );
      await _until(() => !server.loseResponse, '响应丢失');
      server.put('wish', 'w1', null);
      await notifier.updateWish(
        wish('w1').copyWith(title: '第二次'),
        from: wish('w1'),
      );
      await _until(
        () => server.data('wish', 'w1')?['title'] == '第二次',
        '再次送达',
      );
      await syncNow();
      expect(wishOf('w1')!.title, '第二次');
      expect(await storedOutbox(), isEmpty);
    });

    test('v2.1.0 遗留的待发内容先落盘再发送，响应丢失后重发不覆盖对方', () async {
      server.failure = const PresenceException(
        PresenceErrorKind.network,
        '无法连接服务器',
      );
      await start({
        'wishes_data': jsonEncode([wish('w1').toJson()]),
        'shared_sync': legacyProgress(0, [
          {'kind': 'wish', 'id': 'w1', 'data': wireOf(wishChange(wish('w1')))},
        ]),
      });
      goOnline();
      await _until(
        () => container.read(sharedSyncProvider).error != null,
        '离线',
      );
      final stored = (await storedOutbox()).cast<Map<String, dynamic>>();
      expect(
        stored.singleWhere((c) => c['id'] == 'w1'),
        allOf(containsPair('uncertain', true), containsPair('ifAbsent', true)),
      );
      var lost = false;
      server
        ..failure = null
        ..onHandled = (keys) {
          if (lost || !keys.contains('wish/w1')) return;
          lost = true;
          expect(server.data('wish', 'w1'), isNotNull);
          server.put(
            'wish',
            'w1',
            wireOf(wishChange(wish('w1').copyWith(title: 'TA 后改的'))),
          );
          throw offline;
        };
      goOnline();
      await _until(() => lost, '响应丢失');
      await syncNow();
      expect(server.data('wish', 'w1')!['title'], 'TA 后改的');
      expect(wishOf('w1')!.title, 'TA 后改的');
      expect(server.ops, isEmpty);
      expect(await storedOutbox(), isEmpty);
    });
  });

  group('服务端不接受的内容', () {
    test('按服务端口径校验 ID 与大小', () {
      bool sendable(String id, String text) =>
          SharedChange(SharedKind.wish, id, {'t': text}).sendable;
      expect(sendable('露营', ''), isTrue);
      expect(sendable('露\t营', ''), isFalse);
      expect(sendable('', ''), isFalse);
      expect(sendable('a' * 64, ''), isTrue);
      expect(sendable('a' * 65, ''), isFalse);
      // {"t":""} 占 8 字节，汉字占 3 字节。
      expect(sendable('w', 'x' * 8184), isTrue);
      expect(sendable('w', 'x' * 8185), isFalse);
      expect(sendable('w', '中' * 2728), isTrue);
      expect(sendable('w', '${'中' * 2728}x'), isFalse);
    });

    test('非法分类与超长备注不阻塞其他内容，修正后恢复同步', () async {
      final tooLong = wish('long').copyWith(description: '长' * 3000);
      await start({
        'wishes_data': jsonEncode([tooLong.toJson(), wish('w1').toJson()]),
        'wish_categories': ['旅行', '露\t营'],
      });
      await syncNow();
      expect(server.items.keys, unorderedEquals(['wish/w1', 'category/旅行']));
      expect(container.read(sharedSyncProvider).error, contains('有 2 条'));
      expect(wishOf('long')!.description, tooLong.description);

      server.put('wish', 'theirs', wireOf(wishChange(wish('theirs'))));
      sync.controller.add(const SharedDataChanged());
      await _until(() => wishOf('theirs') != null, '仍能拉取');

      await container
          .read(wishesProvider.notifier)
          .updateWish(tooLong.copyWith(description: '改短了'), from: tooLong);
      await _until(
        () => server.data('wish', 'long')?['description'] == '改短了',
        '修正后送达',
      );
      await syncNow();
      expect(container.read(sharedSyncProvider).error, contains('有 1 条'));
    });

    test('共享空间已满时只搁置新增内容', () async {
      await start({
        'wishes_data': jsonEncode([wish('w1').toJson(), wish('w2').toJson()]),
      });
      await syncNow();
      server.capacity = server.items.length;
      final notifier = container.read(wishesProvider.notifier);
      await notifier.addWish(wish('new'));
      await notifier.updateWish(
        wish('w1').copyWith(title: '改过'),
        from: wish('w1'),
      );
      await notifier.deleteWish('w2');
      await _until(
        () =>
            server.data('wish', 'w1')!['title'] == '改过' &&
            server.data('wish', 'w2') == null,
        '已有内容照常同步',
      );
      server.put(
        'wish',
        'w1',
        wireOf(wishChange(wish('w1').copyWith(title: 'TA 改的'))),
      );
      sync.controller.add(const SharedDataChanged());
      await _until(() => wishOf('w1')!.title == 'TA 改的', '仍能拉取');
      await _until(
        () => container.read(sharedSyncProvider).error != null,
        '提示未同步',
      );
      expect(container.read(sharedSyncProvider).error, contains('已满'));
      expect(wishOf('new'), isNotNull);
      expect(server.items, isNot(contains('wish/new')));

      // 重启后仍然没有空间：新增内容保留并提示，其余照常同步。
      container.dispose();
      await open();
      await syncNow();
      expect(container.read(sharedSyncProvider).error, contains('已满'));
      expect(wishOf('new'), isNotNull);
      expect(server.items, isNot(contains('wish/new')));
      await container
          .read(wishesProvider.notifier)
          .updateWish(wish('w1').copyWith(title: '重启后改的'), from: wish('w1'));
      await _until(
        () => server.data('wish', 'w1')!['title'] == '重启后改的',
        '重启后照常同步',
      );
      final count = server.requests.length;
      await pause();
      expect(server.requests.length, lessThanOrEqualTo(count + 1));

      // 有空间时补上。
      server.capacity = 5000;
      await syncNow();
      expect(server.data('wish', 'new'), isNotNull);
      expect(container.read(sharedSyncProvider).error, isNull);
    });

    /// 空间已满，新增的 new 被拒。
    Future<void> refuseNew() async {
      await start({
        'wishes_data': jsonEncode([wish('w1').toJson()]),
      });
      await syncNow();
      server.capacity = server.items.length;
      await container.read(wishesProvider.notifier).addWish(wish('new'));
      await _until(
        () =>
            container.read(sharedSyncProvider).error?.contains('已满') ?? false,
        '提示未同步',
      );
    }

    test('删除被拒的新增内容后，不留待发内容和提示', () async {
      await refuseNew();
      await container.read(wishesProvider.notifier).deleteWish('new');
      await _until(
        () => container.read(sharedSyncProvider).error == null,
        '提示消失',
      );
      await syncNow();
      expect(container.read(sharedSyncProvider).error, isNull);
      expect(await storedOutbox(), isEmpty);
      // 没有把删除发给服务端。
      expect(server.sent('wish', 'new')!['data'], isNotNull);

      container.dispose();
      await open();
      await syncNow();
      expect(container.read(sharedSyncProvider).error, isNull);
      expect(await storedOutbox(), isEmpty);
      expect(server.items, isNot(contains('wish/new')));
      await container
          .read(wishesProvider.notifier)
          .updateWish(wish('w1').copyWith(title: '改过'), from: wish('w1'));
      await _until(
        () => server.data('wish', 'w1')!['title'] == '改过',
        '已有内容照常同步',
      );
    });

    test('重启后离线删除被拒的新增内容，联网后同样不留提示', () async {
      await refuseNew();
      container.dispose();
      server.failure = offline;
      await open();
      await container.read(wishesProvider.notifier).deleteWish('new');
      expect(await storedOutbox(), hasLength(1));
      server.failure = null;
      await syncNow();
      expect(container.read(sharedSyncProvider).error, isNull);
      expect(await storedOutbox(), isEmpty);
      expect(server.items, isNot(contains('wish/new')));
    });

    test('新增已写入但响应丢失时，删除仍会送达', () async {
      await start({}, retry: const Duration(hours: 1));
      await syncNow();
      server.loseResponse = true;
      final notifier = container.read(wishesProvider.notifier);
      await notifier.addWish(wish('new'));
      await _until(() => !server.loseResponse, '响应丢失');
      expect(server.data('wish', 'new'), isNotNull);
      server.capacity = server.items.length;
      await notifier.deleteWish('new');
      await _until(() => server.data('wish', 'new') == null, '删除送达');
      expect(server.items, contains('wish/new'));
      await syncNow();
      expect(await storedOutbox(), isEmpty);
    });

    test('被拒之后对方写入了同一条目，本机的修改照常送达', () async {
      await refuseNew();
      server.put(
        'wish',
        'new',
        wireOf(wishChange(wish('new').copyWith(title: 'TA 的'))),
      );
      sync.controller.add(const SharedDataChanged());
      await _until(() => server.data('wish', 'new')!['title'] == '看极光', '送达');
      await _until(
        () => container.read(sharedSyncProvider).error == null,
        '提示消失',
      );
      expect(wishOf('new')!.title, '看极光');
    });

    test('空间已满时不因去重删除对方唯一可用的纪念日', () async {
      final mine = event('aaa-mine', '看极光').copyWith(
        sourceWishId: 'w1',
        reminderEnabled: true,
        reminderDaysBefore: 3,
      );
      server
        ..put('event', 'zzz-shared', {
          'name': '看极光',
          'date': '2024-05-20T00:00:00.000',
          'sourceWishId': 'w1',
        })
        ..capacity = 1;
      await start({
        'events': jsonEncode([mine.toJson()]),
      });
      void check() {
        expect(container.read(sharedSyncProvider).error, contains('已满'));
        expect(server.data('event', 'zzz-shared'), isNotNull);
        expect(server.items, isNot(contains('event/aaa-mine')));
        expect(eventOf('aaa-mine')!.reminderEnabled, isTrue);
        expect(eventOf('zzz-shared'), isNotNull);
      }

      await syncNow();
      check();
      await syncNow();
      check();
      container.dispose();
      await open();
      await syncNow();
      check();

      // 保留项传上去之后才去掉另一条。
      server.capacity = 5000;
      await syncNow();
      expect(server.data('event', 'aaa-mine'), isNotNull);
      expect(server.items, contains('event/zzz-shared'));
      expect(server.data('event', 'zzz-shared'), isNull);
      expect(eventOf('zzz-shared'), isNull);
      expect(eventOf('aaa-mine')!.reminderEnabled, isTrue);
      expect(eventOf('aaa-mine')!.reminderDaysBefore, 3);
      expect(await storedOutbox(), isEmpty);
    });

    test('代理一直限制为 8 KiB 时，缩小批次后全部送达', () async {
      server.proxyLimit = 8 * 1024;
      await start({
        'wishes_data': jsonEncode([
          for (var i = 0; i < 12; i++)
            wish('long$i').copyWith(description: '很长的备注' * 300).toJson(),
        ]),
      });
      await syncNow();
      for (var i = 0; i < 12; i++) {
        expect(server.data('wish', 'long$i'), isNotNull);
      }
      expect(container.read(sharedSyncProvider).error, isNull);
      expect(await storedOutbox(), isEmpty);
      await container.read(wishesProvider.notifier).deleteWish('long0');
      await _until(() => server.data('wish', 'long0') == null, '删除送达');
    });

    test('单条超过代理限制时搁置并提示，其余照常，放开并重连后补上', () async {
      server.proxyLimit = 6 * 1024;
      await start({
        'wishes_data': jsonEncode([
          wish('huge').copyWith(description: '长' * 2300).toJson(),
          wish('w1').toJson(),
          wish('w2').toJson(),
        ]),
      });
      await syncNow();
      expect(
        container.read(sharedSyncProvider).error,
        allOf(contains('有 1 条'), contains('大小'), isNot(contains('升级'))),
      );
      expect(server.items, isNot(contains('wish/huge')));
      expect(server.data('wish', 'w1'), isNotNull);
      await container.read(wishesProvider.notifier).deleteWish('w2');
      await _until(() => server.data('wish', 'w2') == null, '删除送达');
      await pause();
      final count = server.requests.length;
      await pause();
      expect(server.requests, hasLength(count));

      server.proxyLimit = null;
      await syncNow();
      expect(server.data('wish', 'huge'), isNotNull);
      expect(container.read(sharedSyncProvider).error, isNull);
    });
  });

  test('同一响应新增保留项并删除重复项时，提醒挪到保留项', () async {
    final legacy = EventModel(
      id: 'zzz-legacy',
      name: '看极光',
      date: DateTime(2026, 2, 1),
      reminderEnabled: true,
      reminderDaysBefore: 7,
      reminderHour: 21,
      reminderMinute: 30,
      sourceWishId: 'w1',
    );
    final plain = event(
      'plain',
      '普通',
    ).copyWith(reminderEnabled: true, reminderHour: 6);
    await start({
      'events': jsonEncode([
        legacy.toJson(),
        plain.toJson(),
        event('other', '其他').toJson(),
      ]),
    });
    await syncNow();

    final scheduled = <Object?>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notifications, (call) async {
          if (call.method == 'zonedSchedule') {
            scheduled.add((call.arguments as Map)['id']);
          }
          return null;
        });
    server
      ..put('event', 'aaa-partner', {
        'name': '看极光',
        'date': '2026-02-01T00:00:00.000',
        'sourceWishId': 'w1',
      })
      ..put('event', 'zzz-legacy', null)
      ..put('event', 'plain', null);
    sync.controller.add(const SharedDataChanged());
    await _until(() => eventOf('aaa-partner') != null, '拉取');
    await syncNow();

    final kept = eventOf('aaa-partner')!;
    expect(eventOf('zzz-legacy'), isNull);
    expect(kept.reminderEnabled, isTrue);
    expect(kept.reminderDaysBefore, 7);
    expect((kept.reminderHour, kept.reminderMinute), (21, 30));
    expect(
      scheduled,
      unorderedEquals([kept.notificationId, kept.advanceNotificationId]),
    );
    // 普通删除不迁移提醒，提醒也不上传。
    expect(eventOf('plain'), isNull);
    expect(eventOf('other')!.reminderEnabled, isFalse);
    expect(
      server.data('event', 'aaa-partner')!.keys,
      isNot(anyElement(isIn(EventModel.localKeys))),
    );
  });

  for (final (name, status, error, pending) in const [
    ('v2.1.0', 400, 'invalid_sync', 0),
    ('更早的 Rust', 400, 'unexpected_body', 0),
    ('更早的 Rust（待发内容超过 8 KiB）', 400, 'unexpected_body', 6),
    ('没有此接口的', 404, 'not_found', 0),
  ]) {
    test('遇到$name服务端时提示升级并停止重试，升级重连后补传', () async {
      // 测试环境默认拦截 HTTP，这里需要真实的本地连接。
      final overrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = overrides);
      final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sockets = <WebSocket>[];
      addTearDown(() async {
        for (final socket in sockets) {
          unawaited(socket.close());
        }
        await http.close(force: true);
      });
      var upgraded = false;
      var calls = 0;
      http.listen((request) async {
        if (request.uri.path == '/ws') {
          final socket = await WebSocketTransformer.upgrade(request);
          sockets.add(socket);
          socket.listen((_) {});
          return;
        }
        final body = await utf8.decodeStream(request);
        final response = request.response
          ..headers.contentType = ContentType.json;
        final Object reply;
        if (request.uri.path == '/api/pair') {
          reply = {'partnerId': 'partner-1'};
        } else if (request.uri.path != '/api/sync') {
          response.statusCode = 400;
          reply = {'error': 'unexpected_body'};
        } else {
          calls++;
          if (utf8.encode(body).length > 8 * 1024) {
            // 更早的服务端先检查请求体大小，再检查路由。升级后代理仍有同样的限制。
            response.statusCode = 413;
            reply = {'error': 'invalid_request'};
          } else if (upgraded) {
            reply = server.handle(jsonDecode(body) as Map<String, dynamic>);
          } else {
            response.statusCode = status;
            reply = {'error': error};
          }
        }
        response.write(jsonEncode(reply));
        await response.close();
      });

      final service = PresenceSyncService(
        PresenceRepository(),
        retryBase: const Duration(milliseconds: 10),
      );
      addTearDown(service.dispose);
      final waiting = [
        for (var i = 0; i < pending; i++)
          wish('long$i').copyWith(description: '很长的备注' * 300),
      ];
      await start({
        if (pending > 0)
          'shared_sync': progress(
            outbox: [for (final w in waiting) wishChange(w).toWire()],
          ),
        'presence_credentials': jsonEncode(
          PairCredentials(
            serverUrl: 'http://127.0.0.1:${http.port}',
            deviceId: 'me',
            token: 't' * 43,
            partnerId: 'partner-1',
          ).toJson(),
        ),
        'wishes_data': jsonEncode([
          wish('w1').toJson(),
          for (final w in waiting) w.toJson(),
        ]),
      }, service: service);
      await service.restore();
      await service.connect();
      await _until(
        () => container.read(sharedSyncProvider).error != null,
        '识别旧服务端',
      );
      expect(container.read(sharedSyncProvider).error, contains('升级'));
      await pause();
      final count = calls;
      await container
          .read(wishesProvider.notifier)
          .updateWish(wish('w1').copyWith(title: '等待升级'), from: wish('w1'));
      await pause();
      expect(calls, count);
      // 其他接口的同名错误不当作服务端过旧。
      await expectLater(
        service.createInvite(),
        throwsA(
          isA<PresenceException>().having(
            (e) => e.kind,
            'kind',
            PresenceErrorKind.server,
          ),
        ),
      );

      upgraded = true;
      await sockets.last.close();
      await _until(
        () => server.data('wish', 'w1')?['title'] == '等待升级',
        '升级后补传',
      );
      await _until(
        () => container.read(sharedSyncProvider).syncedAt != null,
        '同步完成',
      );
      expect(container.read(sharedSyncProvider).error, isNull);
      for (final w in waiting) {
        expect(server.data('wish', w.id), isNotNull);
      }
    });
  }
}
