import 'dart:convert';

import 'package:flutter/material.dart' show DateUtils;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/wish_model.dart';
import '../repositories/shared_sync_repository.dart';
import '../repositories/wishes_repository.dart';
import 'events_provider.dart' show SerialListWrites, mergeEdited, sameText;
import 'shared_sync_provider.dart';

final wishesRepositoryProvider = Provider((_) => WishesRepository());

final wishesProvider =
    AsyncNotifierProvider<WishesNotifier, List<WishModel>>(WishesNotifier.new);

final wishCategoriesProvider =
    AsyncNotifierProvider<WishCategoriesNotifier, List<String>>(
        WishCategoriesNotifier.new);

class WishesNotifier extends AsyncNotifier<List<WishModel>>
    with SerialListWrites<WishModel> {
  WishesRepository get _repo => ref.read(wishesRepositoryProvider);

  @override
  Future<List<WishModel>> build() => _repo.loadWishes();

  /// 等已排队的写操作结束后读取，结果包含它们的修改。
  Future<List<WishModel>> loadSettled() => _write((current) async => current);

  Future<void> addWish(WishModel wish) => _write((current) async {
        final added = _withCompletedAt(wish, null);
        await _commit([...current, added], wishChange(added));
      });

  /// 心愿已不存在（被对方删除）时返回 false，不会恢复它。
  ///
  /// [from] 为用户修改时看到的原内容。只应用与它不同的部分，期间由对方改过的其他
  /// 内容保持不变；没有变化时不写入，也不影响已有的待发内容。
  Future<bool> updateWish(WishModel wish, {required WishModel from}) =>
      _write((current) async {
        final index = current.indexWhere((w) => w.id == wish.id);
        if (index < 0) return false;
        final latest = current[index];
        final description = mergeEdited(
          wish.description,
          from.description,
          latest.description,
          sameText,
        );
        final targetDate = mergeEdited(
          wish.targetDate,
          from.targetDate,
          latest.targetDate,
          DateUtils.isSameDay,
        );
        final merged = latest.copyWith(
          title: mergeEdited(wish.title, from.title, latest.title, sameText),
          description: description,
          clearDescription: description == null,
          category: mergeEdited(wish.category, from.category, latest.category),
          targetDate: targetDate,
          clearTargetDate: targetDate == null,
          status: mergeEdited(wish.status, from.status, latest.status),
        );
        // 完成时间只随状态变化。
        final updated = merged.status == latest.status
            ? merged
            : _withCompletedAt(merged, latest);
        if (jsonEncode(updated.toJson()) != jsonEncode(latest.toJson())) {
          await _commit([...current]..[index] = updated, wishChange(updated));
        }
        return true;
      });

  Future<void> deleteWish(String id) => _write((current) async {
        if (!current.any((w) => w.id == id)) return;
        await _commit(
          current.where((w) => w.id != id).toList(),
          SharedChange(SharedKind.wish, id, null),
        );
      });

  /// 应用对方经服务端同步来的变更，值为 null 表示删除。不会再回传服务端。
  ///
  /// [keep] 在写入前逐条判断是否仍应采用，排队期间本机改过的条目不能被盖掉。
  Future<void> applyRemote(
    Map<String, WishModel?> changes, {
    required bool Function(String id) keep,
  }) =>
      _write((current) async {
        final existing = {for (final w in current) w.id: w};
        final accepted = {
          for (final MapEntry(:key, :value) in changes.entries)
            if (keep(key) &&
                jsonEncode(value?.toJson()) !=
                    jsonEncode(existing[key]?.toJson()))
              key: value,
        };
        if (accepted.isEmpty) return;
        await _save([
          for (final w in current)
            if (!accepted.containsKey(w.id)) w else ?accepted[w.id],
          for (final MapEntry(:key, :value) in accepted.entries)
            if (value != null && !existing.containsKey(key)) value,
        ]);
      });

  /// 变为完成时记录时间，取消完成时清除；已完成的心愿再编辑不改变原完成时间。
  static WishModel _withCompletedAt(WishModel wish, WishModel? previous) {
    if (wish.status != WishStatus.completed) {
      return wish.copyWith(clearCompletedAt: true);
    }
    if (previous?.status == WishStatus.completed) {
      return wish.copyWith(completedAt: wish.completedAt ?? previous?.completedAt);
    }
    return wish.copyWith(completedAt: wish.completedAt ?? DateTime.now());
  }

  Future<R> _write<R>(Future<R> Function(List<WishModel> current) write) =>
      runWrite(load: _repo.loadWishes, write: write);

  /// 保存本机的修改，并记入待发队列。
  Future<void> _commit(List<WishModel> wishes, SharedChange change) => ref
      .read(sharedSyncProvider.notifier)
      .write(origin, [change], () => _save(wishes));

  Future<void> _save(List<WishModel> wishes) async {
    await _repo.saveWishes(wishes);
    state = AsyncData(wishes);
  }
}

class WishCategoriesNotifier extends AsyncNotifier<List<String>>
    with SerialListWrites<String> {
  WishesRepository get _repo => ref.read(wishesRepositoryProvider);

  @override
  Future<List<String>> build() => _repo.loadCategories();

  /// 等已排队的写操作结束后读取，结果包含它们的修改。
  Future<List<String>> loadSettled() => runWrite(
        load: _repo.loadCategories,
        write: (current) async => current,
      );

  Future<void> addCategory(String category) => runWrite(
        load: _repo.loadCategories,
        write: (current) async {
          if (current.contains(category)) return;
          final updated = [...current, category];
          await ref
              .read(sharedSyncProvider.notifier)
              .write(
                origin,
                [categoryChange(category)],
                () => _save(updated),
              );
        },
      );

  /// 并入对方的分类，已有的忽略。配对已变化（[valid] 为 false）时放弃。
  Future<void> applyRemote(
    List<String> categories, {
    required bool Function() valid,
  }) =>
      runWrite(
        load: _repo.loadCategories,
        write: (current) async {
          if (!valid()) return;
          final added = categories.where((c) => !current.contains(c)).toSet();
          if (added.isEmpty) return;
          await _save([...current, ...added]);
        },
      );

  Future<void> _save(List<String> categories) async {
    await _repo.saveCategories(categories);
    state = AsyncData(categories);
  }
}
