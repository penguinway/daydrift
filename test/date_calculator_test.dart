import 'package:flutter_test/flutter_test.dart';
import 'package:love_time/models/event_model.dart';
import 'package:love_time/services/notification_service.dart';
import 'package:love_time/utils/date_calculator.dart';

void main() {
  group('breakdown', () {
    test('月末跨 2 月不出现负天数', () {
      final from = DateTime(2026, 1, 31);
      expect(
        DateCalculator.breakdown(from, now: DateTime(2026, 2, 28)),
        (years: 0, months: 1, days: 0),
      );
      expect(
        DateCalculator.breakdown(from, now: DateTime(2026, 3, 1)),
        (years: 0, months: 1, days: 1),
      );
      expect(
        DateCalculator.breakdown(from, now: DateTime(2026, 3, 2)),
        (years: 0, months: 1, days: 2),
      );
    });

    test('四年内任意起止日期各项均不为负', () {
      for (var i = 0; i < 1461; i += 3) {
        final from = DateTime(2024, 1, 1 + i);
        for (var j = i; j < 1461; j += 5) {
          final to = DateTime(2024, 1, 1 + j);
          final bd = DateCalculator.breakdown(from, now: to);
          expect(bd.years, greaterThanOrEqualTo(0));
          expect(bd.months, inInclusiveRange(0, 11));
          expect(bd.days, inInclusiveRange(0, 30), reason: '$from → $to');
        }
      }
    });

    test('跨年借位与同一天', () {
      expect(
        DateCalculator.breakdown(DateTime(2024, 12, 20), now: DateTime(2026, 1, 5)),
        (years: 1, months: 0, days: 16),
      );
      expect(
        DateCalculator.breakdown(
          DateTime(2026, 5, 20, 23, 59),
          now: DateTime(2026, 5, 20, 0, 1),
        ),
        (years: 0, months: 0, days: 0),
      );
    });

    test('未来日期返回剩余年月日', () {
      expect(
        DateCalculator.breakdown(DateTime(2027, 3, 5), now: DateTime(2026, 1, 1)),
        (years: 1, months: 2, days: 4),
      );
    });
  });

  test('正数日与倒数日按日历日计算，忽略时分', () {
    final now = DateTime(2026, 3, 1, 0, 1);
    expect(DateCalculator.totalDays(DateTime(2026, 2, 28, 23, 59), now: now), 1);
    expect(DateCalculator.totalDays(DateTime(2026, 3, 11), now: now), -10);
    expect(DateCalculator.daysUntil(DateTime(2026, 3, 11), now: now), 10);
    expect(DateCalculator.daysUntil(DateTime(2026, 2, 1), now: now), 0);
  });

  group('nextMilestone', () {
    Milestone next(DateTime date, DateTime now) =>
        DateCalculator.nextMilestone(date, now: now);

    test('百日', () {
      final start = DateTime(2026, 1, 1);
      final first = next(start, start);
      expect(first.label, '100 天');
      expect(first.daysRemaining, 100);
      expect(first.progress, 0);

      final hundredth = next(start, DateTime(2026, 4, 11));
      expect(hundredth.value, 100);
      expect(hundredth.daysRemaining, 0);
      expect(hundredth.progress, 1);

      final second = next(start, DateTime(2026, 4, 12));
      expect(second.value, 200);
      expect(second.progress, closeTo(0.01, 1e-9));
    });

    test('周年早于下一个百日时取周年', () {
      final result = next(DateTime(2025, 1, 1), DateTime(2025, 12, 1));
      expect(result.type, MilestoneType.anniversary);
      expect(result.label, '1 周年');
      expect(result.date, DateTime.utc(2026, 1, 1));
      expect(result.daysRemaining, 31);
      // 上一个里程碑是第 300 天，距周年 65 天，已过 34 天。
      expect(result.progress, closeTo(34 / 65, 1e-9));
    });

    test('2 月 29 日平年周年为 2 月 28 日', () {
      final result = next(DateTime(2024, 2, 29), DateTime(2025, 2, 28));
      expect(result.type, MilestoneType.anniversary);
      expect(result.daysRemaining, 0);
      expect(
        DateCalculator.anniversaryInYear(DateTime(2024, 2, 29), 2028),
        DateTime.utc(2028, 2, 29),
      );
    });

    test('未来日期的里程碑是当天', () {
      final result = next(DateTime(2026, 6, 1), DateTime(2026, 5, 30));
      expect(result.type, MilestoneType.startDay);
      expect(result.daysRemaining, 2);
    });
  });

  group('planReminders', () {
    EventModel event(
      DateTime date, {
      int daysBefore = 0,
      int hour = 8,
      String id = 'event-1',
    }) =>
        EventModel(
          id: id,
          name: '纪念日',
          date: date,
          reminderEnabled: true,
          reminderDaysBefore: daysBefore,
          reminderHour: hour,
          reminderMinute: 30,
        );

    test('当天提醒到点前重排不跳到明年，到点后排到明年', () {
      final e = event(DateTime(2024, 5, 20));
      final before = NotificationService.planReminders(
          e, DateTime(2026, 5, 20, 8, 29)).single;
      expect(before.dateTime, DateTime(2026, 5, 20, 8, 30));
      expect(before.body, '已经 730 天了');

      final after = NotificationService.planReminders(
          e, DateTime(2026, 5, 20, 8, 30)).single;
      expect(after.dateTime, DateTime(2027, 5, 20, 8, 30));
      expect(after.body, '已经 1095 天了');
    });

    test('通知天数与排程时刻无关', () {
      final plan = NotificationService.planReminders(
        event(DateTime(2024, 5, 20)),
        DateTime(2026, 1, 3, 22, 15),
      ).single;
      expect(plan.body, '已经 730 天了');
    });

    test('2 月 29 日平年按 2 月 28 日提醒，闰年按 2 月 29 日', () {
      final e = event(DateTime(2024, 2, 29));
      DateTime at(DateTime now) =>
          NotificationService.planReminders(e, now).single.dateTime;
      expect(at(DateTime(2026, 1, 1)), DateTime(2026, 2, 28, 8, 30));
      expect(at(DateTime(2028, 1, 1)), DateTime(2028, 2, 29, 8, 30));
    });

    test('提前提醒可跨年，且与当天提醒各自取下一次', () {
      final e = event(DateTime(2024, 1, 2), daysBefore: 7);
      final early = NotificationService.planReminders(e, DateTime(2026, 12, 20));
      expect(early[0].dateTime, DateTime(2027, 1, 2, 8, 30));
      expect(early[1].dateTime, DateTime(2026, 12, 26, 8, 30));

      final late = NotificationService.planReminders(e, DateTime(2026, 12, 30));
      expect(late[0].dateTime, DateTime(2027, 1, 2, 8, 30));
      expect(late[1].dateTime, DateTime(2027, 12, 26, 8, 30));
    });

    test('未来事件在发生前不提醒周年', () {
      final plan = NotificationService.planReminders(
        event(DateTime(2028, 6, 1)),
        DateTime(2026, 1, 1),
      ).single;
      expect(plan.dateTime, DateTime(2028, 6, 1, 8, 30));
    });

    test('通知 ID 稳定、在 32 位范围内且互不碰撞', () {
      expect(event(DateTime(2024), id: 'a').notificationId,
          event(DateTime(2025), id: 'a').notificationId);
      final ids = <int>{};
      for (var i = 0; i < 1000; i++) {
        final e = event(DateTime(2024), id: 'event-$i');
        ids.addAll([e.notificationId, e.advanceNotificationId]);
      }
      expect(ids, hasLength(2000));
      expect(ids, everyElement(inInclusiveRange(0, 0x7fffffff)));
    });
  });
}
