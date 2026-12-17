import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:timezone/data/latest_all.dart' as tz_data;
import '../models/event_model.dart';
import '../utils/date_calculator.dart';

/// 一条待排程的提醒，[dateTime] 为本地时间。
class ReminderPlan {
  final int id;
  final DateTime dateTime;
  final String title;
  final String body;

  const ReminderPlan({
    required this.id,
    required this.dateTime,
    required this.title,
    required this.body,
  });
}

class NotificationService {
  static final NotificationService _instance = NotificationService._();
  factory NotificationService() => _instance;
  NotificationService._();

  final _plugin = FlutterLocalNotificationsPlugin();

  Future<void> init() async {
    tz_data.initializeTimeZones();

    const android = AndroidInitializationSettings('@mipmap/ic_launcher');
    await _runSafely(
      '初始化',
      () async {
        await _plugin.initialize(const InitializationSettings(android: android));
      },
    );
  }

  Future<void> requestPermission() async {
    await _runSafely('请求通知权限', () async {
      await _plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>()?.requestNotificationsPermission();
    });
  }

  /// 计算事件接下来的提醒：当天与提前提醒各自取首个晚于 [now] 的触发时刻。
  ///
  /// 比较的是含时分的完整触发时刻，因此当天提醒尚未到点时不会跳到明年。
  static List<ReminderPlan> planReminders(EventModel event, DateTime now) {
    if (!event.reminderEnabled) return const [];

    final (dayOfTime, anniversary) = _nextTrigger(event, 0, now);
    final days = DateCalculator.daysBetween(event.date, anniversary);
    final plans = [
      ReminderPlan(
        id: event.notificationId,
        dateTime: dayOfTime,
        title: '🎉 今天是「${event.name}」纪念日！',
        body: days == 0 ? '从今天开始记录' : '已经 $days 天了',
      ),
    ];

    if (event.reminderDaysBefore > 0) {
      final (advanceTime, _) =
          _nextTrigger(event, event.reminderDaysBefore, now);
      plans.add(ReminderPlan(
        id: event.advanceNotificationId,
        dateTime: advanceTime,
        title: '📅 「${event.name}」纪念日还有 ${event.reminderDaysBefore} 天',
        body: '记得准备一下哦',
      ));
    }
    return plans;
  }

  static (DateTime, DateTime) _nextTrigger(
    EventModel event,
    int daysBefore,
    DateTime now,
  ) {
    // 未来的事件从其发生当年算起，不在发生前提醒「周年」。
    var year = max(now.year, event.date.year);
    while (true) {
      final anniversary = DateCalculator.anniversaryInYear(event.date, year);
      final trigger = _triggerTime(event, anniversary, daysBefore);
      if (trigger.isAfter(now)) return (trigger, anniversary);
      year++;
    }
  }

  /// 用日历天数回退而非 Duration，跨夏令时仍保持设定的时分。
  static DateTime _triggerTime(
    EventModel event,
    DateTime anniversary,
    int daysBefore,
  ) =>
      DateTime(
        anniversary.year,
        anniversary.month,
        anniversary.day - daysBefore,
        event.reminderHour,
        event.reminderMinute,
      );

  Future<void> scheduleReminder(EventModel event) async {
    if (!event.reminderEnabled) return;
    await _runSafely('设置提醒', () async {
      await _cancelReminder(event);
      for (final plan in planReminders(event, DateTime.now())) {
        await _schedule(plan);
      }
    });
  }

  Future<void> cancelReminder(EventModel event) async {
    await _runSafely('取消提醒', () => _cancelReminder(event));
  }

  Future<void> _cancelReminder(EventModel event) async {
    await _plugin.cancel(event.notificationId);
    await _plugin.cancel(event.advanceNotificationId);
  }

  /// 按 [events] 重排全部提醒。
  ///
  /// 只取消不再需要的待触发提醒（含旧版通知 ID），不用 cancelAll，以免清掉
  /// 通知栏里已送达的提醒。非精确闹钟可能晚于设定时刻送达，今天已到点但仍在
  /// 待触发列表中的提醒保持原样，留待下次启动再排到明年。
  Future<void> rescheduleAll(List<EventModel> events, {DateTime? now}) async {
    final current = now ?? DateTime.now();
    var pending = <int>{};
    try {
      pending = {
        for (final request in await _plugin.pendingNotificationRequests())
          request.id,
      };
    } catch (error) {
      debugPrint('读取待触发通知失败: $error');
      await _runSafely('重排提醒', _plugin.cancelAll);
    }

    final plans = [for (final event in events) ...planReminders(event, current)];
    final dueToday = {
      for (final event in events) ..._dueTodayIds(event, current),
    };

    for (final id in pending.difference({for (final plan in plans) plan.id})) {
      await _runSafely('取消提醒', () => _plugin.cancel(id));
    }
    for (final plan in plans) {
      if (pending.contains(plan.id) && dueToday.contains(plan.id)) continue;
      // 同 ID 的排程会直接覆盖旧排程，无需先取消。
      await _runSafely('设置提醒', () => _schedule(plan));
    }
  }

  /// 触发时刻在今天且已过的提醒 ID。
  static Set<int> _dueTodayIds(EventModel event, DateTime now) {
    bool isDue(int daysBefore) {
      // 提前提醒可能落在周年日的前一年，因此也检查次年。
      for (var year = max(now.year, event.date.year);
          year <= now.year + 1;
          year++) {
        final trigger = _triggerTime(
          event,
          DateCalculator.anniversaryInYear(event.date, year),
          daysBefore,
        );
        if (!trigger.isAfter(now) &&
            DateCalculator.daysBetween(trigger, now) == 0) {
          return true;
        }
      }
      return false;
    }

    return {
      if (isDue(0)) event.notificationId,
      if (event.reminderDaysBefore > 0 && isDue(event.reminderDaysBefore))
        event.advanceNotificationId,
    };
  }

  /// 回家护航通知。同一时间只关注一次行程，新的进展覆盖旧的。
  Future<void> showTripAlert(String title, String body) => _runSafely(
        '发送护航提醒',
        () => _plugin.show(
          _tripAlertId,
          title,
          body,
          const NotificationDetails(
            android: AndroidNotificationDetails(
              'trip_guard',
              '回家护航',
              channelDescription: 'TA 的行程进展：出发、到达、超时与失联',
              importance: Importance.high,
              priority: Priority.high,
            ),
          ),
        ),
      );

  /// 纪念日通知 ID 均为非负数，负数不会与其冲突。
  static const _tripAlertId = -0x7DA7;

  Future<void> _schedule(ReminderPlan plan) async {
    await _plugin.zonedSchedule(
      plan.id,
      plan.title,
      plan.body,
      tz.TZDateTime.from(plan.dateTime, tz.local),
      const NotificationDetails(
        android: AndroidNotificationDetails(
          'anniversary_reminder',
          '纪念日提醒',
          channelDescription: '纪念日到期提醒通知',
          importance: Importance.high,
          priority: Priority.high,
        ),
      ),
      androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
      uiLocalNotificationDateInterpretation: UILocalNotificationDateInterpretation.absoluteTime,
    );
  }

  Future<void> _runSafely(
    String action,
    Future<void> Function() operation,
  ) async {
    try {
      await operation();
    } catch (error, stackTrace) {
      debugPrint('通知$action失败: $error');
      debugPrintStack(stackTrace: stackTrace);
    }
  }
}
