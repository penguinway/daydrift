import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';

import '../core/theme/soft_island_theme.dart';
import '../models/event_model.dart';
import '../providers/events_provider.dart';
import '../services/notification_service.dart';

/// 新增或编辑纪念日，[event] 为 null 时新增。
class AddEditScreen extends ConsumerStatefulWidget {
  const AddEditScreen({super.key, this.event});

  final EventModel? event;

  @override
  ConsumerState<AddEditScreen> createState() => _AddEditScreenState();
}

class _AddEditScreenState extends ConsumerState<AddEditScreen> {
  late final String _id = widget.event?.id ?? const Uuid().v4();
  late final String _initialName = widget.event?.name ?? '';
  late final DateTime _initialDate =
      DateUtils.dateOnly(widget.event?.date ?? DateTime.now());
  late final bool _initialReminderEnabled =
      widget.event?.reminderEnabled ?? false;
  late final int _initialDaysBefore = widget.event?.reminderDaysBefore ?? 0;
  late final TimeOfDay _initialTime = TimeOfDay(
    hour: widget.event?.reminderHour ?? 8,
    minute: widget.event?.reminderMinute ?? 0,
  );
  late final _nameCtrl = TextEditingController(text: _initialName);
  late DateTime _date = _initialDate;
  late bool _reminderEnabled = _initialReminderEnabled;
  late int _daysBefore = _initialDaysBefore;
  late TimeOfDay _time = _initialTime;
  bool _saving = false;

  bool get _isEditing => widget.event != null;

  bool get _hasChanges =>
      _nameCtrl.text != _initialName ||
      !DateUtils.isSameDay(_date, _initialDate) ||
      _reminderEnabled != _initialReminderEnabled ||
      _daysBefore != _initialDaysBefore ||
      _time != _initialTime;

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    if (_saving) return;
    final first = DateTime(1900);
    final last = DateTime(2100, 12, 31);
    final picked = await showDatePicker(
      context: context,
      initialDate: _date,
      // 已有日期超出常规范围时放宽边界，避免选择器断言失败。
      firstDate: _date.isBefore(first) ? _date : first,
      lastDate: _date.isAfter(last) ? _date : last,
      initialEntryMode: DatePickerEntryMode.calendarOnly,
      helpText: '选择日期，未来的日子会显示为倒数',
    );
    if (picked != null && mounted && !_saving) {
      setState(() => _date = DateUtils.dateOnly(picked));
    }
  }

  Future<void> _pickTime() async {
    if (_saving) return;
    final picked = await showTimePicker(context: context, initialTime: _time);
    if (picked != null && mounted && !_saving) setState(() => _time = picked);
  }

  Future<void> _save() async {
    if (_saving) return;
    final messenger = ScaffoldMessenger.of(context);
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      showIslandToast(messenger, '请给这一天起个名字');
      return;
    }

    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _saving = true);
    final event = EventModel(
      id: _id,
      name: name,
      date: _date,
      reminderEnabled: _reminderEnabled,
      reminderDaysBefore: _daysBefore,
      reminderHour: _time.hour,
      reminderMinute: _time.minute,
    );
    try {
      if (event.reminderEnabled) await NotificationService().requestPermission();
      final notifier = ref.read(eventsProvider.notifier);
      var saved = true;
      if (_isEditing) {
        saved = await notifier.updateEvent(event, from: widget.event!);
      } else {
        await notifier.addEvent(event);
      }
      if (!mounted) return;
      if (!saved) {
        setState(() => _saving = false);
        showIslandToast(messenger, '这个纪念日已被 TA 删除，修改没有保存');
        return;
      }
      showIslandToast(messenger, _isEditing ? '纪念日已保存' : '纪念日已添加');
      IslandFormPage.finishRoute<void>(context);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      showIslandToast(messenger, describeError(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    return IslandFormPage(
      title: _isEditing ? '编辑纪念日' : '新的纪念日',
      saving: _saving,
      isSaving: () => _saving,
      hasUnsavedChanges: () => _hasChanges,
      onSave: _save,
      children: [
        const IslandFieldLabel('名称'),
        TextField(
          controller: _nameCtrl,
          enabled: !_saving,
          readOnly: _saving,
          maxLength: 30,
          decoration: const InputDecoration(hintText: '例如：我们在一起的日子'),
        ),
        const IslandFieldLabel('日期'),
        IslandPickerTile(
          icon: Icons.calendar_today_rounded,
          label: DateFormat('yyyy年M月d日').format(_date),
          onTap: _pickDate,
        ),
        const SizedBox(height: 24),
        IslandCard(
          padding: const EdgeInsets.fromLTRB(20, 10, 14, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              MergeSemantics(
                child: Row(
                  children: [
                    Expanded(
                      child: Text('每年提醒我',
                          style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                              color: t.ink)),
                    ),
                    Switch(
                      value: _reminderEnabled,
                      onChanged: (v) {
                        if (_saving) return;
                        setState(() => _reminderEnabled = v);
                      },
                    ),
                  ],
                ),
              ),
              if (_reminderEnabled) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final days in {0, 1, 3, 7, _daysBefore})
                      ChoiceChip(
                        label: Text(days == 0 ? '仅当天' : '提前 $days 天'),
                        selected: _daysBefore == days,
                        onSelected: (_) {
                          if (_saving) return;
                          setState(() => _daysBefore = days);
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                ActionChip(
                  avatar:
                      Icon(Icons.schedule_rounded, size: 18, color: t.berry),
                  label: Text(MaterialLocalizations.of(context)
                      .formatTimeOfDay(_time, alwaysUse24HourFormat: true)),
                  tooltip: '提醒时间',
                  onPressed: _pickTime,
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// 编辑页骨架。保存期间禁止返回，有未保存内容时离开前先确认。
class IslandFormPage extends StatefulWidget {
  const IslandFormPage({
    super.key,
    required this.title,
    required this.saving,
    required this.onSave,
    required this.children,
    this.isSaving,
    this.hasUnsavedChanges,
  });

  final String title;
  final bool saving;
  final bool Function()? isSaving;
  final bool Function()? hasUnsavedChanges;
  final VoidCallback onSave;
  final List<Widget> children;

  /// 保存成功后关闭当前编辑页对应的路由；若上方已有其他路由，只移除当前编辑页，
  /// 保留上层页面并传递原返回值。
  static void finishRoute<T>(BuildContext context, [T? result]) {
    final route = ModalRoute.of(context);
    if (route == null) {
      Navigator.pop(context, result);
    } else if (route.isCurrent) {
      route.navigator?.pop(result);
    } else if (route.isActive) {
      route.navigator?.removeRoute(route, result);
    }
  }

  /// 处理来自外部（如桌面小组件）的离开请求。
  ///
  /// 返回 `null` 表示该路由与编辑页无关；返回 `true` 表示已关闭，可继续关闭下层路由；
  /// 返回 `false` 表示被拦截（正在保存或用户选择继续编辑），调用方应停止关闭。
  static Future<bool>? handleExternalLeave(Route<dynamic> route) {
    final args = route.settings.arguments;
    if (args is _DiscardDialogToken) {
      return args.form._confirming ?? Future.value(false);
    }
    final form = _IslandFormPageState._activeForms[route];
    return form?._tryLeave();
  }

  @override
  State<IslandFormPage> createState() => _IslandFormPageState();
}

class _DiscardDialogToken {
  const _DiscardDialogToken(this.form);

  final _IslandFormPageState form;
}

class _IslandFormPageState extends State<IslandFormPage> {
  static final _activeForms = <ModalRoute<dynamic>, _IslandFormPageState>{};

  ModalRoute<dynamic>? _route;
  Future<bool>? _confirming;

  bool get _isSaving => widget.isSaving?.call() ?? widget.saving;
  bool get _hasUnsavedChanges => widget.hasUnsavedChanges?.call() ?? false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextRoute = ModalRoute.of(context);
    if (nextRoute != _route) {
      _unregister();
      _route = nextRoute;
      if (nextRoute != null) _activeForms[nextRoute] = this;
    }
  }

  @override
  void dispose() {
    _unregister();
    super.dispose();
  }

  void _unregister() {
    final route = _route;
    if (route != null && identical(_activeForms[route], this)) {
      _activeForms.remove(route);
    }
  }

  Future<bool> _tryLeave([Object? result]) {
    if (!mounted || _isSaving) return Future.value(false);
    if (!_hasUnsavedChanges) {
      final route = _route ?? ModalRoute.of(context);
      if (route == null || route.isCurrent) {
        Navigator.of(context).pop(result);
        return Future.value(true);
      }
      return Future.value(false);
    }
    return _confirmAndPop();
  }

  Future<bool> _confirmAndPop() {
    if (_confirming != null) return _confirming!;
    if (!mounted || _isSaving) return Future.value(false);
    final future = _runConfirmAndPop();
    _confirming = future;
    return future;
  }

  Future<bool> _runConfirmAndPop() async {
    try {
      final route = _route ?? ModalRoute.of(context);
      final discard = await showDialog<bool>(
        context: context,
        routeSettings: RouteSettings(arguments: _DiscardDialogToken(this)),
        builder: (context) => AlertDialog(
          title: const Text('放弃修改？'),
          content: const Text('尚未保存的内容将会丢失。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('继续编辑'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              style: TextButton.styleFrom(
                  foregroundColor: SoftIsland.of(context).danger),
              child: const Text('放弃'),
            ),
          ],
        ),
      );
      if (discard != true || !mounted || _isSaving) return false;
      if (route == null || !route.isCurrent) return false;
      Navigator.of(context).pop();
      return true;
    } finally {
      _confirming = null;
    }
  }

  @override
  Widget build(BuildContext context) => PopScope<Object?>(
        canPop: false,
        onPopInvokedWithResult: (didPop, result) {
          if (didPop) return;
          _tryLeave(result);
        },
        child: IslandCanvas(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            appBar: AppBar(title: Text(widget.title)),
            body: ExcludeFocus(
              excluding: widget.saving,
              child: AbsorbPointer(
                absorbing: widget.saving,
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
                  children: widget.children,
                ),
              ),
            ),
            bottomNavigationBar: SafeArea(
              minimum: const EdgeInsets.fromLTRB(20, 8, 20, 16),
              child: FilledButton(
                key: const ValueKey('save-button'),
                onPressed: widget.saving ? null : widget.onSave,
                child: Text(widget.saving ? '保存中…' : '保存'),
              ),
            ),
          ),
        ),
      );
}

class IslandFieldLabel extends StatelessWidget {
  const IslandFieldLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 16, 4, 8),
        child: Text(text,
            style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: SoftIsland.of(context).inkSoft)),
      );
}

class IslandPickerTile extends StatelessWidget {
  const IslandPickerTile({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.trailing,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    return Material(
      color: t.islandSolid,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: t.hairline),
      ),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        onTap: onTap,
        leading: Icon(icon, size: 20, color: t.berry),
        title: Text(label,
            style: TextStyle(
              fontSize: 16,
              color: t.ink,
              fontFeatures: const [FontFeature.tabularFigures()],
            )),
        trailing:
            trailing ?? Icon(Icons.chevron_right_rounded, color: t.inkSoft),
      ),
    );
  }
}
