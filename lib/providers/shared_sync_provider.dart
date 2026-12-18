import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/event_model.dart';
import '../models/presence_models.dart' show SyncConnection;
import '../models/wish_model.dart';
import '../repositories/shared_sync_repository.dart';
import '../services/presence_sync_service.dart';
import 'events_provider.dart';
import 'presence_provider.dart';
import 'wishes_provider.dart';

final sharedSyncRepositoryProvider = Provider((_) => SharedSyncRepository());

/// 本地修改后等待片刻再上报，合并连续的编辑。
final sharedSyncDebounceProvider = Provider(
  (_) => const Duration(milliseconds: 600),
);

/// 失败重试的退避基数。
final sharedSyncRetryProvider = Provider((_) => const Duration(seconds: 5));

/// 已配对时，纪念日、心愿与心愿分类经服务端在双方之间同步。
final sharedSyncProvider =
    NotifierProvider<SharedSyncNotifier, SharedSyncStatus>(
      SharedSyncNotifier.new,
    );

class SharedSyncStatus {
  const SharedSyncStatus({this.syncing = false, this.error, this.syncedAt});

  final bool syncing;

  /// 最近一次失败的原因，可直接展示。
  final String? error;
  final DateTime? syncedAt;
}

/// 同步规则：
/// - 每次本地修改记入待发队列，按条目覆盖服务端，后到者为准；删除留下墓碑。
/// - 配对后首次同步（或服务端数据已重置）时，本机全部条目以「仅在服务端没有时写入」
///   的方式补传，再采用服务端版本，双方数据取并集。
/// - 对方修改后服务端经 WebSocket 通知，收到后拉取。
/// - 解除配对后本机数据保留，进度清零。
class SharedSyncNotifier extends Notifier<SharedSyncStatus> {
  static const _maxChanges = 100;
  static const _maxBody = 48 * 1024;
  static const _maxItem = 8 * 1024;

  SharedSyncState _state = const SharedSyncState();
  Future<void> _ready = Future.value();
  bool _disposed = false;
  bool _running = false;
  bool _again = false;

  /// 服务端不支持或拒收时停止重试，直到重新连上服务端。
  bool _blocked = false;
  Timer? _timer;
  int _attempts = 0;

  PresenceSyncService get _sync => ref.read(presenceSyncProvider);
  SharedSyncRepository get _repository =>
      ref.read(sharedSyncRepositoryProvider);

  @override
  SharedSyncStatus build() {
    _disposed = false;
    final subscription = _sync.events.listen(_onEvent);
    ref.onDispose(() {
      _disposed = true;
      _timer?.cancel();
      subscription.cancel();
    });
    _ready = _repository.load().then(
      (loaded) {
        _state = loaded;
      },
      onError: (Object e) {
        debugPrint('读取同步进度失败：${e.runtimeType}');
      },
    );
    _schedule();
    return const SharedSyncStatus();
  }

  /// 记录一次本地修改；未配对时忽略，配对后的首次合并会补传全部本地数据。
  Future<void> record(
    SharedKind kind,
    String id,
    Map<String, dynamic>? data,
  ) async {
    try {
      await _ready;
      final partnerId = _sync.credentials?.partnerId;
      if (_disposed || partnerId == null) return;
      _bind(partnerId);
      _setState(
        _withOutbox([
          ..._state.outbox.where((c) => c.key != '${kind.name}/$id'),
          SharedChange(kind, id, data),
        ]),
      );
      await _persist();
      _schedule();
    } catch (e) {
      debugPrint('记录待同步的修改失败：${e.runtimeType}');
    }
  }

  void _onEvent(SyncEvent event) {
    switch (event) {
      case PairChanged(:final partnerId):
        _blocked = false;
        _attempts = 0;
        _ready = _ready
            .then((_) {
              _state = SharedSyncState(partnerId: partnerId);
              return _repository.save(_state);
            })
            .catchError((Object e) {
              debugPrint('重置同步进度失败：${e.runtimeType}');
            });
        if (!_disposed) state = const SharedSyncStatus();
        if (partnerId != null) _schedule();
      case ConnectionChanged(connection: SyncConnection.online):
        _blocked = false;
        _attempts = 0;
        _schedule(Duration.zero);
      case SharedDataChanged():
        _schedule(Duration.zero);
      default:
        break;
    }
  }

  void _schedule([Duration? delay]) {
    if (_disposed || _blocked) return;
    _timer?.cancel();
    _timer = Timer(delay ?? ref.read(sharedSyncDebounceProvider), _kick);
  }

  Future<void> _kick() async {
    if (_running) {
      _again = true;
      return;
    }
    _running = true;
    try {
      do {
        _again = false;
        await _run();
      } while (_again && !_disposed);
    } finally {
      _running = false;
    }
  }

  Future<void> _run() async {
    await _ready;
    while (!_disposed) {
      final partnerId = _sync.credentials?.partnerId;
      if (partnerId == null) return _status(const SharedSyncStatus());
      _bind(partnerId);
      final epoch = _state.epoch;
      final batch = epoch == null ? const <SharedChange>[] : _takeBatch();
      _status(SharedSyncStatus(syncing: true, syncedAt: state.syncedAt));
      try {
        final result = await _sync.syncShared({
          'epoch': epoch,
          'since': _state.revision,
          'changes': [for (final change in batch) change.toWire()],
        });
        if (_disposed) return;
        // 请求期间配对已变化，结果作废。
        if (result.partnerId != _sync.credentials?.partnerId ||
            result.partnerId != _state.partnerId) {
          continue;
        }
        final json = result.json;
        // 服务端的数据属于新的配对周期（或本机从未合并过），先补传本机数据。
        if (json['reset'] == true || json['epoch'] != epoch) {
          await _merge(json['epoch'] as String);
          continue;
        }
        final revision = json['revision'] as int;
        final more = json['more'] as bool;
        final changes = [
          for (final raw in json['changes'] as List<dynamic>)
            ?SharedChange.fromWire(raw as Map<String, dynamic>),
        ];
        // 已送达的条目出队；请求期间又被修改的条目是新对象，会保留下来。
        final outbox = _state.outbox
            .where((c) => !batch.any((sent) => identical(sent, c)))
            .toList();
        _setState(_withOutbox(outbox));
        // 仍有待发修改的条目以本机为准，稍后会覆盖服务端；
        // 服务端原样返回的本机刚发出的内容也无需再写一遍。
        final pending = {for (final c in outbox) c.key};
        final sent = {for (final c in batch) c.key: jsonEncode(c.data)};
        await _apply([
          for (final c in changes)
            if (!pending.contains(c.key) && sent[c.key] != jsonEncode(c.data))
              c,
        ]);
        if (_disposed || _state.partnerId != result.partnerId) continue;
        _setState(
          SharedSyncState(
            partnerId: _state.partnerId,
            epoch: epoch,
            revision: revision,
            outbox: _state.outbox,
          ),
        );
        await _persist();
        if (!more && _state.outbox.isEmpty) {
          _attempts = 0;
          return _status(SharedSyncStatus(syncedAt: DateTime.now()));
        }
      } on PresenceException catch (e) {
        if (_disposed) return;
        switch (e.kind) {
          case PresenceErrorKind.unsupported ||
              PresenceErrorKind.rejected ||
              PresenceErrorKind.storageFull:
            _blocked = true;
            return _status(SharedSyncStatus(error: e.message));
          case PresenceErrorKind.forbidden ||
              PresenceErrorKind.unauthorized ||
              PresenceErrorKind.notConfigured ||
              PresenceErrorKind.notRegistered:
            // 配对状态变化会另行通知。
            return _status(const SharedSyncStatus());
          default:
            return _retry(e.message);
        }
      } catch (e) {
        if (_disposed) return;
        debugPrint('同步纪念日和心愿失败：${e.runtimeType}');
        return _retry('同步纪念日和心愿失败，稍后自动重试');
      }
    }
  }

  void _retry(String message) {
    _status(SharedSyncStatus(error: message, syncedAt: state.syncedAt));
    final base = ref.read(sharedSyncRetryProvider);
    _schedule(base * (1 << math.min(_attempts++, 6)));
  }

  /// 服务端为这次配对开启了新的数据（首次同步或重新配对后），补传本机全部条目。
  Future<void> _merge(String epoch) async {
    final partnerId = _state.partnerId;
    final events = await ref.read(eventsRepositoryProvider).loadEvents();
    final wishes = ref.read(wishesRepositoryProvider);
    final wishList = await wishes.loadWishes();
    final categories = await wishes.loadCategories();
    if (_disposed || _state.partnerId != partnerId) return;
    final queued = {for (final c in _state.outbox) c.key};
    final upload = [
      for (final e in events) eventChange(e, ifAbsent: true),
      for (final w in wishList) wishChange(w, ifAbsent: true),
      for (final c in categories) categoryChange(c, ifAbsent: true),
    ].where((c) => !queued.contains(c.key));
    // 补传在前，期间产生的真实修改在后，后者在服务端覆盖前者。
    _setState(
      SharedSyncState(
        partnerId: partnerId,
        epoch: epoch,
        outbox: [...upload, ..._state.outbox],
      ),
    );
    await _persist();
  }

  Future<void> _apply(List<SharedChange> changes) async {
    final events = <String, EventModel?>{};
    final wishes = <String, WishModel?>{};
    final categories = <String>[];
    for (final c in changes) {
      final data = c.data;
      try {
        switch (c.kind) {
          case SharedKind.event:
            events[c.id] = data == null
                ? null
                : EventModel.fromJson({
                    // 提醒只看本机，即使对方传来也忽略。
                    for (final MapEntry(:key, :value) in data.entries)
                      if (!EventModel.localKeys.contains(key)) key: value,
                    'id': c.id,
                  });
          case SharedKind.wish:
            wishes[c.id] = data == null
                ? null
                : WishModel.fromJson({...data, 'id': c.id});
          case SharedKind.category:
            // 心愿分类目前不支持删除。
            if (data != null) categories.add(c.id);
        }
      } catch (e) {
        debugPrint('忽略无法解析的共享条目：${e.runtimeType}');
      }
    }
    if (events.isNotEmpty) {
      await ref.read(eventsProvider.notifier).applyRemote(events);
    }
    if (wishes.isNotEmpty) {
      await ref.read(wishesProvider.notifier).applyRemote(wishes);
    }
    if (categories.isNotEmpty) {
      await ref.read(wishCategoriesProvider.notifier).applyRemote(categories);
    }
  }

  /// 取出一批待发条目。过大的条目服务端不会接受，直接丢弃以免阻塞队列。
  List<SharedChange> _takeBatch() {
    final batch = <SharedChange>[];
    final oversized = <SharedChange>[];
    var size = 64;
    for (final change in _state.outbox) {
      final bytes = utf8.encode(jsonEncode(change.toWire())).length;
      if (change.id.isEmpty ||
          change.id.length > 64 ||
          bytes > _maxItem + 128) {
        oversized.add(change);
        continue;
      }
      if (batch.length >= _maxChanges || size + bytes > _maxBody) break;
      batch.add(change);
      size += bytes + 1;
    }
    if (oversized.isNotEmpty) {
      debugPrint('丢弃 ${oversized.length} 条过大的共享条目');
      _setState(
        _withOutbox(
          _state.outbox.where((c) => !oversized.contains(c)).toList(),
        ),
      );
    }
    return batch;
  }

  /// 切换到新的配对时，进度和待发队列都从头开始。
  void _bind(String partnerId) {
    if (_state.partnerId != partnerId) {
      _setState(SharedSyncState(partnerId: partnerId));
    }
  }

  SharedSyncState _withOutbox(List<SharedChange> outbox) => SharedSyncState(
    partnerId: _state.partnerId,
    epoch: _state.epoch,
    revision: _state.revision,
    outbox: outbox,
  );

  void _setState(SharedSyncState value) => _state = value;

  /// 按调用顺序落盘，每次写入当时最新的进度。失败时抛给调用方，不影响后续写入。
  Future<void> _persist() {
    final write = _ready.then((_) => _repository.save(_state));
    _ready = write.catchError((Object e) {
      debugPrint('保存同步进度失败：${e.runtimeType}');
    });
    return write;
  }

  void _status(SharedSyncStatus value) {
    if (!_disposed) state = value;
  }
}

Map<String, dynamic> _withoutId(Map<String, dynamic> json) =>
    json..remove('id');

/// 不含提醒设置，提醒由各自在本机设置。
SharedChange eventChange(EventModel event, {bool ifAbsent = false}) =>
    SharedChange(
      SharedKind.event,
      event.id,
      _withoutId(event.toJson())
        ..removeWhere((key, _) => EventModel.localKeys.contains(key)),
      ifAbsent: ifAbsent,
    );

SharedChange wishChange(WishModel wish, {bool ifAbsent = false}) =>
    SharedChange(
      SharedKind.wish,
      wish.id,
      _withoutId(wish.toJson()),
      ifAbsent: ifAbsent,
    );

SharedChange categoryChange(String name, {bool ifAbsent = false}) =>
    SharedChange(SharedKind.category, name, const {}, ifAbsent: ifAbsent);
