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
  late final _nameCtrl = TextEditingController(text: widget.event?.name);
  late DateTime _date =
      DateUtils.dateOnly(widget.event?.date ?? DateTime.now());
  late bool _reminderEnabled = widget.event?.reminderEnabled ?? false;
  late int _daysBefore = widget.event?.reminderDaysBefore ?? 0;
  late TimeOfDay _time = TimeOfDay(
    hour: widget.event?.reminderHour ?? 8,
    minute: widget.event?.reminderMinute ?? 0,
  );
  bool _saving = false;

  bool get _isEditing => widget.event != null;

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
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
    if (picked != null && mounted) setState(() => _date = picked);
  }

  Future<void> _pickTime() async {
    final picked = await showTimePicker(context: context, initialTime: _time);
    if (picked != null && mounted) setState(() => _time = picked);
  }

  Future<void> _save() async {
    if (_saving) return;
    final messenger = ScaffoldMessenger.of(context);
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      showIslandToast(messenger, '请给这一天起个名字');
      return;
    }

    setState(() => _saving = true);
    try {
      if (_reminderEnabled) await NotificationService().requestPermission();
      final event = EventModel(
        id: _id,
        name: name,
        date: _date,
        reminderEnabled: _reminderEnabled,
        reminderDaysBefore: _daysBefore,
        reminderHour: _time.hour,
        reminderMinute: _time.minute,
      );
      final notifier = ref.read(eventsProvider.notifier);
      await (_isEditing
          ? notifier.updateEvent(event)
          : notifier.addEvent(event));
      if (!mounted) return;
      showIslandToast(messenger, _isEditing ? '纪念日已保存' : '纪念日已添加');
      Navigator.pop(context);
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
      onSave: _save,
      children: [
        const IslandFieldLabel('名称'),
        TextField(
          controller: _nameCtrl,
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
                      onChanged: (v) => setState(() => _reminderEnabled = v),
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
                        onSelected: (_) => setState(() => _daysBefore = days),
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

/// 编辑页骨架。保存期间禁止返回，避免结果落到别的页面上。
class IslandFormPage extends StatelessWidget {
  const IslandFormPage({
    super.key,
    required this.title,
    required this.saving,
    required this.onSave,
    required this.children,
  });

  final String title;
  final bool saving;
  final VoidCallback onSave;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: !saving,
        child: IslandCanvas(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            appBar: AppBar(title: Text(title)),
            body: ListView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
              children: children,
            ),
            bottomNavigationBar: SafeArea(
              minimum: const EdgeInsets.fromLTRB(20, 8, 20, 16),
              child: FilledButton(
                key: const ValueKey('save-button'),
                onPressed: saving ? null : onSave,
                child: Text(saving ? '保存中…' : '保存'),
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
