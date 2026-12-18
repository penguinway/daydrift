import 'package:flutter/cupertino.dart'
    show CupertinoLocalizations, DefaultCupertinoLocalizations;
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/theme/soft_island_theme.dart';
import 'providers/home_widget_provider.dart';
import 'providers/shared_sync_provider.dart';
import 'screens/main_shell.dart';
import 'services/notification_service.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  await NotificationService().init();
  runApp(const ProviderScope(child: LoveTimeApp()));
}

class LoveTimeApp extends ConsumerWidget {
  const LoveTimeApp({super.key});

  static final _day = softIslandTheme(Brightness.light);
  static final _night = softIslandTheme(Brightness.dark);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 启动小组件推送。其值恒定，不会引起重建；界面销毁后推送仍由自身的监听驱动。
    ref.watch(homeWidgetProvider);
    // 启动纪念日与心愿的双端同步。只监听不重建，状态由「我们」页展示。
    ref.listen(sharedSyncProvider, (_, _) {});
    return MaterialApp(
      title: '时光 · DayDrift',
      debugShowCheckedModeBanner: false,
      theme: _day,
      darkTheme: _night,
      themeMode: ref.watch(appearanceProvider),
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN')],
      localizationsDelegates: const [
        _ZhMaterialDelegate(),
        _CupertinoFallbackDelegate(),
        DefaultWidgetsLocalizations.delegate,
      ],
      builder: (context, child) {
        final dark = Theme.of(context).brightness == Brightness.dark;
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: (dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark)
              .copyWith(
            statusBarColor: Colors.transparent,
            systemNavigationBarColor: Colors.transparent,
            systemNavigationBarIconBrightness:
                dark ? Brightness.light : Brightness.dark,
            systemNavigationBarContrastEnforced: false,
          ),
          child: child!,
        );
      },
      home: const MainShell(),
    );
  }
}

class _ZhMaterialDelegate extends LocalizationsDelegate<MaterialLocalizations> {
  const _ZhMaterialDelegate();

  @override
  bool isSupported(Locale locale) => true;

  @override
  Future<MaterialLocalizations> load(Locale locale) =>
      SynchronousFuture(const _ZhMaterialLocalizations());

  @override
  bool shouldReload(_ZhMaterialDelegate old) => false;
}

/// 应用内不使用 Cupertino 文案，仅避免缺少中文委托的告警。
class _CupertinoFallbackDelegate
    extends LocalizationsDelegate<CupertinoLocalizations> {
  const _CupertinoFallbackDelegate();

  @override
  bool isSupported(Locale locale) => true;

  @override
  Future<CupertinoLocalizations> load(Locale locale) =>
      DefaultCupertinoLocalizations.load(locale);

  @override
  bool shouldReload(_CupertinoFallbackDelegate old) => false;
}

/// 本应用用到的系统组件中文文案：日期与时间选择器、文本菜单、读屏标签。
class _ZhMaterialLocalizations extends DefaultMaterialLocalizations {
  const _ZhMaterialLocalizations();

  static const _weekdays = ['一', '二', '三', '四', '五', '六', '日'];

  @override
  String formatYear(DateTime date) => '${date.year}年';
  @override
  String formatMonthYear(DateTime date) => '${date.year}年${date.month}月';
  @override
  String formatMediumDate(DateTime date) =>
      '${date.month}月${date.day}日 周${_weekdays[date.weekday - 1]}';
  @override
  String formatShortDate(DateTime date) =>
      '${date.year}年${date.month}月${date.day}日';
  @override
  String formatFullDate(DateTime date) =>
      '${formatShortDate(date)} 星期${_weekdays[date.weekday - 1]}';
  @override
  String formatShortMonthDay(DateTime date) => '${date.month}月${date.day}日';
  @override
  List<String> get narrowWeekdays =>
      const ['日', '一', '二', '三', '四', '五', '六'];
  @override
  int get firstDayOfWeekIndex => 1;

  @override
  TimeOfDayFormat timeOfDayFormat({bool alwaysUse24HourFormat = false}) =>
      TimeOfDayFormat.HH_colon_mm;
  @override
  String formatTimeOfDay(TimeOfDay timeOfDay,
          {bool alwaysUse24HourFormat = false}) =>
      '${formatHour(timeOfDay)}:${formatMinute(timeOfDay)}';

  @override
  String get selectYearSemanticsLabel => '选择年份';
  @override
  String get datePickerHelpText => '选择日期';
  @override
  String get currentDateLabel => '今天';
  @override
  String get selectedDateLabel => '已选择';
  @override
  String get nextMonthTooltip => '下个月';
  @override
  String get previousMonthTooltip => '上个月';
  @override
  String get timePickerDialHelpText => '选择时间';
  @override
  String get timePickerInputHelpText => '输入时间';
  @override
  String get timePickerHourLabel => '时';
  @override
  String get timePickerMinuteLabel => '分';
  @override
  String get timePickerHourModeAnnouncement => '选择小时';
  @override
  String get timePickerMinuteModeAnnouncement => '选择分钟';
  @override
  String get invalidTimeLabel => '请输入有效的时间';
  @override
  String get dialModeButtonLabel => '切换到表盘';
  @override
  String get inputTimeModeButtonLabel => '切换到键盘输入';

  @override
  String get cancelButtonLabel => '取消';
  @override
  String get okButtonLabel => '确定';
  @override
  String get closeButtonLabel => '关闭';
  @override
  String get copyButtonLabel => '复制';
  @override
  String get cutButtonLabel => '剪切';
  @override
  String get pasteButtonLabel => '粘贴';
  @override
  String get selectAllButtonLabel => '全选';
  @override
  String get lookUpButtonLabel => '查询';
  @override
  String get searchWebButtonLabel => '搜索';
  @override
  String get shareButtonLabel => '分享';
  @override
  String get scanTextButtonLabel => '扫描文字';

  @override
  String get backButtonTooltip => '返回';
  @override
  String get closeButtonTooltip => '关闭';
  @override
  String get moreButtonTooltip => '更多';
  @override
  String get deleteButtonTooltip => '删除';
  @override
  String get dialogLabel => '弹窗';
  @override
  String get alertDialogLabel => '提醒';
  @override
  String get bottomSheetLabel => '底部面板';
  @override
  String get scrimLabel => '遮罩';
  @override
  String scrimOnTapHint(String modalRouteContentName) =>
      '关闭$modalRouteContentName';
  @override
  String get modalBarrierDismissLabel => '关闭';
  @override
  String remainingTextFieldCharacterCount(int remaining) => '还可输入 $remaining 个字';
}
