// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/circular_icon_button.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../../shared/widgets/open_rail/kit/pill_segmented.dart';
import '../../../../shared/widgets/open_rail/kit/sheet_header.dart';
import '../../../../shared/widgets/open_rail/open_rail_switch.dart';
import '../../../chat/presentation/providers/chat_providers.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../data/tasks_providers.dart';
import '../../domain/task_item.dart';
import '../providers/tasks_screen_providers.dart';
import '../task_actions.dart';
import 'task_labels.dart';

/// Start and end inset of the editor's fields, matching the sheet header.
const double _sheetInset = 20;

/// Opens the task editor: a bottom sheet on phones, a dialog on desktop.
///
/// [task] null creates a task, due [initialDue] (all day) when given.
Future<void> showTaskEditor(
  BuildContext context, {
  TaskItem? task,
  DateTime? initialDue,
}) {
  return showAppSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (_) => TaskEditorSheet(task: task, initialDue: initialDue),
  );
}

/// Add or edit one task: title, notes, due date and time, priority and a
/// reminder through the device's reminder service.
class TaskEditorSheet extends ConsumerStatefulWidget {
  /// Creates the editor.
  const TaskEditorSheet({super.key, this.task, this.initialDue});

  /// The task being edited, or null for a new one.
  final TaskItem? task;

  /// Due day preset for a new task (the Today list presets today).
  final DateTime? initialDue;

  /// Key of the title field.
  static const titleKey = ValueKey('runtimeTasks.editor.title');

  /// Key of the notes field.
  static const notesKey = ValueKey('runtimeTasks.editor.notes');

  /// Key of the Save action.
  static const saveKey = ValueKey('runtimeTasks.editor.save');

  /// Key of the Delete action.
  static const deleteKey = ValueKey('runtimeTasks.editor.delete');

  /// Key of the reminder switch.
  static const reminderKey = ValueKey('runtimeTasks.editor.reminder');

  /// Key of the due-date chip.
  static const dateKey = ValueKey('runtimeTasks.editor.date');

  @override
  ConsumerState<TaskEditorSheet> createState() => _TaskEditorSheetState();
}

class _TaskEditorSheetState extends ConsumerState<TaskEditorSheet> {
  late final TextEditingController _title;
  late final TextEditingController _notes;
  DateTime? _due;
  bool _allDay = true;
  TaskPriority _priority = TaskPriority.none;
  DateTime? _remindAt;
  bool _saving = false;

  bool get _editing => widget.task != null;

  @override
  void initState() {
    super.initState();
    final task = widget.task;
    _title = TextEditingController(text: task?.title ?? '');
    _notes = TextEditingController(text: task?.notes ?? '');
    _title.addListener(_onTitleChanged);
    if (task != null) {
      _due = taskLocalDue(task.dueAt, task.allDay);
      _allDay = task.dueAt == null || task.allDay;
      _priority = task.priority;
      _remindAt = task.remindAt?.toLocal();
    } else if (widget.initialDue case final day?) {
      _due = localDay(day);
    }
  }

  @override
  void dispose() {
    _title.removeListener(_onTitleChanged);
    _title.dispose();
    _notes.dispose();
    super.dispose();
  }

  void _onTitleChanged() {
    if (mounted) setState(() {});
  }

  DateTime get _now => ref.read(chatNowProvider);

  /// The latest moment a reminder may take: the due time, or the end of an
  /// all-day task's day.
  DateTime? get _reminderLimit {
    final due = _due;
    if (due == null) return null;
    return _allDay ? DateTime(due.year, due.month, due.day, 23, 59) : due;
  }

  bool _reminderFits(DateTime value) {
    final limit = _reminderLimit;
    return limit != null && value.isAfter(_now) && !value.isAfter(limit);
  }

  /// A sensible first reminder: the due time, or 09:00 on an all-day task's
  /// day, else an hour from now when that still falls before it is due.
  DateTime? _defaultReminder() {
    final due = _due;
    if (due == null) return null;
    final preferred = _allDay ? DateTime(due.year, due.month, due.day, 9) : due;
    if (_reminderFits(preferred)) return preferred;
    final soon = _now.add(const Duration(hours: 1));
    final rounded = DateTime(
      soon.year,
      soon.month,
      soon.day,
      soon.hour,
      (soon.minute ~/ 5 + 1) * 5,
    );
    return _reminderFits(rounded) ? rounded : null;
  }

  void _afterDueChanged() {
    final remind = _remindAt;
    if (remind != null && !_reminderFits(remind)) {
      _remindAt = _defaultReminder();
    }
  }

  Future<void> _pickDate() async {
    final now = _now;
    final initial = _due ?? localDay(now);
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(now.year - 5),
      lastDate: DateTime(now.year + 10),
    );
    if (picked == null || !mounted) return;
    setState(() {
      final previous = _due;
      _due = _allDay || previous == null
          ? DateTime(picked.year, picked.month, picked.day)
          : DateTime(
              picked.year,
              picked.month,
              picked.day,
              previous.hour,
              previous.minute,
            );
      _afterDueChanged();
    });
  }

  Future<void> _pickTime() async {
    final due = _due;
    if (due == null) return;
    final picked = await showTimePicker(
      context: context,
      initialTime: _allDay
          ? const TimeOfDay(hour: 9, minute: 0)
          : TimeOfDay.fromDateTime(due),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _allDay = false;
      _due = DateTime(due.year, due.month, due.day, picked.hour, picked.minute);
      _afterDueChanged();
    });
  }

  void _clearTime() {
    final due = _due;
    if (due == null) return;
    setState(() {
      _allDay = true;
      _due = DateTime(due.year, due.month, due.day);
      _afterDueChanged();
    });
  }

  void _clearDue() => setState(() {
    _due = null;
    _allDay = true;
    _remindAt = null;
  });

  Future<void> _pickReminder() async {
    final current = _remindAt ?? _defaultReminder();
    final due = _due;
    if (current == null || due == null) return;
    final first = localDay(_now);
    final last = localDay(due);
    if (!_reminderLimit!.isAfter(_now)) {
      await _showInvalidReminder(current);
      return;
    }
    final currentDay = localDay(current);
    final initial = currentDay.isBefore(first)
        ? first
        : currentDay.isAfter(last)
        ? last
        : currentDay;
    final date = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: first,
      lastDate: last,
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(current),
    );
    if (time == null || !mounted) return;
    final chosen = DateTime(
      date.year,
      date.month,
      date.day,
      time.hour,
      time.minute,
    );
    if (!_reminderFits(chosen)) {
      await _showInvalidReminder(chosen);
      return;
    }
    setState(() => _remindAt = chosen);
  }

  Future<void> _showInvalidReminder(DateTime chosen) async {
    AppLogger.instance.event(
      LogEvents.agentRuntimeTaskInputBlocked,
      fields: {
        'reason': LogValue.token('reminder_outside_window'),
        'errorCode': LogValue.errorCode(AppErrorCode.operationInvalidArgument),
        'errorRuntimeType': LogValue.errorType(ArgumentError()),
      },
    );
    final l10n = AppLocalizations.of(context)!;
    await showAppDialog<void>(
      context: context,
      builder: (dialogContext) => AppDialog(
        title: l10n.runtimeTasksReminderInvalidTitle,
        body: Text(
          chosen.isAfter(_now)
              ? l10n.runtimeTasksErrorReminderAfterDue
              : l10n.runtimeTasksErrorReminderTime,
          style: AppTypography.supporting.copyWith(
            color: dialogContext.chroma.textSecondary,
          ),
        ),
        actions: [
          AppDialogButton(
            label: l10n.close,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => Navigator.pop(dialogContext),
          ),
        ],
      ),
    );
  }

  List<TaskOperation> _operations() {
    final title = _title.text.trim();
    final notes = _notes.text.trim();
    final task = widget.task;
    if (task == null) {
      return [
        TaskCreate(
          title: title,
          notes: notes.isEmpty ? null : notes,
          dueAt: _due,
          allDay: _due != null && _allDay,
          priority: _priority,
          remindAt: _remindAt,
        ),
      ];
    }
    final previousRemind = task.remindAt?.toLocal();
    final reminderChanged = _remindAt != previousRemind;
    return [
      TaskUpdate(
        uuid: task.uuid,
        title: title,
        notes: notes,
        dueAt: _due,
        clearDue: _due == null,
        allDay: _due != null && _allDay,
        priority: _priority,
        // An unchanged reminder is left alone, so a task whose reminder
        // already fired stays editable.
        remindAt: reminderChanged ? _remindAt : null,
        clearRemind: reminderChanged && _remindAt == null,
      ),
    ];
  }

  Future<void> _save() async {
    if (_saving || _title.text.trim().isEmpty) return;
    setState(() => _saving = true);
    final outcome = await applyUserTaskOperations(
      context,
      ref,
      _operations(),
      action: _editing ? 'update' : 'create',
    );
    if (!mounted) return;
    setState(() => _saving = false);
    if (outcome != null) Navigator.of(context).pop();
  }

  Future<void> _delete() async {
    final task = widget.task;
    if (task == null) return;
    final confirmed = await confirmTaskDelete(context, task);
    if (!confirmed || !mounted) return;
    setState(() => _saving = true);
    final outcome = await applyUserTaskOperations(context, ref, [
      TaskDelete(task.uuid),
    ], action: 'delete');
    if (!mounted) return;
    setState(() => _saving = false);
    if (outcome != null) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final now = ref.watch(chatNowProvider);
    final remindersSupported = ref.watch(taskRemindersSupportedProvider);
    final due = _due;
    final remind = _remindAt;
    final sourceId = widget.task?.sourceConversationId;
    final canSave = !_saving && _title.text.trim().isNotEmpty;

    final String reminderSubtitle;
    if (!remindersSupported) {
      reminderSubtitle = l10n.runtimeTasksRemindersUnavailable;
    } else if (due == null) {
      reminderSubtitle = l10n.runtimeTasksReminderNeedsDate;
    } else if (remind != null) {
      reminderSubtitle = taskMomentLabel(context, remind, now);
    } else if (_defaultReminder() == null) {
      reminderSubtitle = l10n.runtimeTasksReminderPast;
    } else {
      reminderSubtitle = l10n.runtimeTasksReminderOff;
    }
    final reminderEnabled =
        remindersSupported &&
        due != null &&
        (remind != null || _defaultReminder() != null);

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SingleChildScrollView(
        padding: const EdgeInsets.only(bottom: AppSpacing.l),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            OpenRailSheetHeader(
              title: _editing
                  ? l10n.runtimeTasksEditTitle
                  : l10n.runtimeTasksNewTitle,
              closeLabel: l10n.close,
              onClose: () => Navigator.of(context).pop(),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: _sheetInset),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _TaskField(
                    key: TaskEditorSheet.titleKey,
                    controller: _title,
                    label: l10n.runtimeTasksFieldTitle,
                    hint: l10n.runtimeTasksFieldTitleHint,
                    autofocus: !_editing,
                    maxLines: 3,
                    submitOnEnter: true,
                    maxLength: 500,
                    onSubmitted: (_) => _save(),
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _TaskField(
                    key: TaskEditorSheet.notesKey,
                    controller: _notes,
                    label: l10n.runtimeTasksFieldNotes,
                    hint: l10n.runtimeTasksFieldNotesHint,
                    minLines: 2,
                    maxLines: 6,
                  ),
                  _Label(l10n.runtimeTasksDue),
                  Wrap(
                    spacing: AppSpacing.s,
                    runSpacing: AppSpacing.s,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      PillChip(
                        key: TaskEditorSheet.dateKey,
                        icon: AppIcons.calendarToday,
                        label: due == null
                            ? l10n.runtimeTasksAddDate
                            : taskDayLabel(context, due, now),
                        on: due != null,
                        onTap: _saving ? null : _pickDate,
                      ),
                      if (due != null)
                        PillChip(
                          icon: AppIcons.schedule,
                          label: _allDay
                              ? l10n.runtimeTasksAddTime
                              : taskTimeLabel(context, due),
                          on: !_allDay,
                          onTap: _saving ? null : _pickTime,
                        ),
                      if (due != null && !_allDay)
                        PillChip(
                          icon: AppIcons.calendarViewWeek,
                          label: l10n.runtimeTasksAllDay,
                          onTap: _saving ? null : _clearTime,
                        ),
                      if (due != null)
                        CircularIconButton(
                          icon: AppIcons.close,
                          tooltip: l10n.runtimeTasksClearDate,
                          onPressed: _saving ? null : _clearDue,
                        ),
                    ],
                  ),
                  _Label(l10n.runtimeTasksPriority),
                  PillSegmented<TaskPriority>(
                    segments: [
                      for (final priority in TaskPriority.values)
                        PillSegment(
                          value: priority,
                          label: taskPriorityLabel(l10n, priority),
                        ),
                    ],
                    value: _priority,
                    onChanged: (value) => setState(() => _priority = value),
                  ),
                  _Label(l10n.runtimeTasksReminder),
                  _ReminderRow(
                    title: l10n.runtimeTasksRemindMe,
                    subtitle: reminderSubtitle,
                    value: remind != null,
                    onChanged: !reminderEnabled || _saving
                        ? null
                        : (on) => setState(
                            () => _remindAt = on ? _defaultReminder() : null,
                          ),
                    onEditTime: remind == null || _saving
                        ? null
                        : _pickReminder,
                    editLabel: l10n.runtimeTasksChangeReminder,
                  ),
                  if (sourceId != null) ...[
                    const SizedBox(height: AppSpacing.m),
                    _SourceChatCard(conversationId: sourceId),
                  ],
                ],
              ),
            ),
            // Open Rail sheet actions: Delete at the start, then Cancel and
            // the primary action at the end; the row wraps when it must.
            Padding(
              padding: const EdgeInsets.fromLTRB(
                _sheetInset,
                AppSpacing.l,
                _sheetInset,
                0,
              ),
              child: Row(
                children: [
                  if (_editing)
                    IntrinsicWidth(
                      child: AppDialogButton(
                        key: TaskEditorSheet.deleteKey,
                        label: l10n.delete,
                        icon: AppIcons.deleteOutline,
                        variant: AppDialogButtonVariant.ghost,
                        onPressed: _saving ? null : _delete,
                      ),
                    ),
                  Expanded(
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: AppSpacing.s,
                      runSpacing: AppSpacing.s,
                      children: [
                        IntrinsicWidth(
                          child: AppDialogButton(
                            label: l10n.cancel,
                            variant: AppDialogButtonVariant.ghost,
                            onPressed: () => Navigator.of(context).pop(),
                          ),
                        ),
                        IntrinsicWidth(
                          child: AppDialogButton(
                            key: TaskEditorSheet.saveKey,
                            label: _editing ? l10n.save : l10n.runtimeTasksAdd,
                            onPressed: canSave ? _save : null,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Asks before deleting [task]. Returns whether the user confirmed.
Future<bool> confirmTaskDelete(BuildContext context, TaskItem task) async {
  final l10n = AppLocalizations.of(context)!;
  final confirmed = await showAppDialog<bool>(
    context: context,
    builder: (dialogContext) => AppDialog(
      icon: AppIcons.deleteOutline,
      iconColor: dialogContext.chroma.danger,
      title: l10n.runtimeTasksDeleteTitle,
      body: Text(
        l10n.runtimeTasksDeleteBody(task.title),
        style: AppTypography.supporting.copyWith(
          color: dialogContext.chroma.textSecondary,
          fontSize: 14,
          height: 1.5,
        ),
      ),
      actions: [
        AppDialogButton(
          label: l10n.cancel,
          variant: AppDialogButtonVariant.ghost,
          onPressed: () => Navigator.pop(dialogContext, false),
        ),
        AppDialogButton(
          label: l10n.delete,
          variant: AppDialogButtonVariant.destructive,
          onPressed: () => Navigator.pop(dialogContext, true),
        ),
      ],
    ),
  );
  return confirmed == true;
}

class _Label extends StatelessWidget {
  const _Label(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.l, bottom: AppSpacing.s),
      child: Text(
        text.toUpperCase(),
        style: AppTypography.sectionHeader.copyWith(
          color: context.chroma.textTertiary,
        ),
      ),
    );
  }
}

class _TaskField extends StatefulWidget {
  const _TaskField({
    super.key,
    required this.controller,
    required this.label,
    required this.hint,
    this.autofocus = false,
    this.minLines = 1,
    this.maxLines = 1,
    this.maxLength,
    this.onSubmitted,
    this.submitOnEnter = false,
  });

  final TextEditingController controller;
  final bool submitOnEnter;
  final String label;
  final String hint;
  final bool autofocus;
  final int minLines;
  final int maxLines;
  final int? maxLength;
  final ValueChanged<String>? onSubmitted;

  @override
  State<_TaskField> createState() => _TaskFieldState();
}

class _TaskFieldState extends State<_TaskField> {
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocus);
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocus);
    _focus.dispose();
    super.dispose();
  }

  void _onFocus() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final multiline = widget.maxLines > 1 && !widget.submitOnEnter;
    return AnimatedContainer(
      duration: AppMotion.accessible(context, AppMotion.fast),
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.m,
        vertical: AppSpacing.m,
      ),
      decoration: BoxDecoration(
        color: chroma.surfaceRaised,
        borderRadius: AppRadius.rS,
        border: Border.all(
          color: _focus.hasFocus ? chroma.accent : chroma.borderSubtle,
        ),
      ),
      child: Semantics(
        label: widget.label,
        textField: true,
        child: TextField(
          controller: widget.controller,
          focusNode: _focus,
          autofocus: widget.autofocus,
          minLines: widget.minLines,
          maxLines: widget.maxLines,
          maxLength: widget.maxLength,
          keyboardType: multiline
              ? TextInputType.multiline
              : TextInputType.text,
          textInputAction: multiline
              ? TextInputAction.newline
              : TextInputAction.done,
          textCapitalization: TextCapitalization.sentences,
          onSubmitted: widget.onSubmitted,
          cursorColor: chroma.accent,
          style: AppTypography.controlValue.copyWith(
            color: chroma.textPrimary,
            fontSize: 14,
            height: 1.4,
          ),
          decoration: InputDecoration(
            isCollapsed: true,
            contentPadding: EdgeInsets.zero,
            border: InputBorder.none,
            enabledBorder: InputBorder.none,
            focusedBorder: InputBorder.none,
            filled: false,
            counterText: '',
            hintText: widget.hint,
            hintStyle: AppTypography.controlValue.copyWith(
              color: chroma.textDisabled,
              fontSize: 14,
              height: 1.4,
            ),
          ),
        ),
      ),
    );
  }
}

class _ReminderRow extends StatelessWidget {
  const _ReminderRow({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
    required this.onEditTime,
    required this.editLabel,
  });

  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final VoidCallback? onEditTime;
  final String editLabel;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final enabled = onChanged != null;
    return Container(
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.m,
        AppSpacing.xs,
        AppSpacing.xs,
        AppSpacing.xs,
      ),
      decoration: BoxDecoration(
        color: chroma.surfaceRaised,
        borderRadius: AppRadius.rS,
        border: Border.all(color: chroma.borderSubtle),
      ),
      child: Row(
        children: [
          Icon(
            AppIcons.notifications,
            size: 18,
            color: value ? chroma.accentInk : chroma.textTertiary,
          ),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: AppTypography.settingsTitle.copyWith(
                    color: enabled ? chroma.textPrimary : chroma.textDisabled,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: AppTypography.supporting.copyWith(
                    color: value ? chroma.accentInk : chroma.textTertiary,
                  ),
                ),
              ],
            ),
          ),
          if (onEditTime != null)
            CircularIconButton(
              icon: AppIcons.editOutlined,
              tooltip: editLabel,
              onPressed: onEditTime,
            ),
          OpenRailSwitch(
            key: TaskEditorSheet.reminderKey,
            value: value,
            onChanged: onChanged,
            semanticLabel: title,
          ),
        ],
      ),
    );
  }
}

class _SourceChatCard extends ConsumerWidget {
  const _SourceChatCard({required this.conversationId});

  final int conversationId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final title = ref
        .watch(liveConversationProvider(conversationId))
        .whenOrNull(data: (conversation) => conversation?.title)
        ?.trim();
    return Container(
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.m,
        AppSpacing.xs,
        AppSpacing.xs,
        AppSpacing.xs,
      ),
      decoration: BoxDecoration(
        color: chroma.accentContainer,
        borderRadius: AppRadius.rS,
        border: Border.all(color: chroma.accentBorder),
      ),
      child: Row(
        children: [
          Icon(AppIcons.autoAwesome, size: 18, color: chroma.accentInk),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Text(
              title == null || title.isEmpty
                  ? l10n.runtimeTasksMadeByAgent
                  : l10n.runtimeTasksMadeByAgentIn(title),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.supporting.copyWith(
                color: chroma.textPrimary,
              ),
            ),
          ),
          Interactive(
            style: InteractiveStyle.action,
            semanticLabel: l10n.runtimeTasksOpenSourceChat,
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.s),
            onTap: () {
              // The sheet's context dies with the pop; the router outlives it.
              final router = GoRouter.of(context);
              Navigator.of(context).pop();
              unawaited(router.push<void>(ChatRoute(conversationId).location));
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: AppLayout.hitTarget),
              child: Center(
                widthFactor: 1,
                child: Text(
                  l10n.runtimeTasksOpenSourceChat,
                  style: AppTypography.pillLabel.copyWith(
                    color: chroma.accentInk,
                    fontWeight: FontWeight.w600,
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
