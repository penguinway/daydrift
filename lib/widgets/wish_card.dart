import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../core/theme/soft_island_theme.dart';
import '../models/wish_model.dart';

enum _WishAction { edit, delete }

extension WishStatusLabel on WishStatus {
  String get label => switch (this) {
        WishStatus.todo => '想做',
        WishStatus.planning => '计划中',
        WishStatus.completed => '已达成',
      };
}

class WishCard extends StatelessWidget {
  const WishCard({
    super.key,
    required this.wish,
    required this.today,
    required this.archived,
    required this.onEdit,
    required this.onAdvance,
    required this.onDelete,
    required this.onArchive,
  });

  final WishModel wish;
  final DateTime today;

  /// 是否已收进纪念日。
  final bool archived;
  final VoidCallback onEdit;

  /// 推进到下一状态；已达成的心愿会重新变为想做。
  final VoidCallback onAdvance;
  final VoidCallback onDelete;
  final VoidCallback onArchive;

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    final done = wish.status == WishStatus.completed;
    final (icon, color, hint) = switch (wish.status) {
      WishStatus.todo => (Icons.star_outline_rounded, t.berry, '标记为计划中'),
      WishStatus.planning => (Icons.timelapse_rounded, t.jade, '标记为已达成'),
      WishStatus.completed => (Icons.check_circle_rounded, t.jade, '重新标记为想做'),
    };
    return IslandCard(
      radius: 26,
      padding: const EdgeInsets.fromLTRB(8, 10, 6, 10),
      onTap: onEdit,
      child: Row(
        children: [
          IconButton(
            tooltip: hint,
            onPressed: onAdvance,
            icon: Icon(icon, color: color, size: 26),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  wish.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: done ? t.inkSoft : t.ink,
                  ),
                ),
                if (wish.description case final text? when text.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(text,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, color: t.inkSoft)),
                ],
                const SizedBox(height: 5),
                Text(_meta, style: TextStyle(fontSize: 12, color: t.inkSoft)),
              ],
            ),
          ),
          if (done)
            archived
                ? Padding(
                    padding: const EdgeInsets.only(left: 8),
                    child: Text('已收进纪念日',
                        style: TextStyle(fontSize: 12, color: t.jade)),
                  )
                : TextButton(onPressed: onArchive, child: const Text('转为纪念日')),
          PopupMenuButton<_WishAction>(
            tooltip: '更多操作',
            icon: Icon(Icons.more_horiz_rounded, color: t.inkSoft),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            onSelected: (action) => switch (action) {
              _WishAction.edit => onEdit(),
              _WishAction.delete => onDelete(),
            },
            itemBuilder: (_) => [
              const PopupMenuItem(value: _WishAction.edit, child: Text('编辑')),
              PopupMenuItem(
                value: _WishAction.delete,
                child: Text('删除', style: TextStyle(color: t.danger)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  String get _meta {
    String format(DateTime date) => DateFormat('yyyy年M月d日').format(date);
    final target = wish.targetDate;
    final completed = wish.completedAt;
    return [
      wish.category,
      if (wish.status == WishStatus.completed)
        completed == null
            ? wish.status.label
            : '${DateFormat('yyyy.M.d').format(completed)} 达成'
      else ...[
        wish.status.label,
        if (target != null)
          DateUtils.dateOnly(target).isBefore(DateUtils.dateOnly(today))
              ? '原定 ${format(target)}'
              : '目标 ${format(target)}',
      ],
    ].join(' · ');
  }
}
