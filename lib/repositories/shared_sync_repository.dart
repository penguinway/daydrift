import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

/// 共享条目的种类，与服务端 POST /api/sync 的 kind 一致。
enum SharedKind { event, wish, category }

/// 一条待上报或收到的共享变更。[data] 为 null 表示删除。
class SharedChange {
  SharedChange(
    this.kind,
    this.id,
    this.data, {
    this.ifAbsent = false,
    String? op,
  }) : op = op ?? (ifAbsent ? null : const Uuid().v4());

  /// 服务端对单个条目 data 的上限，按序列化后的 UTF-8 字节计。
  static const _maxData = 8 * 1024;

  final SharedKind kind;
  final String id;
  final Map<String, dynamic>? data;

  /// 仅在服务端还没有该条目（含墓碑）时写入，否则服务端返回当前版本。
  final bool ifAbsent;

  /// 本次修改的唯一标识，重试和重启后不变，服务端据此忽略重复的请求。
  /// [ifAbsent] 的条目本身可以重复发送，不需要标识。
  final String? op;

  /// 是否符合服务端的限制。不符合的条目不能发送，否则整批都会被拒收。
  late final bool sendable =
      validId(id) &&
      (data == null || utf8.encode(jsonEncode(data)).length <= _maxData);

  /// 与服务端对 id 的要求一致：1–64 个 UTF-16 码元，不含控制字符。
  static bool validId(String id) =>
      id.isNotEmpty && id.length <= 64 && !id.codeUnits.any((c) => c < 32);

  String get key => '${kind.name}/$id';

  Map<String, dynamic> toWire() => {
    'kind': kind.name,
    'id': id,
    'data': data,
    if (ifAbsent) 'ifAbsent': true,
    'op': ?op,
  };

  /// 未知种类返回 null，便于以后扩展。缺少 data 不等于删除，同样视为无效。
  static SharedChange? fromWire(Map<String, dynamic> json) {
    final kind = SharedKind.values.asNameMap()[json['kind']];
    final id = json['id'];
    final data = json['data'];
    if (kind == null ||
        id is! String ||
        !json.containsKey('data') ||
        (data != null && data is! Map)) {
      return null;
    }
    final ifAbsent = json['ifAbsent'] == true;
    return SharedChange(
      kind,
      id,
      (data as Map?)?.cast<String, dynamic>(),
      ifAbsent: ifAbsent,
      // 不需要标识，丢弃多余的，它可能不合法而使整批被拒收。
      op: ifAbsent ? null : json['op'] as String?,
    );
  }
}

/// 待发队列中的一项，表示该条目在本机有待上报的修改。本机列表才是数据的依据。
class PendingChange {
  PendingChange(
    this.change, {
    this.draft = false,
    this.uncertain = false,
    this.previous,
    this.proof,
  });

  /// 无法证明属于当前配对周期、或是否已经提交过的修改：只在服务端没有该条目时
  /// 才写入，否则采用服务端版本，内容不同时提示。
  PendingChange.unproven(SharedKind kind, String id, Map<String, dynamic>? data)
    : this(SharedChange(kind, id, data, ifAbsent: true), uncertain: true);

  final SharedChange change;

  /// 被服务端版本取代时需要提示。发送方式与普通补传相同。
  final bool uncertain;

  /// 列表还没确认写完，暂不能发送。重启后仍是草稿时，对照列表判断是否写成。
  final bool draft;

  /// 草稿顶替的上一项，列表没写成时恢复。
  final PendingChange? previous;

  /// 首次合并前的修改属于哪一次配对的凭据，只在内存中有效。
  final Object? proof;

  String get key => change.key;
  bool get ifAbsent => change.ifAbsent;

  Map<String, dynamic> toJson() => {
    ...change.toWire(),
    if (draft) 'draft': true,
    if (uncertain) 'uncertain': true,
    'previous': ?previous?.toJson(),
  };

  /// 内容无效时抛错。只有 [previous] 无效时单独丢弃它。两者都会调用 [onInvalid]，
  /// 要求重新合并。
  ///
  /// v2.1.0 的队列（[legacy]）没有标识，其他修改的标识也可能损坏。它们可能已经提交
  /// 过，换成新标识会被当作另一次修改，因此只作为 [uncertain] 保留。
  factory PendingChange.fromJson(
    Map<String, dynamic> json, {
    required bool legacy,
    required void Function(Object error) onInvalid,
  }) {
    final op = json['op'];
    final known =
        !legacy &&
        (json['ifAbsent'] == true ||
            op is String && SharedChange.validId(op));
    final change = SharedChange.fromWire(known ? json : {...json, 'op': null});
    if (change == null) throw const FormatException('无效的待发条目');
    if (!known) {
      onInvalid(const FormatException('没有合法的操作标识'));
      return PendingChange.unproven(change.kind, change.id, change.data);
    }
    PendingChange? previous;
    try {
      if (json['previous'] case final raw?) {
        previous = PendingChange.fromJson(
          raw as Map<String, dynamic>,
          legacy: legacy,
          onInvalid: onInvalid,
        );
      }
    } catch (e) {
      onInvalid(e);
    }
    return PendingChange(
      change,
      draft: json['draft'] == true,
      uncertain: json['uncertain'] == true,
      previous: previous,
    );
  }
}

/// 共享数据的同步进度，只对 [partnerId] 这一次配对有效。
class SharedSyncState {
  const SharedSyncState({
    this.partnerId,
    this.epoch,
    this.revision = 0,
    this.merge = false,
    this.check = false,
    this.outbox = const [],
    this.conflicts = const [],
  });

  /// 从 v2.1.0 之后写入，用于识别旧版进度。
  static const _format = 2;

  final String? partnerId;

  /// 服务端为这次配对生成的标识，[outbox] 中的修改都属于它；为 null 表示这次配对
  /// 还未与服务端合并过。需要重新合并时只设 [merge]，不清除归属。
  final String? epoch;
  final int revision;

  /// 需要补传本机全部条目并从头拉取。
  final bool merge;

  /// 由 v2.1.0 升级而来，下一次合并时全部本机条目都按来历不明处理。旧版可能漏记过
  /// 本机修改，也可能跳过了对方的修改，修订号不足以说明两端一致。
  final bool check;
  final List<PendingChange> outbox;

  /// 因冲突没有保留的本机内容的名称，供提示使用。
  final List<String> conflicts;

  SharedSyncState copyWith({
    int? revision,
    bool? merge,
    bool? check,
    List<PendingChange>? outbox,
    List<String>? conflicts,
  }) => SharedSyncState(
    partnerId: partnerId,
    epoch: epoch,
    revision: revision ?? this.revision,
    merge: merge ?? this.merge,
    check: check ?? this.check,
    outbox: outbox ?? this.outbox,
    conflicts: conflicts ?? this.conflicts,
  );

  Map<String, dynamic> toJson() => {
    'format': _format,
    'partnerId': partnerId,
    'epoch': epoch,
    'revision': revision,
    'merge': merge,
    'check': check,
    'outbox': [for (final change in outbox) change.toJson()],
    'conflicts': conflicts,
  };

  /// 逐条读取待发队列。无效的一条单独隔离并要求重新合并，不影响其余条目。
  /// v2.1.0 的进度同样要求重新合并。
  factory SharedSyncState.fromJson(Map<String, dynamic> json) {
    final legacy = json['format'] != _format;
    var merge = legacy || json['merge'] == true;
    void onInvalid(Object error) {
      if (!legacy) debugPrint('隔离无效的待发条目：${error.runtimeType}');
      merge = true;
    }

    final outbox = <PendingChange>[];
    for (final raw in json['outbox'] as List<dynamic>? ?? const []) {
      try {
        outbox.add(
          PendingChange.fromJson(
            raw as Map<String, dynamic>,
            legacy: legacy,
            onInvalid: onInvalid,
          ),
        );
      } catch (e) {
        onInvalid(e);
      }
    }
    return SharedSyncState(
      partnerId: json['partnerId'] as String?,
      epoch: json['epoch'] as String?,
      revision: json['revision'] as int? ?? 0,
      merge: merge,
      check: legacy || json['check'] == true,
      outbox: outbox,
      conflicts: [
        for (final name in json['conflicts'] as List<dynamic>? ?? const [])
          if (name is String) name,
      ],
    );
  }
}

class SharedSyncRepository {
  static const _key = 'shared_sync';

  /// 内容整体损坏时从头同步：重新合并会补传本机全部条目，不会丢失本机数据。
  /// 读取本身失败时抛错，调用方不得当作没有进度。
  Future<SharedSyncState> load() async {
    final raw = (await SharedPreferences.getInstance()).getString(_key);
    if (raw == null) return const SharedSyncState();
    try {
      return SharedSyncState.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (e) {
      debugPrint('同步进度已损坏，将重新合并：${e.runtimeType}');
      return const SharedSyncState();
    }
  }

  /// 写入失败时抛错，并丢弃 SharedPreferences 内存中尚未落盘的值。
  Future<void> save(SharedSyncState state) async {
    final prefs = await SharedPreferences.getInstance();
    var saved = false;
    try {
      saved = await prefs.setString(_key, jsonEncode(state.toJson()));
    } finally {
      if (!saved) await prefs.reload();
    }
    if (!saved) throw StateError('同步进度保存失败');
  }
}
