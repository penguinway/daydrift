import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/wish_model.dart';
import '../repositories/shared_sync_repository.dart';
import '../repositories/wishes_repository.dart';
import 'events_provider.dart' show SerialListWrites;
import 'shared_sync_provider.dart';

void _share(Ref ref, SharedChange change) => unawaited(ref
    .read(sharedSyncProvider.notifier)
    .record(change.kind, change.id, change.data));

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

  Future<void> addWish(WishModel wish) => _write((current) async {
        final added = _withCompletedAt(wish, null);
        await _save([...current, added]);
        _share(ref, wishChange(added));
      });

  Future<void> updateWish(WishModel wish) => _write((current) async {
        final index = current.indexWhere((w) => w.id == wish.id);
        if (index < 0) return;
        final updated = _withCompletedAt(wish, current[index]);
        await _save([...current]..[index] = updated);
        _share(ref, wishChange(updated));
      });

  Future<void> deleteWish(String id) => _write((current) async {
        if (!current.any((w) => w.id == id)) return;
        await _save(current.where((w) => w.id != id).toList());
        _share(ref, SharedChange(SharedKind.wish, id, null));
      });

  /// 应用对方经服务端同步来的变更，值为 null 表示删除。不会再回传服务端。
  Future<void> applyRemote(Map<String, WishModel?> changes) =>
      _write((current) async {
        final existing = {for (final w in current) w.id};
        await _save([
          for (final w in current)
            if (!changes.containsKey(w.id)) w else ?changes[w.id],
          for (final MapEntry(:key, :value) in changes.entries)
            if (value != null && !existing.contains(key)) value,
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

  Future<void> _write(Future<void> Function(List<WishModel> current) write) =>
      runWrite(load: _repo.loadWishes, write: write);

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

  Future<void> addCategory(String category) => runWrite(
        load: _repo.loadCategories,
        write: (current) async {
          if (current.contains(category)) return;
          final updated = [...current, category];
          await _repo.saveCategories(updated);
          state = AsyncData(updated);
          _share(ref, categoryChange(category));
        },
      );

  /// 并入对方的分类，已有的忽略。
  Future<void> applyRemote(List<String> categories) => runWrite(
        load: _repo.loadCategories,
        write: (current) async {
          final added = categories.where((c) => !current.contains(c)).toSet();
          if (added.isEmpty) return;
          final updated = [...current, ...added];
          await _repo.saveCategories(updated);
          state = AsyncData(updated);
        },
      );
}
