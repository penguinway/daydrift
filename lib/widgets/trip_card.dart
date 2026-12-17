import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../core/theme/soft_island_theme.dart';
import '../models/presence_models.dart';
import '../providers/presence_provider.dart';
import '../services/location_engine.dart';

/// 与 [now] 同一天时只显示时分。
String formatClock(DateTime time, DateTime now) {
  final local = time.toLocal();
  return DateFormat(
          DateUtils.isSameDay(local, now.toLocal()) ? 'HH:mm' : 'M月d日 HH:mm')
      .format(local);
}

String _minutes(Duration duration) {
  final minutes = duration.inMinutes;
  if (minutes < 60) return '$minutes 分钟';
  final rest = minutes % 60;
  return rest == 0 ? '${minutes ~/ 60} 小时' : '${minutes ~/ 60} 小时 $rest 分钟';
}

String _remaining(int meters) =>
    meters < 100 ? '剩余不到 100 米' : '剩余约 ${formatDistance(meters.toDouble())}';

/// 抽屉内的一条进展：图标、标题、说明与可选操作。
class DrawerCard extends StatelessWidget {
  const DrawerCard({
    super.key,
    required this.icon,
    required this.color,
    required this.title,
    required this.lines,
    this.warning,
    this.actions = const [],
  });

  final IconData icon;
  final Color color;
  final String title;
  final List<String> lines;
  final String? warning;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    Widget line(String text, Color color) => Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(text,
              style: TextStyle(
                fontSize: 13,
                height: 1.4,
                color: color,
                fontFeatures: const [FontFeature.tabularFigures()],
              )),
        );
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: t.well,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 20, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: t.ink)),
                for (final text in lines) line(text, t.ink),
                if (warning case final text?) line(text, t.danger),
                if (actions.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Wrap(spacing: 8, runSpacing: 8, children: actions),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 守护方看到的对方行程。超时与失联都明确说明尚未确认到达。
class PartnerTripCard extends StatelessWidget {
  const PartnerTripCard({
    super.key,
    required this.trip,
    required this.phase,
    required this.updatedAt,
    required this.online,
    required this.now,
  });

  final Trip trip;
  final TripPhase phase;

  /// 对方最近一次更新的时间。
  final DateTime? updatedAt;

  /// 本机是否连着服务器。
  final bool online;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    final place = '「${trip.destination}」';
    final eta = formatClock(trip.etaAt, now);
    final endedAt = trip.endedAt;
    final remaining = switch (trip.remainingMeters) {
      final meters? => _remaining(meters),
      null => '暂时没有剩余距离',
    };
    final late = now.difference(trip.etaAt);
    final (icon, color, title, lines) = switch (phase) {
      TripPhase.ongoing => (
          Icons.directions_walk_rounded,
          t.berry,
          'TA 正在前往$place',
          ['$remaining · 预计 $eta 到达'],
        ),
      TripPhase.overdue => (
          Icons.schedule_rounded,
          t.danger,
          'TA 还没有到$place',
          [
            '预计 $eta 到达，已超过 ${_minutes(late.inMinutes < 1 ? const Duration(minutes: 1) : late)}',
            '$remaining，联系一下 TA 吧',
          ],
        ),
      TripPhase.lost => (
          Icons.portable_wifi_off_rounded,
          t.danger,
          online ? '暂时联系不上 TA' : '暂时看不到 TA 的行程',
          [
            '前往$place途中，尚未确认到达 · 预计 $eta 到达',
            if (updatedAt case final at?) '最后一次更新在 ${formatClock(at, now)}',
            online ? 'TA 的手机可能没电、断网或应用已停止，联系一下 TA 吧' : '这台手机没有连上服务器，请检查网络',
          ],
        ),
      TripPhase.arrived => (
          Icons.check_circle_rounded,
          t.jade,
          'TA 已到达$place',
          [
            endedAt == null
                ? '可以放心了'
                : '${formatClock(endedAt, now)} 到达，可以放心了',
          ],
        ),
      TripPhase.cancelled => (
          Icons.do_not_disturb_on_outlined,
          t.inkSoft,
          'TA 结束了行程',
          ['前往$place的护航已取消，未确认到达'],
        ),
    };
    return DrawerCard(icon: icon, color: color, title: title, lines: lines);
  }
}

/// 我的行程，结束后保留进展供确认。
class MyTripCard extends ConsumerWidget {
  const MyTripCard({super.key, required this.state, required this.now});

  final PresenceState state;
  final DateTime now;

  Future<void> _cancel(BuildContext context, WidgetRef ref) async {
    final messenger = ScaffoldMessenger.of(context);
    final notifier = ref.read(presenceProvider.notifier);
    final confirmed = await confirmIsland(
      context,
      title: '取消这次护航？',
      message: 'TA 会看到行程已取消，不会显示为已到达。',
      action: '取消护航',
    );
    if (!confirmed) return;
    try {
      await notifier.cancelTrip();
    } catch (e) {
      if (messenger.mounted) showIslandToast(messenger, describeError(e));
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = SoftIsland.of(context);
    final trip = state.trip!;
    final place = '「${trip.destination}」';
    final eta = formatClock(trip.etaAt, now);
    final online = state.connection == SyncConnection.online;
    final warning = state.tripError ??
        (online ? null : '当前没有连上服务器，TA 暂时看不到最新进展');

    if (!trip.isActive) {
      final arrived = trip.status == TripStatus.arrived;
      final time = switch (trip.endedAt) {
        final at? => '${formatClock(at, now)} ',
        null => '',
      };
      return DrawerCard(
        icon: arrived
            ? Icons.check_circle_rounded
            : Icons.do_not_disturb_on_outlined,
        color: arrived ? t.jade : t.inkSoft,
        title: arrived ? '我已到达$place' : '前往$place的护航已取消',
        lines: ['$time${arrived ? '到达' : '取消'}'],
        warning: warning,
      );
    }
    final overdue = state.tripPhase == TripPhase.overdue;
    return DrawerCard(
      icon: overdue ? Icons.schedule_rounded : Icons.directions_walk_rounded,
      color: overdue ? t.danger : t.jade,
      title: '我正在前往$place',
      lines: [
        [
          switch (trip.remainingMeters) {
            final meters? => _remaining(meters),
            null => '正在等待定位',
          },
          overdue ? '已过预计的 $eta，TA 会看到「${TripPhase.overdue.label}」' : '预计 $eta 到达',
        ].join(' · '),
      ],
      warning: warning,
      actions: [
        OutlinedButton(
          key: const ValueKey('trip-cancel'),
          style: OutlinedButton.styleFrom(backgroundColor: t.islandSolid),
          onPressed: () => _cancel(context, ref),
          child: const Text('取消护航'),
        ),
      ],
    );
  }
}

/// 发起入口。没有常去地点时引导去添加。
class TripStarter extends StatelessWidget {
  const TripStarter({
    super.key,
    required this.state,
    required this.onOpenPlaces,
  });

  final PresenceState state;
  final VoidCallback onOpenPlaces;

  Future<void> _open(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    final started = await showIslandSheet<bool>(context,
        builder: (_) => const _TripSheet());
    if (started == true && messenger.mounted) {
      showIslandToast(messenger, '护航开始了，到达后会自动告诉 TA');
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    final noPlaces = state.settings.places.isEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          noPlaces
              ? '护航的目的地从常去的地方里选。先到「我们」页添加一个，比如家。'
              : state.isPaused
                  ? '你已暂停分享，恢复后才能发起护航。'
                  : '出发时告诉 TA，到达、超时或失去联系都会如实提示。',
          style: TextStyle(fontSize: 14, height: 1.5, color: t.ink),
        ),
        const SizedBox(height: 10),
        if (noPlaces)
          OutlinedButton(
            key: const ValueKey('trip-add-place'),
            onPressed: onOpenPlaces,
            child: const Text('去添加常去的地方'),
          )
        else
          OutlinedButton.icon(
            key: const ValueKey('trip-open'),
            onPressed: state.isPaused ? null : () => _open(context),
            icon: const Icon(Icons.shield_moon_outlined, size: 18),
            label: const Text('发起护航'),
          ),
      ],
    );
  }
}

class _TripSheet extends ConsumerStatefulWidget {
  const _TripSheet();

  @override
  ConsumerState<_TripSheet> createState() => _TripSheetState();
}

class _TripSheetState extends ConsumerState<_TripSheet> {
  static const _durations = [15, 30, 45, 60, 90, 120, 180];

  String? _placeId;
  int _expected = 30;
  bool _busy = false;
  String? _error;

  Future<void> _start(String placeId) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref.read(presenceProvider.notifier).startTrip(
          placeId: placeId, expected: Duration(minutes: _expected));
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = describeError(e);
        });
      }
      return;
    }
    // 等待期间面板可能已被用户或小组件的跳转关闭，不能误关下面的页面。
    if (mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
      Navigator.pop(context, true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    final settings =
        ref.watch(presenceProvider).valueOrNull?.settings ??
            const PresenceSettings();
    final places = settings.places;
    final place = places.where((p) => p.id == _placeId).firstOrNull ??
        places.firstOrNull;

    Widget label(String text) => Padding(
          padding: const EdgeInsets.only(top: 18, bottom: 10),
          child: Text(text,
              style: TextStyle(
                  fontSize: 13, fontWeight: FontWeight.w600, color: t.inkSoft)),
        );
    Widget body(String text) => Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(text,
              style: TextStyle(fontSize: 13, height: 1.5, color: t.ink)),
        );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('回家护航',
            style: TextStyle(
                fontSize: 18, fontWeight: FontWeight.w600, color: t.ink)),
        label('去哪里'),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final p in places)
              ChoiceChip(
                key: ValueKey('trip-place-${p.id}'),
                label: Text('${p.kind.emoji} ${p.name}'),
                selected: p.id == place?.id,
                onSelected:
                    _busy ? null : (_) => setState(() => _placeId = p.id),
              ),
          ],
        ),
        label('大约多久到'),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final minutes in _durations)
              ChoiceChip(
                key: ValueKey('trip-minutes-$minutes'),
                label: Text(_minutes(Duration(minutes: minutes))),
                selected: minutes == _expected,
                onSelected:
                    _busy ? null : (_) => setState(() => _expected = minutes),
              ),
          ],
        ),
        const SizedBox(height: 18),
        Container(
          key: const ValueKey('trip-disclosure'),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: t.well,
            borderRadius: BorderRadius.circular(18),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('TA 能看到什么',
                  style: TextStyle(
                      fontSize: 14, fontWeight: FontWeight.w600, color: t.ink)),
              body('· 目的地名称${place == null ? '' : '「${place.name}」'}、出发和预计到达时间'),
              body('· 行程状态：进行中、超时未到、失去联系、已到达或已取消'),
              body('· 取整到 100 米的剩余距离，位置设为隐藏时也会显示'),
              body('行程不含坐标，也不会改变你的位置分享设置'
                  '（当前为「${settings.locationPrivacy.label}」）。'),
            ],
          ),
        ),
        if (_error case final error?)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Semantics(
              liveRegion: true,
              child: Text(error,
                  style: TextStyle(fontSize: 13, height: 1.5, color: t.danger)),
            ),
          ),
        const SizedBox(height: 16),
        FilledButton(
          key: const ValueKey('trip-start'),
          onPressed: _busy || place == null ? null : () => _start(place.id),
          child: Text(_busy ? '正在发起…' : '开始护航'),
        ),
      ],
    );
  }
}
