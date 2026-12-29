// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../domain/task_item.dart';
import '../providers/tasks_screen_providers.dart';

/// Short day name relative to [now]: Today, Tomorrow, Yesterday, a weekday
/// within the coming week, otherwise a date (with the year when it differs).
String taskDayLabel(BuildContext context, DateTime value, DateTime now) {
  final l10n = AppLocalizations.of(context)!;
  final locale = Localizations.localeOf(context).toString();
  final day = localDay(value);
  final today = localDay(now);
  final difference = DateTime.utc(
    day.year,
    day.month,
    day.day,
  ).difference(DateTime.utc(today.year, today.month, today.day)).inDays;
  if (difference == 0) return l10n.today;
  if (difference == 1) return l10n.runtimeTasksTomorrow;
  if (difference == -1) return l10n.yesterday;
  if (difference > 1 && difference < 7) {
    return DateFormat.EEEE(locale).format(day);
  }
  if (day.year == today.year) return DateFormat.MMMEd(locale).format(day);
  return DateFormat.yMMMd(locale).format(day);
}

/// Wall-clock time in the user's 12/24-hour preference.
String taskTimeLabel(BuildContext context, DateTime value) =>
    MaterialLocalizations.of(context).formatTimeOfDay(
      TimeOfDay.fromDateTime(value.toLocal()),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );

/// The due label of a task: "Today", "Tomorrow · 14:30", "Mon, Oct 6".
String taskDueLabel(BuildContext context, TaskItem task, DateTime now) {
  final due = taskLocalDue(task.dueAt, task.allDay)!;
  final day = taskDayLabel(context, due, now);
  if (task.allDay) return day;
  return '$day · ${taskTimeLabel(context, due)}';
}

/// A reminder or due moment as "Tomorrow · 09:00".
String taskMomentLabel(BuildContext context, DateTime value, DateTime now) =>
    '${taskDayLabel(context, value, now)} · ${taskTimeLabel(context, value)}';

/// Localized priority name.
String taskPriorityLabel(AppLocalizations l10n, TaskPriority priority) =>
    switch (priority) {
      TaskPriority.none => l10n.runtimeTasksPriorityNone,
      TaskPriority.low => l10n.runtimeTasksPriorityLow,
      TaskPriority.medium => l10n.runtimeTasksPriorityMedium,
      TaskPriority.high => l10n.runtimeTasksPriorityHigh,
    };

/// Heading of one section on the Tasks screen.
String taskSectionLabel(
  BuildContext context,
  TaskSection section,
  DateTime now,
) {
  final l10n = AppLocalizations.of(context)!;
  return switch (section.kind) {
    TaskSectionKind.overdue => l10n.runtimeTasksSectionOverdue,
    TaskSectionKind.today => l10n.today,
    TaskSectionKind.tomorrow => l10n.runtimeTasksTomorrow,
    TaskSectionKind.day => taskDayLabel(context, section.day!, now),
    TaskSectionKind.later => l10n.runtimeTasksSectionLater,
    TaskSectionKind.noDate => l10n.runtimeTasksSectionNoDate,
    TaskSectionKind.done => l10n.runtimeTasksSectionCompleted,
  };
}

/// User-facing text for a [TaskBatchOutcome.error] code.
String taskErrorMessage(AppLocalizations l10n, String? code) => switch (code) {
  'task_title_invalid' => l10n.runtimeTasksErrorTitle,
  'task_reminder_invalid' => l10n.runtimeTasksErrorReminderAfterDue,
  'task_reminder_time_invalid' => l10n.runtimeTasksErrorReminderTime,
  'task_reminder_unavailable' => l10n.runtimeTasksRemindersUnavailable,
  'task_not_found' => l10n.runtimeTasksErrorMissing,
  'tasks_committed_reminder_failed' => l10n.runtimeTasksReminderNotSet,
  _ => l10n.runtimeTasksErrorSave,
};
