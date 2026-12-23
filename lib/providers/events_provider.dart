import 'dart:convert';

import 'package:flutter/material.dart' show DateUtils;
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

  /// 正在执行的写操作在开始排队时的配对归属，只在 [runWrite] 的 write 中有效。
  /// 轮到执行时配对可能已经变了，不能到那时再取。
  late SyncOrigin origin;

  /// [load] 失败时直接抛错，不会执行 [write]，因此读失败不会覆盖原数据。
  Future<R> runWrite<R>({
    required Future<List<T>> Function() load,
    required Future<R> Function(List<T> current) write,
  }) {
    final queued = ref.read(sharedSyncProvider.notifier).currentOrigin();
    final result = _lastWrite.then((_) async {
      try {
        // 等首次加载结束，避免其结果稍后盖掉本次写入的状态。
        await future;
      } catch (_) {
        // 加载失败由下面的 load 重试并决定能否写入。
      }
      final current = await load();
      origin = queued;
      return write(current);
    });
    _lastWrite = result.then((_) {}, onError: (_) {});
    return result;
  }
}

/// 编辑保存时某个字段的取值。[edited] 与用户看到的原值 [opened] 相同说明没有改，
/// 沿用最新值 [latest]，它可能刚由对方改过。
T mergeEdited<T>(
  T edited,
  T opened,
  T latest, [
  bool Function(T a, T b)? same,
]) {
  final equal = same ?? (T a, T b) => a == b;
  return equal(edited, opened) || equal(edited, latest) ? latest : edited;
}

/// 编辑页会去掉首尾空白，并把空内容存为 null，这些不算修改。
bool sameText(String? a, String? b) => (a ?? '').trim() == (b ?? '').trim();

/// 由心愿转化的纪念日 ID，同一心愿在两台手机上得到同一个 ID。
String wishEventId(String wishId) =>
    const Uuid().v5(Namespace.url.value, 'daydrift:wish-event:$wishId');

/// 同一心愿转化出多个纪念日时（例如配对前双方各自转化过），只保留 ID 最小的一个，
/// 两台手机得出相同的结果。被去掉的开了提醒而保留的没开时，把提醒设置挪过去。
///
/// 该保留的那个不满足 [confirmed] 时，同一心愿的纪念日暂时都留着，并将它列入
/// unconfirmed。
({
  List<EventModel> kept,
  List<EventModel> dropped,
  List<EventModel> unconfirmed,
})
dedupeWishEvents(
  List<EventModel> events, {
  bool Function(String id)? confirmed,
}) {
  final winners = <String, EventModel>{};
  for (final event in events) {
    final wish = event.sourceWishId;
    if (wish == null) continue;
    final winner = winners[wish];
    if (winner == null || event.id.compareTo(winner.id) < 0) {
      winners[wish] = event;
    }
  }
  final unconfirmed = [
    if (confirmed != null)
      for (final MapEntry(key: wish, value: winner) in winners.entries)
        if (!confirmed(winner.id) &&
            events.any((e) => e.sourceWishId == wish && e.id != winner.id))
          winner,
  ];
  for (final e in unconfirmed) {
    winners.remove(e.sourceWishId);
  }
  final dropped = [
    for (final e in events)
      if (winners[e.sourceWishId] case final winner?)
        if (winner.id != e.id) e,
  ];
  if (dropped.isEmpty) {
    return (kept: events, dropped: const [], unconfirmed: unconfirmed);
  }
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
        if (winners[e.sourceWishId] case final winner?) ...[
          if (winner.id == e.id) winner,
        ] else
          e,
    ],
    dropped: dropped,
    unconfirmed: unconfirmed,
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

  /// 等已排队的写操作结束后读取，结果包含它们的修改。
  Future<List<EventModel>> loadSettled() => _write((current) async => current);

  Future<void> addEvent(EventModel event) => _write((current) async {
    await _commit([...current, event], [eventChange(event)]);
    await _notifications.scheduleReminder(event);
  });

  /// 纪念日已不存在（被对方删除）时返回 false，不会恢复它。
  ///
  /// [from] 为用户修改时看到的原内容。只应用与它不同的部分，期间由对方改过的其他
  /// 内容保持不变。
  Future<bool> updateEvent(
    EventModel event, {
    required EventModel from,
  }) => _write((current) async {
    final index = current.indexWhere((e) => e.id == event.id);
    if (index < 0) return false;
    final latest = current[index];
    final edited = latest.copyWith(
      name: mergeEdited(event.name, from.name, latest.name, sameText),
      date: mergeEdited(
        event.date,
        from.date,
        latest.date,
        DateUtils.isSameDay,
      ),
    );
    // 提醒没改过时同样沿用最新的，去重时可能刚把另一条的提醒挪过来。
    final merged = _sameReminder(event, from)
        ? edited
        : edited.withReminderFrom(event);
    // 共享内容没有变化时不必同步，也不影响已有的待发内容。
    final shared = eventChange(merged);
    await _commit([...current]..[index] = merged, [
      if (jsonEncode(shared.data) != jsonEncode(eventChange(latest).data))
        shared,
    ]);
    if (merged.reminderEnabled) {
      await _notifications.scheduleReminder(merged);
    } else {
      await _notifications.cancelReminder(merged);
    }
    return true;
  });

  static bool _sameReminder(EventModel a, EventModel b) =>
      a.reminderEnabled == b.reminderEnabled &&
      a.reminderDaysBefore == b.reminderDaysBefore &&
      a.reminderHour == b.reminderHour &&
      a.reminderMinute == b.reminderMinute;

  Future<void> deleteEvent(String id) => _write((current) async {
    final removed = current.where((e) => e.id == id).toList();
    if (removed.isEmpty) return;
    await _commit(current.where((e) => e.id != id).toList(), [
      SharedChange(SharedKind.event, id, null),
    ]);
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
      await _commit([...current, event], [eventChange(event)]);
      return (event: event, created: true);
    });
  }

  /// 应用对方经服务端同步来的变更，值为 null 表示删除。不会再回传服务端。
  ///
  /// 本机已有的纪念日沿用本机的提醒设置；对方新增的默认不提醒。
  /// [keep] 在写入前逐条判断是否仍应采用，排队期间本机改过的条目不能被盖掉；
  /// 配对已变化（[valid] 为 false）时放弃写入。
  ///
  /// 同一心愿的重复纪念日，要等保留的那个确实在服务端（[confirmed]）才去掉其余的，
  /// 否则保留的其实不在服务端时，对方会失去这条纪念日。还不能确定的交给
  /// [onUnconfirmed] 核对。
  Future<void> applyRemote(
    Map<String, EventModel?> changes, {
    required bool Function() valid,
    required bool Function(String id) keep,
    required bool Function(String id) confirmed,
    void Function(EventModel event)? onUnconfirmed,
  }) => _write((current) async {
    final previous = {for (final e in current) e.id: e};
    final incoming = <String, EventModel?>{};
    for (final MapEntry(:key, :value) in changes.entries) {
      if (!keep(key)) continue;
      final local = previous[key];
      final next = local == null ? value : value?.withReminderFrom(local);
      if (jsonEncode(next?.toJson()) != jsonEncode(local?.toJson())) {
        incoming[key] = next;
      }
    }
    final (kept: unique, :dropped, :unconfirmed) = dedupeWishEvents([
      for (final e in current)
        if (!incoming.containsKey(e.id)) e else ?incoming[e.id],
      for (final MapEntry(:key, :value) in incoming.entries)
        if (value != null && !previous.containsKey(key)) value,
    ], confirmed: confirmed);
    void report() {
      if (valid()) unconfirmed.forEach(onUnconfirmed ?? (_) {});
    }

    if (incoming.isEmpty && dropped.isEmpty) return report();
    // 对方去重时删掉了本机开着提醒的那条，把提醒挪给同一心愿保留下来的纪念日。
    final reminders = <String, EventModel>{};
    for (final e in current) {
      final wish = e.sourceWishId;
      if (wish != null &&
          e.reminderEnabled &&
          incoming.containsKey(e.id) &&
          incoming[e.id] == null) {
        reminders[wish] = e;
      }
    }
    final kept = [
      for (final e in unique)
        if (reminders[e.sourceWishId] case final removed?
            when !e.reminderEnabled)
          e.withReminderFrom(removed)
        else
          e,
    ];
    // 两台手机按同一规则去重，各自上报删除也不会冲突。
    final saved = await _commit(kept, [
      for (final e in dropped) SharedChange(SharedKind.event, e.id, null),
    ], valid: valid);
    if (!saved) return;
    report();
    final keptById = {for (final e in kept) e.id: e};
    final merged = {
      ...reminders.keys,
      for (final e in dropped) e.sourceWishId!,
    };
    final affected = {
      ...incoming.keys,
      for (final e in dropped) e.id,
      for (final e in kept)
        if (merged.contains(e.sourceWishId)) e.id,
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

  /// 保存列表，并把本机的修改记入待发队列。[valid] 变为 false 时放弃并返回 false。
  Future<bool> _commit(
    List<EventModel> events,
    List<SharedChange> changes, {
    bool Function()? valid,
  }) => ref
      .read(sharedSyncProvider.notifier)
      .write(origin, changes, () => _save(events), valid: valid);

  Future<R> _write<R>(Future<R> Function(List<EventModel> current) write) =>
      runWrite(load: _repo.loadEvents, write: write);

  Future<void> _save(List<EventModel> events) async {
    await _repo.saveEvents(events);
    state = AsyncData(events);
  }
}
