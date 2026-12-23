import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../core/theme/soft_island_theme.dart';
import '../models/event_model.dart';
import '../models/wish_model.dart';
import '../providers/events_provider.dart';
import '../providers/wishes_provider.dart';
import '../widgets/event_card.dart';
import '../widgets/wish_card.dart';
import 'add_edit_screen.dart';
import 'add_edit_wish_screen.dart';

/// 今天的日期。跨过零点或回到前台时更新，使天数随之刷新。
final todayProvider = NotifierProvider<TodayNotifier, DateTime>(TodayNotifier.new);

class TodayNotifier extends Notifier<DateTime> {
  Timer? _midnight;

  @override
  DateTime build() {
    ref.onDispose(() => _midnight?.cancel());
    return _schedule();
  }

  void refresh() {
    final today = _schedule();
    if (today != state) state = today;
  }

  DateTime _schedule() {
    final now = DateTime.now();
    _midnight?.cancel();
    _midnight = Timer(
      DateTime(now.year, now.month, now.day + 1).difference(now) +
          const Duration(seconds: 1),
      refresh,
    );
    return DateUtils.dateOnly(now);
  }
}

enum _Segment { events, wishes }

/// 「时光」：纪念日与心愿清单。
class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key});

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen> {
  static const _allCategories = '全部';

  _Segment _segment = _Segment.events;
  String _category = _allCategories;
  bool _showCompleted = false;

  /// 正在变更状态的心愿，避免连点时跳过状态。
  final _busyWishes = <String>{};

  ScaffoldMessengerState get _messenger => ScaffoldMessenger.of(context);

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    final events = _segment == _Segment.events;
    return IslandCanvas(
      child: SafeArea(
        bottom: false,
        child: Column(
          children: [
            IslandHeader(
              title: '时光',
              caption: '时光 · DayDrift',
              trailing: IconButton.filled(
                key: const ValueKey('add-button'),
                tooltip: events ? '添加纪念日' : '添加心愿',
                style: IconButton.styleFrom(
                  backgroundColor: t.berry,
                  foregroundColor: t.onBerry,
                  fixedSize: const Size(48, 48),
                ),
                onPressed: events ? _editEvent : _editWish,
                icon: const Icon(Icons.add_rounded),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: IslandSegmented(
                options: const {
                  _Segment.events: '纪念日',
                  _Segment.wishes: '心愿清单',
                },
                value: _segment,
                onChanged: (value) => setState(() => _segment = value),
              ),
            ),
            Expanded(child: events ? _buildEvents() : _buildWishes()),
          ],
        ),
      ),
    );
  }

  /// 底部留出悬浮胶囊的高度。
  EdgeInsets get _listPadding => EdgeInsets.fromLTRB(
      20, 18, 20, MediaQuery.paddingOf(context).bottom + 20);

  Widget _centered(Widget child) => Center(
        child: SingleChildScrollView(
          padding: EdgeInsets.only(
              top: 16, bottom: MediaQuery.paddingOf(context).bottom + 16),
          child: child,
        ),
      );

  Widget _loadError(Object error, VoidCallback onRetry) => _centered(
        IslandPlaceholder(
          icon: Icons.cloud_off_rounded,
          title: '没能读取内容',
          message: describeError(error),
          actionLabel: '重试',
          onAction: onRetry,
        ),
      );

  // === 纪念日 ===

  Widget _buildEvents() {
    final today = ref.watch(todayProvider);
    return ref.watch(eventsProvider).when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (e, _) =>
              _loadError(e, () => ref.invalidate(eventsProvider)),
          data: (events) => events.isEmpty
              ? _centered(IslandPlaceholder(
                  icon: Icons.auto_stories_rounded,
                  title: '还没有纪念日',
                  message: '记下在一起的那天，或是期待着的下一天。',
                  actionLabel: '添加纪念日',
                  onAction: _editEvent,
                ))
              : ListView.separated(
                  padding: _listPadding,
                  itemCount: events.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 14),
                  itemBuilder: (_, i) => EventCard(
                    key: ValueKey(events[i].id),
                    event: events[i],
                    today: today,
                    hero: i == 0,
                    onEdit: () => _editEvent(events[i]),
                    onDelete: () => _deleteEvent(events[i]),
                  ),
                ),
        );
  }

  void _editEvent([EventModel? event]) => Navigator.push(
        context,
        MaterialPageRoute<void>(builder: (_) => AddEditScreen(event: event)),
      );

  Future<void> _deleteEvent(EventModel event) async {
    final confirmed = await confirmIsland(
      context,
      title: '删除「${event.name}」？',
      message: '对应的提醒也会一并取消，删除后无法恢复。',
      action: '删除',
    );
    if (!confirmed || !mounted) return;
    await _run(
      () => ref.read(eventsProvider.notifier).deleteEvent(event.id),
      success: '纪念日已删除',
    );
  }

  /// 执行写操作并提示结果，返回是否成功。
  Future<bool> _run(Future<void> Function() action, {String? success}) async {
    try {
      await action();
    } catch (e) {
      if (mounted) showIslandToast(_messenger, describeError(e));
      return false;
    }
    if (mounted && success != null) showIslandToast(_messenger, success);
    return true;
  }

  // === 心愿 ===

  Widget _buildWishes() {
    return ref.watch(wishesProvider).when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (e, _) =>
              _loadError(e, () => ref.invalidate(wishesProvider)),
          data: (wishes) => wishes.isEmpty
              ? _centered(IslandPlaceholder(
                  icon: Icons.star_outline_rounded,
                  title: '还没有心愿',
                  message: '把想一起做的事写下来，达成后可以收进纪念日。',
                  actionLabel: '添加心愿',
                  onAction: _editWish,
                ))
              : _buildWishList(wishes),
        );
  }

  Widget _buildWishList(List<WishModel> wishes) {
    final t = SoftIsland.of(context);
    // 只列出实际用到的分类；当前分类的心愿清空后回到「全部」。
    final categories = {_allCategories, for (final w in wishes) w.category};
    final category = categories.contains(_category) ? _category : _allCategories;
    final visible = category == _allCategories
        ? wishes
        : wishes.where((w) => w.category == category).toList();
    final active =
        visible.where((w) => w.status != WishStatus.completed).toList();
    final completed =
        visible.where((w) => w.status == WishStatus.completed).toList();

    return ListView(
      padding: _listPadding,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          clipBehavior: Clip.none,
          child: Row(
            children: [
              for (final c in categories)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(c),
                    selected: c == category,
                    onSelected: (_) => setState(() => _category = c),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        for (final wish in active) _wishCard(wish),
        if (completed.isNotEmpty) ...[
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              style: TextButton.styleFrom(foregroundColor: t.inkSoft),
              onPressed: () => setState(() => _showCompleted = !_showCompleted),
              icon: Icon(_showCompleted
                  ? Icons.expand_less_rounded
                  : Icons.expand_more_rounded),
              label: Text('已达成 ${completed.length} 个'),
            ),
          ),
          if (_showCompleted)
            for (final wish in completed) _wishCard(wish),
        ],
      ],
    );
  }

  Widget _wishCard(WishModel wish) {
    final events = ref.watch(eventsProvider).valueOrNull ?? const [];
    return Padding(
      key: ValueKey(wish.id),
      padding: const EdgeInsets.only(bottom: 12),
      child: WishCard(
        wish: wish,
        today: ref.watch(todayProvider),
        archived: events.any((e) => e.sourceWishId == wish.id),
        onEdit: () => _editWish(wish),
        onAdvance: () => _advance(wish),
        onDelete: () => _deleteWish(wish),
        onArchive: () => _celebrate(wish.id),
      ),
    );
  }

  Future<void> _editWish([WishModel? wish]) async {
    final completedId = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => AddEditWishScreen(wish: wish)),
    );
    if (completedId != null && mounted) await _celebrate(completedId);
  }

  Future<void> _advance(WishModel wish) async {
    if (!_busyWishes.add(wish.id)) return;
    final next = switch (wish.status) {
      WishStatus.todo => WishStatus.planning,
      WishStatus.planning => WishStatus.completed,
      WishStatus.completed => WishStatus.todo,
    };
    final saved = await _run(() => ref
        .read(wishesProvider.notifier)
        .updateWish(wish.copyWith(status: next), from: wish));
    _busyWishes.remove(wish.id);
    if (saved && mounted && next == WishStatus.completed) {
      await _celebrate(wish.id);
    }
  }

  Future<void> _deleteWish(WishModel wish) async {
    final confirmed = await confirmIsland(
      context,
      title: '删除「${wish.title}」？',
      message: '已收进纪念日的记录不受影响，心愿删除后无法恢复。',
      action: '删除',
    );
    if (!confirmed || !mounted) return;
    await _run(
      () => ref.read(wishesProvider.notifier).deleteWish(wish.id),
      success: '心愿已删除',
    );
  }

  /// 心愿达成仪式卡，确认后收进纪念日。
  Future<void> _celebrate(String wishId) async {
    // 以存储后的心愿为准，其中带有完成时间。
    final wish = ref
        .read(wishesProvider)
        .valueOrNull
        ?.where((w) => w.id == wishId && w.status == WishStatus.completed)
        .firstOrNull;
    final events = ref.read(eventsProvider).valueOrNull ?? const [];
    if (wish == null || events.any((e) => e.sourceWishId == wishId)) return;

    HapticFeedback.mediumImpact();
    final date = await showIslandSheet<DateTime>(
      context,
      builder: (_) => _WishCeremony(wish: wish),
    );
    if (date == null || !mounted) return;
    final saved = await _run(
      () => ref.read(eventsProvider.notifier).addEventFromWish(wish, date: date),
      success: '「${wish.title}」已收进纪念日',
    );
    if (saved && mounted) setState(() => _segment = _Segment.events);
  }
}

class _WishCeremony extends StatefulWidget {
  const _WishCeremony({required this.wish});

  final WishModel wish;

  @override
  State<_WishCeremony> createState() => _WishCeremonyState();
}

class _WishCeremonyState extends State<_WishCeremony> {
  late DateTime _date =
      DateUtils.dateOnly(widget.wish.completedAt ?? DateTime.now());

  Future<void> _pickDate() async {
    final today = DateUtils.dateOnly(DateTime.now());
    final picked = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateTime(1900),
      lastDate: _date.isAfter(today) ? _date : today,
      initialEntryMode: DatePickerEntryMode.calendarOnly,
      helpText: '达成的那一天',
    );
    if (picked != null && mounted) setState(() => _date = picked);
  }

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TweenAnimationBuilder(
          tween: Tween(begin: 0.4, end: 1.0),
          duration: const Duration(milliseconds: 700),
          curve: Curves.elasticOut,
          builder: (_, scale, child) =>
              Transform.scale(scale: scale, child: child),
          child: Center(
            child: Container(
              width: 84,
              height: 84,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: t.berry.withValues(alpha: 0.14),
              ),
              child: Icon(Icons.celebration_rounded, size: 40, color: t.berry),
            ),
          ),
        ),
        const SizedBox(height: 18),
        Text('心愿达成',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 14, color: t.inkSoft)),
        const SizedBox(height: 4),
        Text(widget.wish.title,
            textAlign: TextAlign.center,
            style: TextStyle(
                fontSize: 24,
                height: 1.35,
                fontWeight: FontWeight.w700,
                color: t.ink)),
        const SizedBox(height: 12),
        Center(
          child: ActionChip(
            avatar:
                Icon(Icons.calendar_today_rounded, size: 16, color: t.berry),
            label: Text(DateFormat('yyyy年M月d日').format(_date)),
            onPressed: _pickDate,
          ),
        ),
        const SizedBox(height: 24),
        FilledButton(
          onPressed: () => Navigator.pop(context, _date),
          child: const Text('收进纪念日'),
        ),
        const SizedBox(height: 4),
        TextButton(
          style: TextButton.styleFrom(foregroundColor: t.inkSoft),
          onPressed: () => Navigator.pop(context),
          child: const Text('以后再说'),
        ),
      ],
    );
  }
}
