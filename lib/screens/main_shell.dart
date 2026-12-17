import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/theme/soft_island_theme.dart';
import '../models/presence_models.dart';
import '../providers/home_widget_provider.dart';
import '../providers/presence_provider.dart';
import 'add_edit_screen.dart';
import 'home_screen.dart';
import 'now_screen.dart';
import 'us_screen.dart';

class MainShell extends ConsumerStatefulWidget {
  const MainShell({super.key});

  @override
  ConsumerState<MainShell> createState() => _MainShellState();
}

class _MainShellState extends ConsumerState<MainShell> {
  static const _tabs = [
    (icon: Icons.auto_stories_rounded, label: '时光'),
    (icon: Icons.near_me_rounded, label: '此刻'),
    (icon: Icons.favorite_rounded, label: '我们'),
  ];

  int _index = 0;

  /// 每次递增都会让「我们」页滚动到常去的地方。
  int _placesRequest = 0;
  bool _openingNow = false;
  late final AppLifecycleListener _lifecycle;
  late final StreamSubscription<void> _openNow;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _onResume);
    // 开始监听时会补发冷启动的请求。
    _openNow = ref
        .read(homeWidgetServiceProvider)
        .openNowRequests
        .listen((_) => _openNowPage());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncPageVisible();
    });
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _openNow.cancel();
    super.dispose();
  }

  /// 回到前台时可能已跨天，或刚从系统设置里改了权限。
  void _onResume() {
    ref.read(todayProvider.notifier).refresh();
    ref.invalidate(guardPermissionsProvider);
  }

  void _select(int index) {
    if (index == _index) return;
    HapticFeedback.selectionClick();
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _index = index);
    _syncPageVisible();
  }

  Route<dynamic>? _topRoute(NavigatorState navigator) {
    Route<dynamic>? top;
    navigator.popUntil((route) {
      top = route;
      return true;
    });
    return top;
  }

  /// 从桌面小组件进入：先关闭盖在上面的弹窗与可离开的子页，遇未保存编辑页则询问。
  Future<void> _openNowPage() async {
    if (!mounted || _openingNow) return;
    _openingNow = true;
    try {
      final navigator = Navigator.of(context);
      while (mounted) {
        final top = _topRoute(navigator);
        if (top == null || top.isFirst) {
          _select(1);
          return;
        }
        final leave = IslandFormPage.handleExternalLeave(top);
        if (leave != null) {
          if (!await leave) return;
          continue;
        }
        if (top.popDisposition != RoutePopDisposition.pop) {
          await navigator.maybePop();
          return;
        }
        final hadLocalHistory = top.willHandlePopInternally;
        navigator.pop();
        if (!hadLocalHistory && identical(_topRoute(navigator), top)) return;
      }
    } finally {
      _openingNow = false;
    }
  }

  void _openPlaces() {
    _placesRequest++;
    _select(2);
  }

  void _syncPageVisible() =>
      ref.read(presenceProvider.notifier).setPageVisible(_index == 1);

  void _onNudge(NudgeKind kind) {
    playNudgeHaptic(kind);
    showIslandToast(
      ScaffoldMessenger.of(context),
      switch (kind) {
        NudgeKind.heartbeat => 'TA 的心跳传过来了 💓',
        NudgeKind.poke => 'TA 戳了你一下 👉',
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(nudgeProvider, (_, next) {
      final nudge = next.valueOrNull;
      if (nudge != null) _onNudge(nudge.kind);
    });
    ref.listen(presenceProvider, (previous, next) {
      final before = previous?.valueOrNull;
      final after = next.valueOrNull;
      if (before == null || after == null) return;
      if (!before.isPaired && after.isPaired) {
        showIslandToast(ScaffoldMessenger.of(context), '已经和 TA 连在一起了 💞');
      }
    });

    final pages = [
      const HomeScreen(),
      NowScreen(onOpenPairing: () => _select(2), onOpenPlaces: _openPlaces),
      UsScreen(placesRequest: _placesRequest),
    ];
    return Scaffold(
      extendBody: true,
      // 只有「我们」页内有输入框，其余页面不随弹窗键盘缩放。
      resizeToAvoidBottomInset: _index == 2,
      body: IndexedStack(
        index: _index,
        children: [
          for (final (i, page) in pages.indexed)
            TickerMode(enabled: i == _index, child: page),
        ],
      ),
      bottomNavigationBar: _Capsule(index: _index, onSelect: _select),
    );
  }
}

/// 悬浮胶囊：三个页签与昼夜切换。
class _Capsule extends ConsumerWidget {
  const _Capsule({required this.index, required this.onSelect});

  final int index;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = SoftIsland.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    return SafeArea(
      top: false,
      minimum: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
        child: Center(
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 400),
            child: IslandCard(
              frosted: true,
              radius: 32,
              padding: const EdgeInsets.all(6),
              child: Row(
                children: [
                  for (final (i, tab) in _MainShellState._tabs.indexed)
                    Expanded(
                      child: _CapsuleTab(
                        key: ValueKey('tab-${tab.label}'),
                        icon: tab.icon,
                        label: tab.label,
                        selected: i == index,
                        onTap: () => onSelect(i),
                      ),
                    ),
                  Container(
                    width: 1,
                    height: 24,
                    margin: const EdgeInsets.symmetric(horizontal: 4),
                    color: t.hairline,
                  ),
                  IconButton(
                    key: const ValueKey('appearance-toggle'),
                    tooltip: dark ? '切换到日间' : '切换到夜间',
                    color: t.inkSoft,
                    onPressed: () => ref
                        .read(appearanceProvider.notifier)
                        .select(dark ? ThemeMode.light : ThemeMode.dark),
                    icon: Icon(dark
                        ? Icons.light_mode_outlined
                        : Icons.dark_mode_outlined),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CapsuleTab extends StatelessWidget {
  const _CapsuleTab({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    final color = selected ? t.berry : t.inkSoft;
    return Semantics(
      button: true,
      selected: selected,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
          constraints: const BoxConstraints(minHeight: 52),
          decoration: BoxDecoration(
            color: t.berry.withValues(alpha: selected ? 0.13 : 0),
            borderRadius: BorderRadius.circular(26),
          ),
          child: MediaQuery.withClampedTextScaling(
            maxScaleFactor: 1.3,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 21, color: color),
                const SizedBox(height: 2),
                Text(label,
                    style: TextStyle(
                        fontSize: 12,
                        height: 1.2,
                        color: color,
                        fontWeight:
                            selected ? FontWeight.w700 : FontWeight.w500)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
