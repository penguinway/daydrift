import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/presence_sync_service.dart' show PresenceException;

/// 「柔光浮屿」日夜双态 Design Token。
@immutable
class SoftIsland extends ThemeExtension<SoftIsland> {
  const SoftIsland({
    required this.canvas,
    required this.glow,
    required this.island,
    required this.islandSolid,
    required this.well,
    required this.thumb,
    required this.hairline,
    required this.berry,
    required this.onBerry,
    required this.jade,
    required this.ink,
    required this.inkSoft,
    required this.danger,
    required this.shadow,
  });

  /// 晨雾瓷白。
  static const day = SoftIsland(
    canvas: Color(0xFFEEF1F6),
    glow: Color(0xFFFBE9EC),
    island: Color(0xD6FFFFFF),
    islandSolid: Color(0xFFFFFFFF),
    well: Color(0xFFE6EAF1),
    thumb: Color(0xFFFFFFFF),
    hairline: Color(0x14181A20),
    berry: Color(0xFFE85D75),
    onBerry: Color(0xFFFFFFFF),
    jade: Color(0xFF27A07E),
    ink: Color(0xFF181A20),
    inkSoft: Color(0xFF6C7280),
    danger: Color(0xFFC93A3A),
    shadow: Color(0x1F3A4766),
  );

  /// 月光海屿。
  static const night = SoftIsland(
    canvas: Color(0xFF0D111A),
    glow: Color(0xFF1B1C30),
    island: Color(0xD6181E2D),
    islandSolid: Color(0xFF181E2D),
    well: Color(0xFF232B3D),
    thumb: Color(0xFF3B4661),
    hairline: Color(0x1AF3F5FA),
    berry: Color(0xFFF48398),
    onBerry: Color(0xFF30101A),
    jade: Color(0xFF4DD0A8),
    ink: Color(0xFFF3F5FA),
    inkSoft: Color(0xFF8E98AE),
    danger: Color(0xFFFF8A80),
    shadow: Color(0x66000000),
  );

  /// 画布底色。
  final Color canvas;

  /// 画布右上角的柔光。
  final Color glow;

  /// 半透明浮屿，叠在画布或地图上。
  final Color island;

  /// 不透明浮屿，用于弹窗与输入框。
  final Color islandSolid;

  /// 浮屿内的凹槽。
  final Color well;

  /// 凹槽中被选中的滑块。
  final Color thumb;
  final Color hairline;

  /// 主强调色：日间心动莓红，夜间暖星粉金。
  final Color berry;
  final Color onBerry;

  /// 次强调色：日间青瓷松绿，夜间萤火青。
  final Color jade;
  final Color ink;
  final Color inkSoft;
  final Color danger;
  final Color shadow;

  static SoftIsland of(BuildContext context) =>
      Theme.of(context).extension<SoftIsland>()!;

  @override
  SoftIsland copyWith() => this;

  @override
  SoftIsland lerp(SoftIsland? other, double t) {
    if (other == null) return this;
    Color mix(Color a, Color b) => Color.lerp(a, b, t)!;
    return SoftIsland(
      canvas: mix(canvas, other.canvas),
      glow: mix(glow, other.glow),
      island: mix(island, other.island),
      islandSolid: mix(islandSolid, other.islandSolid),
      well: mix(well, other.well),
      thumb: mix(thumb, other.thumb),
      hairline: mix(hairline, other.hairline),
      berry: mix(berry, other.berry),
      onBerry: mix(onBerry, other.onBerry),
      jade: mix(jade, other.jade),
      ink: mix(ink, other.ink),
      inkSoft: mix(inkSoft, other.inkSoft),
      danger: mix(danger, other.danger),
      shadow: mix(shadow, other.shadow),
    );
  }
}

/// 由 Token 生成完整主题。弹窗、日期与时间选择器都显式取色，避免深浅撞色。
/// 不指定字体，使用系统中文字体。
ThemeData softIslandTheme(Brightness brightness) {
  final t = brightness == Brightness.dark ? SoftIsland.night : SoftIsland.day;
  final scheme = ColorScheme.fromSeed(
    seedColor: t.berry,
    brightness: brightness,
  ).copyWith(
    primary: t.berry,
    onPrimary: t.onBerry,
    primaryContainer: Color.alphaBlend(
        t.berry.withValues(alpha: 0.18), t.islandSolid),
    onPrimaryContainer: t.ink,
    secondary: t.jade,
    onSecondary: t.islandSolid,
    secondaryContainer: Color.alphaBlend(
        t.jade.withValues(alpha: 0.18), t.islandSolid),
    onSecondaryContainer: t.ink,
    tertiaryContainer: t.well,
    onTertiaryContainer: t.ink,
    surface: t.islandSolid,
    onSurface: t.ink,
    onSurfaceVariant: t.inkSoft,
    surfaceContainerLowest: t.islandSolid,
    surfaceContainerLow: t.islandSolid,
    surfaceContainer: t.islandSolid,
    surfaceContainerHigh: t.islandSolid,
    surfaceContainerHighest: t.well,
    surfaceTint: Colors.transparent,
    outline: t.inkSoft,
    outlineVariant: t.hairline,
    error: t.danger,
    onError: t.islandSolid,
  );

  OutlineInputBorder inputBorder(Color color, [double width = 1]) =>
      OutlineInputBorder(
        borderRadius: BorderRadius.circular(18),
        borderSide: BorderSide(color: color, width: width),
      );
  final pill = RoundedRectangleBorder(borderRadius: BorderRadius.circular(22));
  final panel = RoundedRectangleBorder(borderRadius: BorderRadius.circular(28));

  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: scheme,
    scaffoldBackgroundColor: t.canvas,
    canvasColor: t.islandSolid,
    dividerColor: t.hairline,
    extensions: [t],
    appBarTheme: AppBarTheme(
      backgroundColor: Colors.transparent,
      foregroundColor: t.ink,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: true,
      titleTextStyle:
          TextStyle(color: t.ink, fontSize: 17, fontWeight: FontWeight.w600),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: t.islandSolid,
      shape: panel,
      titleTextStyle:
          TextStyle(color: t.ink, fontSize: 18, fontWeight: FontWeight.w700),
      contentTextStyle: TextStyle(color: t.inkSoft, fontSize: 15, height: 1.5),
    ),
    datePickerTheme: DatePickerThemeData(
      backgroundColor: t.islandSolid,
      headerBackgroundColor: t.islandSolid,
      headerForegroundColor: t.ink,
      shape: panel,
    ),
    timePickerTheme: TimePickerThemeData(
      backgroundColor: t.islandSolid,
      dialBackgroundColor: t.well,
      shape: panel,
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      backgroundColor: Colors.transparent,
      elevation: 0,
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: t.ink,
      contentTextStyle: TextStyle(color: t.canvas, fontSize: 14),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: t.islandSolid,
      hintStyle: TextStyle(color: t.inkSoft),
      contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
      border: inputBorder(t.hairline),
      enabledBorder: inputBorder(t.hairline),
      focusedBorder: inputBorder(t.berry, 1.6),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(0, 48),
        padding: const EdgeInsets.symmetric(horizontal: 20),
        shape: pill,
        textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(0, 48),
        padding: const EdgeInsets.symmetric(horizontal: 20),
        foregroundColor: t.ink,
        side: BorderSide(color: t.hairline),
        backgroundColor: t.well,
        shape: pill,
        textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
      ),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: t.well,
      selectedColor:
          Color.alphaBlend(t.berry.withValues(alpha: 0.16), t.islandSolid),
      labelStyle: TextStyle(color: t.ink, fontSize: 14),
      side: BorderSide.none,
      showCheckmark: false,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((s) =>
          s.contains(WidgetState.selected) ? t.islandSolid : t.inkSoft),
      trackColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? t.jade : t.well),
      trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
    ),
    listTileTheme: ListTileThemeData(iconColor: t.ink, textColor: t.ink),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: t.berry),
  );
}

/// 等宽数字，天数与距离变化时不抖动。
TextStyle numeralStyle({
  required double size,
  required Color color,
  FontWeight weight = FontWeight.w600,
  double? letterSpacing,
}) =>
    TextStyle(
      fontSize: size,
      color: color,
      fontWeight: weight,
      height: 1.05,
      letterSpacing: letterSpacing,
      fontFeatures: const [FontFeature.tabularFigures()],
    );

// === 昼夜切换 ===

final appearanceProvider =
    NotifierProvider<AppearanceNotifier, ThemeMode>(AppearanceNotifier.new);

/// 外观模式，默认跟随系统。读写失败不影响使用，只是不被记住。
class AppearanceNotifier extends Notifier<ThemeMode> {
  static const _key = 'appearance_mode';
  bool _changed = false;

  @override
  ThemeMode build() {
    _restore();
    return ThemeMode.system;
  }

  Future<void> _restore() async {
    try {
      final name = (await SharedPreferences.getInstance()).getString(_key);
      final saved = ThemeMode.values.asNameMap()[name];
      if (saved != null && !_changed) state = saved;
    } catch (e) {
      debugPrint('读取外观设置失败：${e.runtimeType}');
    }
  }

  Future<void> select(ThemeMode mode) async {
    _changed = true;
    state = mode;
    try {
      await (await SharedPreferences.getInstance()).setString(_key, mode.name);
    } catch (e) {
      debugPrint('保存外观设置失败：${e.runtimeType}');
    }
  }
}

// === 共享组件 ===

/// 带柔光的页面底色。
class IslandCanvas extends StatelessWidget {
  const IslandCanvas({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: t.canvas,
        gradient: RadialGradient(
          center: const Alignment(0.9, -1.1),
          radius: 1.3,
          colors: [t.glow, t.canvas],
        ),
      ),
      child: child,
    );
  }
}

/// 浮屿卡片。[frosted] 用于叠在地图上的磨砂效果。
class IslandCard extends StatelessWidget {
  const IslandCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(20),
    this.radius = 28,
    this.frosted = false,
    this.onTap,
    this.onLongPress,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double radius;
  final bool frosted;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    final border = BorderRadius.circular(radius);
    Widget body = Material(
      color: t.island,
      shape: RoundedRectangleBorder(
        borderRadius: border,
        side: BorderSide(color: t.hairline),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        child: Padding(padding: padding, child: child),
      ),
    );
    if (frosted) {
      body = ClipRRect(
        borderRadius: border,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
          child: body,
        ),
      );
    }
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: border,
        boxShadow: [
          BoxShadow(color: t.shadow, blurRadius: 28, offset: const Offset(0, 10)),
        ],
      ),
      child: body,
    );
  }
}

/// 凹槽式分段切换。
class IslandSegmented<T> extends StatelessWidget {
  const IslandSegmented({
    super.key,
    required this.options,
    required this.value,
    required this.onChanged,
  });

  final Map<T, String> options;
  final T value;

  /// 为 null 时不可操作。
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: t.well,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Row(
        children: [
          for (final MapEntry(:key, value: label) in options.entries)
            Expanded(
              child: Semantics(
                button: true,
                selected: key == value,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onChanged == null || key == value
                      ? null
                      : () => onChanged!(key),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeOutCubic,
                    alignment: Alignment.center,
                    constraints: const BoxConstraints(minHeight: 40),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
                    decoration: BoxDecoration(
                      color: key == value
                          ? t.thumb
                          : t.thumb.withValues(alpha: 0),
                      borderRadius: BorderRadius.circular(18),
                      boxShadow: [
                        if (key == value)
                          BoxShadow(
                            color: t.shadow,
                            blurRadius: 8,
                            offset: const Offset(0, 2),
                          ),
                      ],
                    ),
                    child: Text(
                      label,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight:
                            key == value ? FontWeight.w600 : FontWeight.w500,
                        color: key == value ? t.ink : t.inkSoft,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 页面大标题，右侧可放操作。
class IslandHeader extends StatelessWidget {
  const IslandHeader({
    super.key,
    required this.title,
    required this.caption,
    this.trailing,
  });

  final String title;
  final String caption;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 20, 20, 16),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: TextStyle(
                        fontSize: 32,
                        height: 1.2,
                        fontWeight: FontWeight.w700,
                        color: t.ink)),
                const SizedBox(height: 2),
                Text(caption, style: TextStyle(fontSize: 13, color: t.inkSoft)),
              ],
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

/// 加载失败或空列表的占位。
class IslandPlaceholder extends StatelessWidget {
  const IslandPlaceholder({
    super.key,
    required this.icon,
    required this.title,
    required this.message,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String title;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: IslandCard(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 40),
        child: SizedBox(
          width: double.infinity,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 36, color: t.berry),
              const SizedBox(height: 16),
              Text(title,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                      fontSize: 18, fontWeight: FontWeight.w600, color: t.ink)),
              const SizedBox(height: 8),
              Text(message,
                  textAlign: TextAlign.center,
                  style:
                      TextStyle(fontSize: 14, height: 1.5, color: t.inkSoft)),
              if (actionLabel != null) ...[
                const SizedBox(height: 20),
                FilledButton(onPressed: onAction, child: Text(actionLabel!)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 底部浮屿面板，高度随内容变化并避开键盘。
Future<T?> showIslandSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
}) =>
    showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) {
        final t = SoftIsland.of(context);
        final bottom = MediaQuery.viewInsetsOf(context).bottom +
            MediaQuery.viewPaddingOf(context).bottom;
        return Padding(
          padding: EdgeInsets.fromLTRB(12, 12, 12, 12 + bottom),
          child: Material(
            color: t.islandSolid,
            borderRadius: BorderRadius.circular(32),
            clipBehavior: Clip.antiAlias,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 24, 20, 20),
              child: SizedBox(width: double.infinity, child: builder(context)),
            ),
          ),
        );
      },
    );

/// 单行文字输入弹窗，取消时返回 null。
Future<String?> showIslandInput(
  BuildContext context, {
  required String title,
  required String hint,
  int? maxLength,
}) =>
    showDialog<String>(
      context: context,
      builder: (_) => _InputDialog(title: title, hint: hint, maxLength: maxLength),
    );

class _InputDialog extends StatefulWidget {
  const _InputDialog({required this.title, required this.hint, this.maxLength});

  final String title;
  final String hint;
  final int? maxLength;

  @override
  State<_InputDialog> createState() => _InputDialogState();
}

class _InputDialogState extends State<_InputDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() => Navigator.pop(context, _controller.text.trim());

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(widget.title),
        content: TextField(
          controller: _controller,
          autofocus: true,
          maxLength: widget.maxLength,
          decoration: InputDecoration(
            hintText: widget.hint,
            fillColor: SoftIsland.of(context).well,
          ),
          onSubmitted: (_) => _submit(),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          TextButton(onPressed: _submit, child: const Text('确定')),
        ],
      );
}

/// 不可撤销操作前的确认。
Future<bool> confirmIsland(
  BuildContext context, {
  required String title,
  required String message,
  required String action,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(
                foregroundColor: SoftIsland.of(context).danger),
            child: Text(action),
          ),
        ],
      ),
    ) ??
    false;

/// 显示提示，立即替换上一条。
void showIslandToast(ScaffoldMessengerState messenger, String message) =>
    messenger
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(message)));

/// 把异常转成用户能看懂的说明。
String describeError(Object error) => switch (error) {
      PresenceException(:final message) => message,
      FormatException() ||
      TypeError() ||
      ArgumentError() =>
        '本地数据可能已损坏，为避免覆盖原有内容，已停止读写',
      StateError() => '没能写入本地存储，请检查剩余空间后重试',
      _ => '操作没有成功，请稍后再试',
    };
