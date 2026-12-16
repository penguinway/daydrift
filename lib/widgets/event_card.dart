import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../core/theme/soft_island_theme.dart';
import '../models/event_model.dart';
import '../utils/date_calculator.dart';

enum _EventAction { edit, delete }

/// 纪念日卡片。[hero] 为主纪念日的大画框，其余为紧凑行。
class EventCard extends StatelessWidget {
  const EventCard({
    super.key,
    required this.event,
    required this.today,
    required this.onEdit,
    required this.onDelete,
    this.hero = false,
  });

  final EventModel event;
  final DateTime today;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final bool hero;

  int get _days => DateCalculator.totalDays(event.date, now: today);

  String get _dateText {
    const weekdays = ['一', '二', '三', '四', '五', '六', '日'];
    return '${DateFormat('yyyy年M月d日').format(event.date)} '
        '周${weekdays[event.date.weekday - 1]}';
  }

  @override
  Widget build(BuildContext context) =>
      hero ? _buildHero(context) : _buildCompact(context);

  Widget _buildHero(BuildContext context) {
    final t = SoftIsland.of(context);
    final days = _days;
    return IslandCard(
      radius: 36,
      padding: const EdgeInsets.all(10),
      onTap: onEdit,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(27),
            child: CustomPaint(
              painter: _IslandScenery(t),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(22, 14, 10, 24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            event.name,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 20,
                                height: 1.35,
                                fontWeight: FontWeight.w600,
                                color: t.ink),
                          ),
                        ),
                        _menu(t),
                      ],
                    ),
                    const SizedBox(height: 56),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: days == 0
                          ? Text('就是今天',
                              style: numeralStyle(
                                  size: 60,
                                  color: t.ink,
                                  weight: FontWeight.w700))
                          : Row(
                              crossAxisAlignment: CrossAxisAlignment.baseline,
                              textBaseline: TextBaseline.alphabetic,
                              children: [
                                if (days < 0)
                                  Text('还有 ',
                                      style: TextStyle(
                                          fontSize: 18, color: t.ink)),
                                Text('${days.abs()}',
                                    style: numeralStyle(
                                        size: 96,
                                        color: t.ink,
                                        weight: FontWeight.w700,
                                        letterSpacing: -3)),
                                const SizedBox(width: 8),
                                Text('天',
                                    style: TextStyle(
                                        fontSize: 20, color: t.ink)),
                              ],
                            ),
                    ),
                    const SizedBox(height: 8),
                    Text(_dateText,
                        style: TextStyle(fontSize: 14, color: t.ink)),
                    if (days.abs() >= 31) ...[
                      const SizedBox(height: 2),
                      Text(_breakdownText,
                          style: TextStyle(fontSize: 13, color: t.inkSoft)),
                    ],
                  ],
                ),
              ),
            ),
          ),
          if (days >= 0)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 16, 14, 10),
              child: _milestone(t),
            ),
        ],
      ),
    );
  }

  Widget _milestone(SoftIsland t) {
    final next = DateCalculator.nextMilestone(event.date, now: today);
    final reached = next.daysRemaining == 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text.rich(
          TextSpan(children: [
            TextSpan(text: reached ? '今天正好 ' : '距离 '),
            TextSpan(
                text: next.label,
                style: TextStyle(color: t.berry, fontWeight: FontWeight.w600)),
            if (!reached) TextSpan(text: ' 还有 ${next.daysRemaining} 天'),
          ]),
          style: TextStyle(
            fontSize: 14,
            color: t.ink,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(height: 10),
        ClipRRect(
          borderRadius: BorderRadius.circular(2),
          child: LinearProgressIndicator(
            value: next.progress,
            minHeight: 3,
            color: t.berry,
            backgroundColor: t.well,
            semanticsLabel: '下一里程碑进度',
          ),
        ),
      ],
    );
  }

  String get _breakdownText {
    final bd = DateCalculator.breakdown(event.date, now: today);
    return [
      if (bd.years > 0) '${bd.years} 年',
      if (bd.months > 0) '${bd.months} 个月',
      if (bd.days > 0) '${bd.days} 天',
    ].join(' ');
  }

  Widget _buildCompact(BuildContext context) {
    final t = SoftIsland.of(context);
    final days = _days;
    final accent = days < 0 ? t.jade : t.berry;
    final next = DateCalculator.nextMilestone(event.date, now: today);
    return IslandCard(
      radius: 26,
      padding: const EdgeInsets.fromLTRB(20, 14, 6, 14),
      onTap: onEdit,
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(event.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: t.ink)),
                const SizedBox(height: 4),
                Text(
                  days < 0
                      ? _dateText
                      : next.daysRemaining == 0
                          ? '今天正好 ${next.label}'
                          : '距离 ${next.label} 还有 ${next.daysRemaining} 天',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, color: t.inkSoft),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          if (days == 0)
            Text('今天',
                style: TextStyle(
                    fontSize: 20, fontWeight: FontWeight.w700, color: accent))
          else
            Text.rich(
              TextSpan(children: [
                if (days < 0) const TextSpan(text: '还有 '),
                TextSpan(
                    text: '${days.abs()}',
                    style: numeralStyle(
                        size: 28, color: accent, weight: FontWeight.w700)),
                const TextSpan(text: ' 天'),
              ]),
              style: TextStyle(fontSize: 13, color: t.inkSoft),
            ),
          _menu(t),
        ],
      ),
    );
  }

  Widget _menu(SoftIsland t) => PopupMenuButton<_EventAction>(
        tooltip: '更多操作',
        icon: Icon(Icons.more_horiz_rounded, color: t.inkSoft),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        onSelected: (action) => switch (action) {
          _EventAction.edit => onEdit(),
          _EventAction.delete => onDelete(),
        },
        itemBuilder: (_) => [
          const PopupMenuItem(value: _EventAction.edit, child: Text('编辑')),
          PopupMenuItem(
            value: _EventAction.delete,
            child: Text('删除', style: TextStyle(color: t.danger)),
          ),
        ],
      );
}

/// 画框内的浮屿风景：日间晨雾远山，夜间月光海面，颜色全部取自 Token。
class _IslandScenery extends CustomPainter {
  const _IslandScenery(this.t);

  final SoftIsland t;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    Color on(Color color, double alpha) =>
        Color.alphaBlend(color.withValues(alpha: alpha), t.islandSolid);

    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [on(t.berry, 0.24), on(t.berry, 0.08), on(t.jade, 0.14)],
          stops: const [0, 0.55, 1],
        ).createShader(rect),
    );

    final orb = Offset(size.width * 0.76, size.height * 0.36);
    canvas.drawCircle(
        orb, 62, Paint()..color = t.berry.withValues(alpha: 0.10));
    canvas.drawCircle(
        orb, 38, Paint()..color = t.berry.withValues(alpha: 0.34));

    void ridge(double base, double rise, double phase, double alpha) {
      final path = Path()
        ..moveTo(0, size.height)
        ..lineTo(0, size.height * base)
        ..cubicTo(
          size.width * (0.22 + phase), size.height * (base - rise),
          size.width * (0.44 + phase), size.height * (base + rise * 0.7),
          size.width, size.height * (base - rise * 0.55),
        )
        ..lineTo(size.width, size.height)
        ..close();
      canvas.drawPath(path, Paint()..color = t.jade.withValues(alpha: alpha));
    }

    ridge(0.66, 0.16, 0.10, 0.10);
    ridge(0.80, 0.12, 0.28, 0.12);
  }

  @override
  bool shouldRepaint(_IslandScenery old) => old.t != t;
}
