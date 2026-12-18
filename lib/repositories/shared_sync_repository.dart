import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 共享条目的种类，与服务端 POST /api/sync 的 kind 一致。
enum SharedKind { event, wish, category }

/// 一条待上报或收到的共享变更。[data] 为 null 表示删除。
class SharedChange {
  const SharedChange(this.kind, this.id, this.data, {this.ifAbsent = false});

  final SharedKind kind;
  final String id;
  final Map<String, dynamic>? data;

  /// 仅在服务端还没有该条目时写入，用于配对后首次合并本机已有数据。
  final bool ifAbsent;

  String get key => '${kind.name}/$id';

  Map<String, dynamic> toWire() => {
    'kind': kind.name,
    'id': id,
    'data': data,
    if (ifAbsent) 'ifAbsent': true,
  };

  /// 未知种类返回 null，便于以后扩展。
  static SharedChange? fromWire(Map<String, dynamic> json) {
    final kind = SharedKind.values.asNameMap()[json['kind']];
    final id = json['id'];
    final data = json['data'];
    if (kind == null || id is! String || (data != null && data is! Map)) {
      return null;
    }
    return SharedChange(
      kind,
      id,
      (data as Map?)?.cast<String, dynamic>(),
      ifAbsent: json['ifAbsent'] == true,
    );
  }
}

/// 共享数据的同步进度，只对 [partnerId] 这一次配对有效。
class SharedSyncState {
  const SharedSyncState({
    this.partnerId,
    this.epoch,
    this.revision = 0,
    this.outbox = const [],
  });

  final String? partnerId;

  /// 服务端为这次配对生成的标识；为 null 表示还未与服务端合并过。
  final String? epoch;
  final int revision;
  final List<SharedChange> outbox;

  Map<String, dynamic> toJson() => {
    'partnerId': partnerId,
    'epoch': epoch,
    'revision': revision,
    'outbox': [for (final change in outbox) change.toWire()],
  };

  factory SharedSyncState.fromJson(Map<String, dynamic> json) =>
      SharedSyncState(
        partnerId: json['partnerId'] as String?,
        epoch: json['epoch'] as String?,
        revision: json['revision'] as int? ?? 0,
        outbox: [
          for (final raw in json['outbox'] as List<dynamic>? ?? const [])
            ?SharedChange.fromWire(raw as Map<String, dynamic>),
        ],
      );
}

class SharedSyncRepository {
  static const _key = 'shared_sync';

  /// 数据损坏时从头同步：重新合并会补传本机全部条目，不会丢失本机数据。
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

  Future<void> save(SharedSyncState state) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setString(_key, jsonEncode(state.toJson()))) {
      await prefs.reload();
      throw StateError('同步进度保存失败');
    }
  }
}
