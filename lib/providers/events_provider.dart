import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';
import '../models/event_model.dart';
import '../models/wish_model.dart';
import '../repositories/events_repository.dart';
import '../repositories/shared_sync_repository.dart';
import '../services/notification_service.dart';
import 'shared_sync_provider.dart';

final eventsRepositoryProvider = Provider((_) => EventsRepository());

final eventsProvider = AsyncNotifierProvider<EventsNotifier, List<EventModel>>(
  EventsNotifier.new,
);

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

/// 由心愿转化的纪念日 ID，同一心愿在两台手机上得到同一个 ID。
String wishEventId(String wishId) =>
    const Uuid().v5(Namespace.url.value, 'daydrift:wish-event:$wishId');

/// 同一心愿转化出多个纪念日时（例如配对前双方各自转化过），只保留 ID 最小的一个，
/// 两台手机得出相同的结果。被去掉的开了提醒而保留的没开时，把提醒设置挪过去。
({List<EventModel> kept, List<EventModel> dropped}) dedupeWishEvents(
  List<EventModel> events,
) {
  final winners = <String, EventModel>{};
  for (final event in events) {
    final wish = event.sourceWishId;
    if (wish == null) continue;
    final winner = winners[wish];
    if (winner == null || event.id.compareTo(winner.id) < 0) {
      winners[wish] = event;
    }
  }
  final dropped = [
    for (final e in events)
      if (e.sourceWishId case final wish?)
        if (winners[wish]!.id != e.id) e,
  ];
  if (dropped.isEmpty) return (kept: events, dropped: const []);
  for (final loser in dropped) {
    final wish = loser.sourceWishId!;
    final winner = winners[wish]!;
    if (loser.reminderEnabled && !winner.reminderEnabled) {
      winners[wish] = winner.withReminderFrom(loser);
    }
  }
  return (
    kept: [
      for (final e in events)
        if (e.sourceWishId == null)
          e
        else if (winners[e.sourceWishId]!.id == e.id)
          winners[e.sourceWishId]!,
    ],
    dropped: dropped,
  );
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
    _share(eventChange(event));
    await _notifications.scheduleReminder(event);
  });

  Future<void> updateEvent(EventModel event) => _write((current) async {
    final index = current.indexWhere((e) => e.id == event.id);
    if (index < 0) return;
    // 编辑页会重新构造事件，这里保留其心愿来源。
    final merged = event.copyWith(sourceWishId: current[index].sourceWishId);
    await _save([...current]..[index] = merged);
    // 只改了提醒时不必同步。
    final shared = eventChange(merged);
    if (jsonEncode(shared.data) !=
        jsonEncode(eventChange(current[index]).data)) {
      _share(shared);
    }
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
    _share(SharedChange(SharedKind.event, id, null));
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
        // 由心愿 ID 推出固定的 ID，双方各自转化同一心愿时在服务端合为一条。
        id: wishEventId(wish.id),
        name: wish.title,
        date: DateTime(day.year, day.month, day.day),
        sourceWishId: wish.id,
      );
      await _save([...current, event]);
      _share(eventChange(event));
      return (event: event, created: true);
    });
  }

  /// 应用对方经服务端同步来的变更，值为 null 表示删除。不会再回传服务端。
  ///
  /// 本机已有的纪念日沿用本机的提醒设置；对方新增的默认不提醒。
  Future<void> applyRemote(Map<String, EventModel?> changes) =>
      _write((current) async {
        final previous = {for (final e in current) e.id: e};
        final incoming = {
          for (final MapEntry(:key, :value) in changes.entries)
            key: switch ((value, previous[key])) {
              (final remote?, final local?) => remote.withReminderFrom(local),
              (final remote, _) => remote,
            },
        };
        final (:kept, :dropped) = dedupeWishEvents([
          for (final e in current)
            if (!incoming.containsKey(e.id)) e else ?incoming[e.id],
          for (final MapEntry(:key, :value) in incoming.entries)
            if (value != null && !previous.containsKey(key)) value,
        ]);
        await _save(kept);
        // 两台手机按同一规则去重，各自上报删除也不会冲突。
        for (final event in dropped) {
          _share(SharedChange(SharedKind.event, event.id, null));
        }
        final keptById = {for (final e in kept) e.id: e};
        final affected = {
          ...incoming.keys,
          for (final event in dropped) ...[
            event.id,
            kept.firstWhere((e) => e.sourceWishId == event.sourceWishId).id,
          ],
        };
        for (final id in affected) {
          final now = keptById[id];
          final old = previous[id];
          if (now != null && now.reminderEnabled) {
            await _notifications.scheduleReminder(now);
          } else if (now != null || old != null) {
            await _notifications.cancelReminder(now ?? old!);
          }
        }
      });

  void _share(SharedChange change) => unawaited(
    ref
        .read(sharedSyncProvider.notifier)
        .record(change.kind, change.id, change.data),
  );

  Future<R> _write<R>(Future<R> Function(List<EventModel> current) write) =>
      runWrite(load: _repo.loadEvents, write: write);

  Future<void> _save(List<EventModel> events) async {
    await _repo.saveEvents(events);
    state = AsyncData(events);
  }
}
