import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';
import '../models/event_model.dart';
import '../models/wish_model.dart';
import '../repositories/events_repository.dart';
import '../services/notification_service.dart';

final eventsRepositoryProvider = Provider((_) => EventsRepository());

final eventsProvider =
    AsyncNotifierProvider<EventsNotifier, List<EventModel>>(EventsNotifier.new);

/// 让列表类 Notifier 的写操作排队执行，并始终以存储中的数据为基准。
mixin SerialListWrites<T> on AsyncNotifier<List<T>> {
  Future<void> _lastWrite = Future.value();

  /// [load] 失败时直接抛错，不会执行 [write]，因此读失败不会覆盖原数据。
  Future<R> runWrite<R>({
    required Future<List<T>> Function() load,
    required Future<R> Function(List<T> current) write,
  }) {
    final result = _lastWrite.then((_) async {
      try {
        // 等首次加载结束，避免其结果稍后盖掉本次写入的状态。
        await future;
      } catch (_) {
        // 加载失败由下面的 load 重试并决定能否写入。
      }
      return write(await load());
    });
    _lastWrite = result.then((_) {}, onError: (_) {});
    return result;
  }
}

class EventsNotifier extends AsyncNotifier<List<EventModel>>
    with SerialListWrites<EventModel> {
  final _notifications = NotificationService();

  EventsRepository get _repo => ref.read(eventsRepositoryProvider);

  @override
  Future<List<EventModel>> build() async {
    final events = await _repo.loadEvents();
    await _notifications.rescheduleAll(events);
    return events;
  }

  Future<void> addEvent(EventModel event) => _write((current) async {
        await _save([...current, event]);
        await _notifications.scheduleReminder(event);
      });

  Future<void> updateEvent(EventModel event) => _write((current) async {
        final index = current.indexWhere((e) => e.id == event.id);
        if (index < 0) return;
        // 编辑页会重新构造事件，这里保留其心愿来源。
        final merged =
            event.copyWith(sourceWishId: current[index].sourceWishId);
        await _save([...current]..[index] = merged);
        if (merged.reminderEnabled) {
          await _notifications.scheduleReminder(merged);
        } else {
          await _notifications.cancelReminder(merged);
        }
      });

  Future<void> deleteEvent(String id) => _write((current) async {
        final removed = current.where((e) => e.id == id).toList();
        if (removed.isEmpty) return;
        await _save(current.where((e) => e.id != id).toList());
        for (final event in removed) {
          await _notifications.cancelReminder(event);
        }
      });

  /// 将已完成的心愿转为纪念日。同一心愿已转化过时返回原有事件，不重复创建。
  ///
  /// 日期依次取 [date]、心愿完成时间、今天。
  Future<({EventModel event, bool created})> addEventFromWish(
    WishModel wish, {
    DateTime? date,
  }) {
    if (wish.status != WishStatus.completed) {
      throw ArgumentError.value(wish.status, 'wish.status', '心愿尚未完成');
    }
    return _write((current) async {
      for (final event in current) {
        if (event.sourceWishId == wish.id) {
          return (event: event, created: false);
        }
      }
      final day = date ?? wish.completedAt ?? DateTime.now();
      final event = EventModel(
        id: const Uuid().v4(),
        name: wish.title,
        date: DateTime(day.year, day.month, day.day),
        sourceWishId: wish.id,
      );
      await _save([...current, event]);
      return (event: event, created: true);
    });
  }

  Future<R> _write<R>(Future<R> Function(List<EventModel> current) write) =>
      runWrite(load: _repo.loadEvents, write: write);

  Future<void> _save(List<EventModel> events) async {
    await _repo.saveEvents(events);
    state = AsyncData(events);
  }
}
