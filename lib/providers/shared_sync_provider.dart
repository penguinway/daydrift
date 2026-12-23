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

  /// 最近一次失败或部分内容没有同步的原因，可直接展示。
  final String? error;
  final DateTime? syncedAt;
}

/// 本机修改在开始排队时的配对归属，用于在实际写入时判断配对是否已经变化。
typedef SyncOrigin = ({int round, bool loaded, String? epoch, Object? proof});

/// 同步规则：
/// - 本机列表是数据的唯一依据，待发队列只记录哪些条目有待上报的修改，不会用来
///   改写列表。按条目覆盖服务端，后到者为准；删除留下墓碑。
/// - 每次本地修改先以草稿记入队列，列表写成后才转正并发送。重启时对照列表决定
///   草稿的去留，因此没写成的修改不会在之后被执行。
/// - 队列中的修改都属于 [SharedSyncState.epoch]。配对周期变化时，本机现存的条目以
///   「仅在服务端没有时写入」的方式补传，再采用服务端版本，双方数据取并集。
/// - 能证明属于当前配对周期、且带有原操作标识的修改才会覆盖服务端。不能证明的
///   （旧周期的、首次合并前来历不明的、v2.1.0 遗留的）只在服务端没有该条目时写入，
///   否则以服务端为准，并提示哪些本机内容没有保留。
/// - 队列中还有某条目的修改时，拉取到的同一条目不会盖掉它。已送达的修改要等服务端
///   返回的版本写入本机后才出队，写入失败时重发可再次取得。
/// - 对方修改后服务端经 WebSocket 通知，收到后拉取。
/// - 解除配对后本机数据保留，进度清零。
///
/// 等待关系：列表的写操作会等待 [_loaded] 与 [_persist]，因此这两者不能等待列表的
/// 写操作；只有同步流程 [_run] 可以。
class SharedSyncNotifier extends Notifier<SharedSyncStatus> {
  static const _maxChanges = 100;
  static const _maxBody = 48 * 1024;

  SharedSyncState _state = const SharedSyncState();

  /// [_state] 所属的配对代次。
  int _round = 0;

  /// [_state] 中有尚未落盘的内容。
  bool _unsaved = false;

  /// 首次读取，失败后可重试。完成前不得写入进度，以免覆盖还没读到的内容。
  Future<void>? _loading;

  /// 各次落盘依次排队。
  Future<void> _lastSave = Future.value();

  /// 服务端因容量不足拒绝、此后没再发送过的新增条目，重新连上后再试。
  final _refused = <PendingChange>{};

  /// 单独发送仍超过服务器允许大小的条目，重新连上后再试。
  final _oversized = <PendingChange>{};

  /// 单个请求的大小上限。收到 413 后逐次减半，重新连上后恢复。
  int _bodyLimit = _maxBody;

  /// 读取到的进度所属的配对周期，读取完成前开始排队的修改以它为准。
  String? _loadedEpoch;
  bool _ready = false;

  /// 首次合并前，证明修改属于当前配对的凭据：本次运行中亲历了配对，或修改发生在
  /// 取得 epoch 的那次请求期间。[_adopted] 为取得当前 epoch 时有效的那一个。
  Object? _observed;
  Object? _asking;
  Object? _adopted;

  /// 上次运行中因冲突没有保留的内容，本次运行中继续提示。
  List<String> _earlier = const [];
  bool _disposed = false;
  bool _running = false;
  bool _again = false;

  /// 已用不带修改的小请求确认服务端支持同步。连接变化或请求失败后重新确认。
  bool _probed = false;

  /// 服务端不支持或拒收时停止重试，直到重新连上服务端。
  bool _blocked = false;
  Timer? _timer;
  int _attempts = 0;

  PresenceSyncService get _sync => ref.read(presenceSyncProvider);

  @override
  SharedSyncStatus build() {
    _disposed = false;
    _round = _sync.pairEpoch;
    final subscription = _sync.events.listen(_onEvent);
    ref.onDispose(() {
      _disposed = true;
      _timer?.cancel();
      subscription.cancel();
    });
    _loading = null;
    _loaded().ignore();
    _schedule();
    return const SharedSyncStatus();
  }

  Future<void> _loaded() => _loading ??= _load().catchError((
    Object e,
    StackTrace stack,
  ) {
    debugPrint('读取同步进度失败：${e.runtimeType}');
    _loading = null;
    Error.throwWithStackTrace(e, stack);
  });

  Future<void> _load() async {
    final loaded = await ref.read(sharedSyncRepositoryProvider).load();
    if (_disposed) return;
    var outbox = loaded.outbox;
    if (outbox.any((c) => c.draft)) {
      // 此时还没有列表写操作能越过 _loaded，读到的就是最终内容。
      final events = ref.read(eventsRepositoryProvider);
      final wishes = ref.read(wishesRepositoryProvider);
      final stored = {
        for (final c in _uploads(
          await events.loadEvents(),
          await wishes.loadWishes(),
          await wishes.loadCategories(),
        ))
          c.key: c,
      };
      outbox = [for (final c in outbox) ?_settle(c, stored[c.key])];
    }
    if (_disposed) return;
    _state = loaded.copyWith(outbox: outbox, conflicts: const []);
    _earlier = loaded.conflicts;
    _loadedEpoch = loaded.epoch;
    _ready = true;
    // 读取时可能改写过队列，须先落盘再发送。
    _unsaved =
        loaded.outbox.isNotEmpty || loaded.merge || _earlier.isNotEmpty;
  }

  /// 上次退出时没有确认的待发项，以列表中的内容 [stored] 为准重新确定。
  static PendingChange? _settle(PendingChange pending, SharedChange? stored) {
    if (!pending.draft) return pending;
    // 内容不同说明列表没写成，这次修改没有发生，不能拿原内容去覆盖对方。
    return jsonEncode(pending.change.data) == jsonEncode(stored?.data)
        ? PendingChange(pending.change)
        : pending.previous;
  }

  /// 现在开始排队的本机修改属于哪一次配对。
  SyncOrigin currentOrigin() {
    if (!_disposed && _ready && _round != _sync.pairEpoch) _bind();
    return (
      round: _disposed ? _round : _sync.pairEpoch,
      loaded: _ready,
      epoch: _state.epoch,
      proof: _observed ?? _asking,
    );
  }

  bool _belongs(SyncOrigin origin) {
    if (origin.round != _round) return false;
    final epoch = origin.loaded ? origin.epoch : _loadedEpoch;
    return epoch == _state.epoch ||
        epoch == null && origin.proof != null && origin.proof == _adopted;
  }

  /// 保存一次本地修改：[changes] 先以草稿落盘，再执行 [save] 写入列表，两者都成功后
  /// 才发送。任何一步失败都会撤销并抛错。须在该列表的写操作排队内调用。
  ///
  /// [origin] 为这次修改开始排队时的 [currentOrigin]。
  /// [valid] 变为 false 时放弃，返回 false。
  Future<bool> write(
    SyncOrigin origin,
    List<SharedChange> changes,
    Future<void> Function() save, {
    bool Function()? valid,
  }) async {
    bool cancelled() => valid != null && !valid();
    if (changes.isEmpty) {
      if (cancelled()) return false;
      await save();
      return true;
    }
    await _loaded();
    if (cancelled()) return false;
    if (!_disposed && _round != _sync.pairEpoch) _bind();
    // 只看进度所属的配对，不看凭证：启动时凭证可能还没恢复。
    // 从未配对过时不必入队，首次合并会补传全部本机数据。
    if (_disposed || _state.partnerId == null) {
      await save();
      return true;
    }
    // 排队期间配对周期变了也一样：新周期的合并排在这次写入之后，会以列表为准。
    // 只记下哪些条目改过，被新周期的内容取代时提示。
    if (!_belongs(origin)) {
      await save();
      if (_state.partnerId != null && (_state.epoch == null || _state.merge)) {
        final known = {for (final c in _state.outbox) c.key};
        _setOutbox([
          ..._state.outbox,
          for (final c in changes)
            if (!known.contains(c.key))
              PendingChange.unproven(c.kind, c.id, c.data),
        ]);
      }
      return true;
    }
    // 写入期间配对周期变化时，草稿会随旧队列一起作废，下面的转正与撤销都不再生效；
    // 新周期的合并会等这次写入结束，再以列表内容为准。
    final ops = {for (final c in changes) c.op};
    final keys = {for (final c in changes) c.key};
    final replaced = {
      for (final c in _state.outbox)
        if (keys.contains(c.key)) c.key: c,
    };
    _setOutbox([
      ..._state.outbox.where((c) => !keys.contains(c.key)),
      for (final c in changes)
        PendingChange(
          c,
          draft: true,
          previous: replaced[c.key],
          proof: origin.proof,
        ),
    ]);
    var saved = false;
    try {
      await _persist();
      if (cancelled()) return false;
      await save();
      return saved = true;
    } finally {
      _setOutbox([
        for (final c in _state.outbox)
          if (!ops.contains(c.change.op))
            c
          else if (!saved)
            ?c.previous
          else if (c.change.data != null || !_refused.contains(c.previous))
            PendingChange(c.change, proof: c.proof),
        // 其余是从未上传成功的新增条目，删除后不必上报。
      ]);
      if (!_disposed) {
        // 尽快记下结果。没能落盘也不要紧，重启时会对照列表。
        _persist().ignore();
        _schedule();
      }
    }
  }

  void _onEvent(SyncEvent event) {
    if (_disposed) return;
    switch (event) {
      case PairChanged(:final partnerId):
        _blocked = false;
        _probed = false;
        _attempts = 0;
        _retrySkipped();
        _loaded().then((_) async {
          if (_disposed) return;
          _bind();
          if (_unsaved) await _persist();
        }).ignore();
        state = const SharedSyncStatus();
        if (partnerId != null) _schedule();
      case ConnectionChanged(connection: SyncConnection.online):
        _blocked = false;
        _probed = false;
        _attempts = 0;
        _retrySkipped();
        _schedule(Duration.zero);
      case SharedDataChanged():
        _schedule(Duration.zero);
      default:
        break;
    }
  }

  /// 之前被拒或超限的条目重新参与发送。
  void _retrySkipped() {
    _refused.clear();
    _oversized.clear();
    _bodyLimit = _maxBody;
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
    while (!_disposed) {
      // 配对变化后，本轮的请求、合并、写入和失败处理全部作废。
      final round = _sync.pairEpoch;
      bool stale() => _disposed || round != _sync.pairEpoch;
      var batch = const <PendingChange>[];
      try {
        await _loaded();
        if (stale()) continue;
        final partnerId = _sync.credentials?.partnerId;
        if (partnerId == null) return _status(const SharedSyncStatus());
        _bind();
        final epoch = _state.epoch;
        if (epoch != null && _state.merge) {
          await _merge(stale);
          if (stale()) continue;
        }
        if (_unsaved) await _persist();
        if (stale()) continue;
        // 更早的服务端会先因请求过大返回 413，用小请求才能认出它不支持同步。
        if (epoch != null && _probed) batch = _takeBatch();
        _asking = epoch == null ? Object() : null;
        _status(SharedSyncStatus(syncing: true, syncedAt: state.syncedAt));
        final result = await _sync.syncShared({
          'protocol': 2,
          'epoch': epoch,
          'since': _state.revision,
          'changes': [for (final c in batch) c.change.toWire()],
        });
        if (stale() || result.partnerId != _state.partnerId) continue;
        _probed = true;
        final json = result.json;
        // 服务端的数据属于新的配对周期（或本机从未合并过），先补传本机数据。
        if (json['reset'] == true || json['epoch'] != epoch) {
          _adopt(json['epoch'] as String);
          continue;
        }
        final revision = json['revision'] as int;
        final more = json['more'] as bool;
        final changes = [
          for (final raw in json['changes'] as List<dynamic>)
            ?SharedChange.fromWire(raw as Map<String, dynamic>),
        ];
        final rejected = {
          for (final raw in json['rejected'] as List<dynamic>? ?? const [])
            if (raw case {'kind': final String kind, 'id': final String id})
              '$kind/$id',
        };
        // 服务端只拒绝它没有的条目，所以被拒的删除已经达到目的，按已送达处理。
        _refused.addAll(
          batch.where((c) => c.change.data != null && rejected.contains(c.key)),
        );
        // 已送达的条目可以出队；请求期间又被修改的条目是新对象，会保留下来。
        // 服务端已有的条目不必再补传，以服务端版本为准。
        final received = {for (final c in changes) c.key: c};
        // 对方随后写入了同一条目，它已在服务端，可以照常发送。
        _refused.removeWhere((c) => received.containsKey(c.key));
        final done = {
          ...batch.where((c) => !_refused.contains(c)),
          ..._state.outbox.where(
            (c) => c.ifAbsent && received.containsKey(c.key),
          ),
        };
        final lost = _superseded(done, received);
        // 写入成功后才出队。失败时整批重发，服务端会再次返回这些条目的当前版本。
        await _apply(changes, done: done, more: more, stale: stale);
        if (stale()) continue;
        _setState(
          _state.copyWith(
            revision: revision,
            outbox: _state.outbox.where((c) => !done.contains(c)).toList(),
            conflicts: [
              ..._state.conflicts,
              for (final MapEntry(key: pending, value: name) in lost.entries)
                // 期间又改过的，本机的新内容会照常送达。
                if (_state.outbox.contains(pending)) name,
            ],
          ),
        );
        await _persist();
        if (stale()) continue;
        if (!more && !_state.outbox.any(_canSend)) {
          _attempts = 0;
          return _status(
            SharedSyncStatus(error: _notice(), syncedAt: DateTime.now()),
          );
        }
      } on PresenceException catch (e) {
        if (stale()) continue;
        if (e.kind == PresenceErrorKind.tooLarge && batch.isNotEmpty) {
          // 小请求刚刚成功过，只是这一批太大。每次至少减半或搁置一条，必然收敛。
          if (batch.length == 1) {
            _oversized.add(batch.single);
          } else {
            _bodyLimit = _sizeOf(batch) ~/ 2;
          }
          continue;
        }
        _asking = null;
        _probed = false;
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
        if (stale()) continue;
        _asking = null;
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

  /// 留在队列里、暂时无法同步的内容说明，没有时为 null。
  String? _notice() {
    final invalid = _state.outbox.where((c) => !c.change.sendable).length;
    final full = _state.outbox.where(_refused.contains).length;
    final large = _state.outbox.where(_oversized.contains).length;
    final lost = {..._earlier, ..._state.conflicts};
    final notes = [
      if (invalid > 0) '有 $invalid 条内容太长或分类名含特殊字符，没有同步给 TA',
      if (full > 0) '共享空间已满，有 $full 条新内容没有同步给 TA',
      if (large > 0) '有 $large 条内容超过服务器允许的大小，没有同步给 TA',
      if (lost.isNotEmpty)
        '${lost.take(3).map((name) => '「$name」').join()}'
            '${lost.length > 3 ? '等 ${lost.length} 项' : ''}'
            '的本机内容与共享内容冲突，已采用共享内容',
    ];
    return notes.isEmpty ? null : notes.join('；');
  }

  /// 切换到新的配对时，进度和待发队列都从头开始。
  void _bind() {
    final round = _sync.pairEpoch;
    final partnerId = _sync.credentials?.partnerId;
    if (_round == round && _state.partnerId == partnerId) return;
    // 代次变了，说明本次运行中亲历了这次配对。
    _observed = _round != round && partnerId != null ? Object() : null;
    _asking = null;
    _adopted = null;
    _round = round;
    _earlier = const [];
    _refused.clear();
    _oversized.clear();
    _setState(SharedSyncState(partnerId: partnerId));
  }

  /// 归入服务端的配对周期 [epoch]，随后由 [_merge] 补传。
  ///
  /// 首次合并前、能证明属于这次配对的修改仍然有效。其余的（包括还在写入的）只记下
  /// 哪些条目来历不明，由 [_merge] 按列表的最终内容补传。
  void _adopt(String epoch) {
    final proof = _state.epoch == null ? _observed ?? _asking : null;
    _adopted = proof;
    _observed = null;
    _asking = null;
    _refused.clear();
    PendingChange? convert(PendingChange? c) {
      if (c == null || c.ifAbsent && !c.uncertain) return null;
      if (proof == null || c.proof != proof) {
        return PendingChange.unproven(c.change.kind, c.change.id, c.change.data);
      }
      return PendingChange(
        c.change,
        draft: c.draft,
        previous: convert(c.previous),
        proof: c.proof,
      );
    }

    _setState(
      SharedSyncState(
        partnerId: _state.partnerId,
        epoch: epoch,
        merge: true,
        check: _state.check,
        conflicts: _state.conflicts,
        outbox: [for (final c in _state.outbox) ?convert(c)],
      ),
    );
  }

  /// [done] 中来历不明、又与服务端版本不同的各项及其名称。
  static Map<PendingChange, String> _superseded(
    Set<PendingChange> done,
    Map<String, SharedChange> received,
  ) {
    final lost = <PendingChange, String>{};
    for (final c in done) {
      final change = c.change;
      final current = received[c.key];
      if (!c.uncertain || current == null || _sameContent(current, change)) {
        continue;
      }
      final data = change.data ?? current.data;
      lost[c] = '${data?['name'] ?? data?['title'] ?? change.id}';
    }
    return lost;
  }

  /// 补传本机全部条目，并从头拉取。
  ///
  /// 先等正在进行的列表写入结束再读取，作废的草稿写成了什么都以列表为准。
  ///
  /// 来历不明的待发项只表示哪些条目需要提示，内容同样以列表为准。
  Future<void> _merge(bool Function() stale) async {
    final events = await ref.read(eventsProvider.notifier).loadSettled();
    if (stale()) return;
    final wishes = await ref.read(wishesProvider.notifier).loadSettled();
    if (stale()) return;
    final categories = await ref
        .read(wishCategoriesProvider.notifier)
        .loadSettled();
    if (stale()) return;
    final uncertain = {
      for (final c in _state.outbox)
        for (final item in [c, ?c.previous])
          if (item.uncertain) item.key: item.change,
    };
    final uploads = {
      for (final c in _uploads(events, wishes, categories))
        c.key: PendingChange(
          c,
          uncertain: _state.check || uncertain.containsKey(c.key),
        ),
    };
    for (final MapEntry(:key, value: change) in uncertain.entries) {
      // 列表中已经没有了：服务端也没有时什么都不会发生，否则会恢复并提示。
      // 心愿分类不支持删除。
      if (change.kind == SharedKind.category) continue;
      uploads.putIfAbsent(
        key,
        () => PendingChange.unproven(change.kind, change.id, null),
      );
    }
    // 归入新周期之后的修改是真实修改，排在补传之后。
    final pending = _state.outbox.where((c) => !c.ifAbsent).toList();
    final queued = {for (final c in pending) c.key};
    _refused.clear();
    _setState(
      _state.copyWith(
        revision: 0,
        merge: false,
        check: false,
        outbox: [
          for (final MapEntry(:key, :value) in uploads.entries)
            if (!queued.contains(key)) value,
          for (final c in pending)
            // 读取之后才开始的写入若失败，仍要补传原内容。
            if (c.draft && (c.previous?.ifAbsent ?? true))
              PendingChange(
                c.change,
                draft: true,
                previous: uploads[c.key],
                proof: c.proof,
              )
            else
              c,
        ],
      ),
    );
  }

  /// 把服务端返回的 [changes] 写入本机列表。
  ///
  /// 各项条件都在列表实际写入前才判断，那时排在前面的本机修改已经有了结果。
  /// [done] 为已送达、写入成功后就会出队的各项，不再优先于服务端版本。
  Future<void> _apply(
    List<SharedChange> changes, {
    required Set<PendingChange> done,
    required bool more,
    required bool Function() stale,
  }) async {
    final events = <String, EventModel?>{};
    final wishes = <String, WishModel?>{};
    final categories = <String>[];
    for (final c in changes) {
      final data = c.data;
      try {
        switch (c.kind) {
          case SharedKind.event:
            events[c.id] = data == null ? null : _eventOf(c, data);
          case SharedKind.wish:
            wishes[c.id] = data == null ? null : _wishOf(c, data);
          case SharedKind.category:
            // 心愿分类目前不支持删除。
            if (data != null) categories.add(c.id);
        }
      } catch (e) {
        debugPrint('忽略无法解析的共享条目：${e.runtimeType}');
      }
    }
    bool valid() => !stale();
    // 本机又改过的条目以本机为准，稍后会覆盖服务端。
    bool keep(SharedKind kind, String id) =>
        valid() &&
        !_state.outbox.any(
          (c) =>
              !c.ifAbsent && !done.contains(c) && c.key == '${kind.name}/$id',
        );
    // 本次响应中返回、且不是墓碑的纪念日，确定在服务端。
    final present = {
      for (final c in changes)
        if (c.kind == SharedKind.event && c.data != null) c.id,
    };
    // 拉取完后总要检查一次重复的纪念日：有的可能是上一页才写入的。
    if ((events.isNotEmpty || !more) && valid()) {
      await ref
          .read(eventsProvider.notifier)
          .applyRemote(
            events,
            valid: valid,
            keep: (id) => keep(SharedKind.event, id),
            confirmed: present.contains,
            // 补传一次，服务端会返回它的当前版本。已在队列中的（包括被拒和超限的）
            // 不重复加入，因此不会反复请求。
            onUnconfirmed: (event) {
              final check = PendingChange(eventChange(event, ifAbsent: true));
              if (more || _state.outbox.any((c) => c.key == check.key)) return;
              _setOutbox([..._state.outbox, check]);
            },
          );
    }
    if (wishes.isNotEmpty && valid()) {
      await ref
          .read(wishesProvider.notifier)
          .applyRemote(wishes, keep: (id) => keep(SharedKind.wish, id));
    }
    if (categories.isNotEmpty && valid()) {
      await ref
          .read(wishCategoriesProvider.notifier)
          .applyRemote(categories, valid: valid);
    }
  }

  bool _canSend(PendingChange pending) =>
      !pending.draft &&
      !_refused.contains(pending) &&
      !_oversized.contains(pending) &&
      pending.change.sendable;

  /// 取出一批待发条目。服务端不会接受的留在队列里，不影响其他条目。
  List<PendingChange> _takeBatch() {
    final batch = <PendingChange>[];
    var size = _sizeOf(const []);
    for (final pending in _state.outbox) {
      if (!_canSend(pending)) continue;
      if (batch.length >= _maxChanges) break;
      size += _sizeOf([pending]) - _sizeOf(const []);
      // 单独一条总要试一次，否则上限减小后会一直发不出去。
      if (size > _bodyLimit && batch.isNotEmpty) break;
      batch.add(pending);
    }
    return batch;
  }

  /// 请求体的大致字节数，含固定字段。
  static int _sizeOf(List<PendingChange> batch) => batch.fold(
    128,
    (size, c) => size + utf8.encode(jsonEncode(c.change.toWire())).length + 1,
  );

  void _setOutbox(List<PendingChange> outbox) =>
      _setState(_state.copyWith(outbox: outbox));

  void _setState(SharedSyncState value) {
    _state = value;
    _unsaved = true;
  }

  /// 按调用顺序落盘，每次写入当时最新的进度。失败时抛给调用方，不影响后续写入。
  Future<void> _persist() {
    final repository = ref.read(sharedSyncRepositoryProvider);
    final write = _lastSave.then((_) async {
      final saving = _state;
      _unsaved = true;
      await repository.save(saving);
      if (identical(saving, _state)) _unsaved = false;
    });
    _lastSave = write.catchError((Object e) {
      debugPrint('保存同步进度失败：${e.runtimeType}');
    });
    return write;
  }

  void _status(SharedSyncStatus value) {
    if (!_disposed) state = value;
  }
}

/// 提醒只看本机，即使对方传来也忽略。
EventModel _eventOf(SharedChange change, Map<String, dynamic> data) =>
    EventModel.fromJson({
      for (final MapEntry(:key, :value) in data.entries)
        if (!EventModel.localKeys.contains(key)) key: value,
      'id': change.id,
    });

WishModel _wishOf(SharedChange change, Map<String, dynamic> data) =>
    WishModel.fromJson({...data, 'id': change.id});

/// 内容是否相同，不受服务端返回的键顺序影响。
bool _sameContent(SharedChange a, SharedChange b) =>
    jsonEncode(_normalized(a)) == jsonEncode(_normalized(b));

Map<String, dynamic>? _normalized(SharedChange change) {
  final data = change.data;
  if (data == null) return null;
  try {
    return switch (change.kind) {
      SharedKind.event => eventChange(_eventOf(change, data)).data,
      SharedKind.wish => wishChange(_wishOf(change, data)).data,
      SharedKind.category => const {},
    };
  } catch (_) {
    return data;
  }
}

/// 首次合并时补传的内容。
List<SharedChange> _uploads(
  List<EventModel> events,
  List<WishModel> wishes,
  List<String> categories,
) => [
  for (final e in events) eventChange(e, ifAbsent: true),
  for (final w in wishes) wishChange(w, ifAbsent: true),
  for (final c in categories) categoryChange(c, ifAbsent: true),
];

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
