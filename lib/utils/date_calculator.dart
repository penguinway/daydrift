/// 里程碑类型：倒数日当天、整百天、周年。
enum MilestoneType { startDay, hundredDays, anniversary }

/// 下一个里程碑。[date] 为 UTC 零点，仅表示日历日期。
class Milestone {
  final MilestoneType type;

  /// 整百天时为天数，周年时为年数，倒数日当天为 0。
  final int value;
  final DateTime date;

  /// 距今天数，0 表示就是今天。
  final int daysRemaining;

  /// 从上一个里程碑（或起始日）到本里程碑的进度，0.0 ~ 1.0；倒数日恒为 0。
  final double progress;

  const Milestone({
    required this.type,
    required this.value,
    required this.date,
    required this.daysRemaining,
    required this.progress,
  });

  String get label => switch (type) {
        MilestoneType.startDay => '就是这天',
        MilestoneType.hundredDays => '$value 天',
        MilestoneType.anniversary => '$value 周年',
      };
}

/// 日历日期计算。统一换算到 UTC 零点，避免夏令时使一天不足 24 小时而少算。
class DateCalculator {
  /// 取年月日，丢弃时分与时区。
  static DateTime dateOnly(DateTime date) =>
      DateTime.utc(date.year, date.month, date.day);

  /// 两个日历日期相差的天数，[to] 较晚时为正。
  static int daysBetween(DateTime from, DateTime to) =>
      dateOnly(to).difference(dateOnly(from)).inDays;

  /// 正数日：已过去的天数；未来日期为负数。
  static int totalDays(DateTime date, {DateTime? now}) =>
      daysBetween(date, now ?? DateTime.now());

  /// 倒数日：距未来日期的天数；已过去则为 0。
  static int daysUntil(DateTime date, {DateTime? now}) {
    final days = daysBetween(now ?? DateTime.now(), date);
    return days > 0 ? days : 0;
  }

  /// 与今天相差的年月日，各项均不为负；未来日期返回剩余的年月日。
  ///
  /// 目标月没有对应日期时取该月最后一天，如 1 月 31 日满一个月为 2 月 28 日。
  static ({int years, int months, int days}) breakdown(
    DateTime date, {
    DateTime? now,
  }) {
    var from = dateOnly(date);
    var to = dateOnly(now ?? DateTime.now());
    if (from.isAfter(to)) (from, to) = (to, from);

    var months = (to.year - from.year) * 12 + to.month - from.month;
    if (_addMonths(from, months).isAfter(to)) months -= 1;
    final days = to.difference(_addMonths(from, months)).inDays;

    return (years: months ~/ 12, months: months % 12, days: days);
  }

  /// [date] 在 [year] 年的周年日；2 月 29 日在平年取 2 月 28 日。
  static DateTime anniversaryInYear(DateTime date, int year) =>
      _addMonths(dateOnly(date), (year - date.year) * 12);

  /// 下一个整百天或周年（含今天），同日时周年优先；未来日期返回其当天。
  static Milestone nextMilestone(DateTime date, {DateTime? now}) {
    final start = dateOnly(date);
    final today = dateOnly(now ?? DateTime.now());
    final elapsed = today.difference(start).inDays;
    if (elapsed < 0) {
      return Milestone(
        type: MilestoneType.startDay,
        value: 0,
        date: start,
        daysRemaining: -elapsed,
        progress: 0,
      );
    }

    final hundreds = elapsed <= 100 ? 1 : (elapsed + 99) ~/ 100;
    final hundredDate = start.add(Duration(days: hundreds * 100));

    var years = today.year - start.year;
    if (years < 1 || anniversaryInYear(start, start.year + years).isBefore(today)) {
      years += 1;
    }
    final yearDate = anniversaryInYear(start, start.year + years);

    final isYear = !yearDate.isAfter(hundredDate);
    final target = isYear ? yearDate : hundredDate;

    // 序号减一即各自的上一个里程碑，序号为 0 时正好是起始日。
    final prevHundred = start.add(Duration(days: (hundreds - 1) * 100));
    final prevYear = anniversaryInYear(start, start.year + years - 1);
    final previous = prevYear.isAfter(prevHundred) ? prevYear : prevHundred;

    return Milestone(
      type: isYear ? MilestoneType.anniversary : MilestoneType.hundredDays,
      value: isYear ? years : hundreds * 100,
      date: target,
      daysRemaining: target.difference(today).inDays,
      progress: today.difference(previous).inDays /
          target.difference(previous).inDays,
    );
  }

  static DateTime _addMonths(DateTime date, int count) {
    final lastDay = DateTime.utc(date.year, date.month + count + 1, 0).day;
    return DateTime.utc(
      date.year,
      date.month + count,
      date.day < lastDay ? date.day : lastDay,
    );
  }
}
