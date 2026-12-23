import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';

import '../core/theme/soft_island_theme.dart';
import '../models/wish_model.dart';
import '../providers/wishes_provider.dart';
import '../repositories/shared_sync_repository.dart' show SharedChange;
import '../repositories/wishes_repository.dart';
import '../widgets/wish_card.dart' show WishStatusLabel;
import 'add_edit_screen.dart';

/// 新增或编辑心愿，[wish] 为 null 时新增。
///
/// 本次编辑使心愿达成时，以心愿 ID 作为路由返回值。
class AddEditWishScreen extends ConsumerStatefulWidget {
  const AddEditWishScreen({super.key, this.wish});

  final WishModel? wish;

  @override
  ConsumerState<AddEditWishScreen> createState() => _AddEditWishScreenState();
}

class _AddEditWishScreenState extends ConsumerState<AddEditWishScreen> {
  late final String _id = widget.wish?.id ?? const Uuid().v4();
  late String _initialTitle = widget.wish?.title ?? '';
  late String _initialDesc = widget.wish?.description ?? '';
  late String _initialCategory =
      widget.wish?.category ?? WishesRepository.defaultCategories.first;
  late DateTime? _initialTargetDate = widget.wish?.targetDate;
  late WishStatus _initialStatus = widget.wish?.status ?? WishStatus.todo;
  late final _titleCtrl = TextEditingController(text: _initialTitle);
  late final _descCtrl = TextEditingController(text: _initialDesc);
  late String _category = _initialCategory;
  late DateTime? _targetDate = _initialTargetDate;
  late WishStatus _status = _initialStatus;
  bool _saving = false;

  /// 表单内容的起点，保存时只写入与它不同的部分。
  late WishModel? _original = widget.wish;

  /// 心愿已保存、分类还没保存成功，再次保存时只需补上分类。
  bool _categoryMissing = false;

  bool get _isEditing => widget.wish != null;

  bool get _hasChanges =>
      _titleCtrl.text != _initialTitle ||
      _descCtrl.text != _initialDesc ||
      _category != _initialCategory ||
      !DateUtils.isSameDay(_targetDate, _initialTargetDate) ||
      _status != _initialStatus;

  @override
  void dispose() {
    _titleCtrl.dispose();
    _descCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    if (_saving) return;
    final today = DateUtils.dateOnly(DateTime.now());
    final initial = DateUtils.dateOnly(_targetDate ?? today);
    final last = DateTime(2100, 12, 31);
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      // 原目标日期可能已经过去，或超出上限，边界需包含它，否则选择器断言崩溃。
      firstDate: initial.isBefore(today) ? initial : today,
      lastDate: initial.isAfter(last) ? initial : last,
      initialEntryMode: DatePickerEntryMode.calendarOnly,
      helpText: '选择目标日期',
    );
    if (picked != null && mounted && !_saving) {
      setState(() => _targetDate = DateUtils.dateOnly(picked));
    }
  }

  Future<void> _addCategory() async {
    if (_saving) return;
    final messenger = ScaffoldMessenger.of(context);
    final name = await showIslandInput(context,
        title: '自定义分类', hint: '输入分类名称', maxLength: 10);
    if (name == null || name.isEmpty || !mounted || _saving) return;
    if (!SharedChange.validId(name)) {
      showIslandToast(messenger, '分类名称太长或含有特殊字符，换一个试试');
      return;
    }
    setState(() => _category = name);
  }

  Future<void> _save() async {
    if (_saving) return;
    final messenger = ScaffoldMessenger.of(context);
    final title = _titleCtrl.text.trim();
    if (title.isEmpty) {
      showIslandToast(messenger, '请写下你们的心愿');
      return;
    }

    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _saving = true);
    final description = _descCtrl.text.trim();
    final wish = WishModel(
      id: _id,
      title: title,
      description: description.isEmpty ? null : description,
      category: _category,
      targetDate: _targetDate,
      status: _status,
      createdAt: widget.wish?.createdAt ?? DateTime.now(),
      completedAt: widget.wish?.completedAt,
    );
    // 分类与心愿分开保存，可能只成功一半，失败时据此说明。
    var wishSaved = false;
    var categoryAdded = false;
    try {
      final categories = ref.read(wishCategoriesProvider.notifier);
      final notifier = ref.read(wishesProvider.notifier);
      if (_isEditing) {
        // 先确认心愿还在，避免为已被删除的心愿留下新分类。
        final exists = await notifier.updateWish(wish, from: _original!);
        if (!exists) {
          if (!mounted) return;
          setState(() => _saving = false);
          showIslandToast(messenger, '这个心愿已被 TA 删除，修改没有保存');
          return;
        }
        wishSaved = true;
        // 没改过分类时不添加，对方可能已经换成别的。
        if (_categoryMissing || wish.category != _original?.category) {
          await categories.addCategory(wish.category);
        }
      } else {
        // 先存分类：它可以重复执行，心愿写入失败后重试不会产生重复心愿。
        final known = await categories.loadSettled();
        await categories.addCategory(wish.category);
        categoryAdded = !known.contains(wish.category);
        await notifier.addWish(wish);
      }
      if (!mounted) return;
      showIslandToast(messenger, _isEditing ? '心愿已保存' : '心愿已添加');
      final justCompleted = wish.status == WishStatus.completed &&
          widget.wish?.status != WishStatus.completed;
      IslandFormPage.finishRoute<String>(context, justCompleted ? _id : null);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        if (wishSaved) {
          // 表单内容已经写入，此时离开不算放弃修改。
          _categoryMissing = true;
          _original = wish;
          _initialTitle = _titleCtrl.text;
          _initialDesc = _descCtrl.text;
          _initialCategory = _category;
          _initialTargetDate = _targetDate;
          _initialStatus = _status;
        }
      });
      final reason = describeError(e);
      showIslandToast(
        messenger,
        wishSaved
            ? '心愿已保存，但分类「${wish.category}」没有保存。$reason'
            : categoryAdded
            ? '分类「${wish.category}」已保存，但心愿没有保存。$reason'
            : reason,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final categories = {
      ...ref.watch(wishCategoriesProvider).valueOrNull ??
          WishesRepository.defaultCategories,
      _category,
    };
    final target = _targetDate;
    return IslandFormPage(
      title: _isEditing ? '编辑心愿' : '新的心愿',
      saving: _saving,
      isSaving: () => _saving,
      hasUnsavedChanges: () => _hasChanges,
      onSave: _save,
      children: [
        const IslandFieldLabel('心愿'),
        TextField(
          controller: _titleCtrl,
          enabled: !_saving,
          readOnly: _saving,
          maxLength: 30,
          decoration: const InputDecoration(hintText: '例如：一起去看极光'),
        ),
        const IslandFieldLabel('备注（可选）'),
        TextField(
          controller: _descCtrl,
          enabled: !_saving,
          readOnly: _saving,
          minLines: 2,
          maxLines: 5,
          maxLength: 500,
          decoration: const InputDecoration(hintText: '补充一点细节'),
        ),
        const IslandFieldLabel('分类'),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final category in categories)
              ChoiceChip(
                label: Text(category),
                selected: _category == category,
                onSelected: (_) {
                  if (_saving) return;
                  setState(() => _category = category);
                },
              ),
            ActionChip(label: const Text('+ 自定义'), onPressed: _addCategory),
          ],
        ),
        const IslandFieldLabel('目标日期（可选）'),
        IslandPickerTile(
          icon: Icons.calendar_today_rounded,
          label: target == null
              ? '选择日期'
              : DateFormat('yyyy年M月d日').format(target),
          onTap: _pickDate,
          trailing: target == null
              ? null
              : IconButton(
                  tooltip: '清除日期',
                  onPressed: () {
                    if (_saving) return;
                    setState(() => _targetDate = null);
                  },
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
        ),
        if (_isEditing) ...[
          const IslandFieldLabel('状态'),
          IslandSegmented(
            options: {
              for (final status in WishStatus.values) status: status.label,
            },
            value: _status,
            onChanged: (status) {
              if (_saving) return;
              setState(() => _status = status);
            },
          ),
        ],
      ],
    );
  }
}
