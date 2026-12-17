import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/wish_model.dart';
import '../repositories/wishes_repository.dart';
import 'events_provider.dart' show SerialListWrites;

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

  Future<void> addWish(WishModel wish) => _write(
        (current) => _save([...current, _withCompletedAt(wish, null)]),
      );

  Future<void> updateWish(WishModel wish) => _write((current) async {
        final index = current.indexWhere((w) => w.id == wish.id);
        if (index < 0) return;
        await _save(
          [...current]..[index] = _withCompletedAt(wish, current[index]),
        );
      });

  Future<void> deleteWish(String id) => _write(
        (current) => _save(current.where((w) => w.id != id).toList()),
      );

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
        },
      );
}
