// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/tasks_providers.dart';
import '../../domain/task_item.dart';

/// The three lists the Tasks screen switches between.
enum TasksView {
  /// Open tasks that are overdue or due today.
  today,

  /// Open tasks due after today, then open tasks with no date.
  upcoming,

  /// Completed tasks, most recent first.
  done,
}

/// How a group of tasks on the Tasks screen is headed.
enum TaskSectionKind {
  /// Open and due before today.
  overdue,

  /// Open and due today.
  today,

  /// Open and due tomorrow.
  tomorrow,

  /// Open and due on one named day within the coming week.
  day,

  /// Open and due more than a week out.
  later,

  /// Open with no due date.
  noDate,

  /// Completed.
  done,
}

/// One headed group of tasks.
class TaskSection {
  /// Creates a section.
  const TaskSection(this.kind, this.tasks, {this.day});

  /// What the heading says.
  final TaskSectionKind kind;

  /// The calendar day of a [TaskSectionKind.day] section.
  final DateTime? day;

  /// The tasks in display order.
  final List<TaskItem> tasks;
}

/// Start of the local calendar day holding [value].
DateTime localDay(DateTime value) {
  final local = value.toLocal();
  return DateTime(local.year, local.month, local.day);
}

/// Whether an open [task] is due before the start of [now]'s day, or at a
/// time already past today.
bool isTaskOverdue(TaskItem task, DateTime now) {
  final due = taskLocalDue(task.dueAt, task.allDay);
  if (due == null || task.status != TaskStatus.open) return false;
  if (task.allDay) return localDay(due).isBefore(localDay(now));
  return due.isBefore(now);
}

/// Due local day, all-day/time, priority, creation and stable row identity.
int compareOpenTasks(TaskItem a, TaskItem b) =>
    TaskCursor.from(a).compareTo(TaskCursor.from(b));

/// Splits tasks into the headed sections [view] shows at [now].
///
/// Pure, so the grouping is pinned by unit tests rather than goldens.
List<TaskSection> taskSections({
  required TasksView view,
  required List<TaskItem> open,
  required List<TaskItem> done,
  required DateTime now,
}) {
  final today = localDay(now);
  final tomorrow = DateTime(today.year, today.month, today.day + 1);
  final weekEnd = DateTime(today.year, today.month, today.day + 7);
  final sorted = [...open]..sort(compareOpenTasks);
  switch (view) {
    case TasksView.today:
      final overdue = <TaskItem>[];
      final dueToday = <TaskItem>[];
      for (final task in sorted) {
        final due = taskLocalDue(task.dueAt, task.allDay);
        if (due == null) continue;
        if (isTaskOverdue(task, now)) {
          overdue.add(task);
        } else if (localDay(due) == today) {
          dueToday.add(task);
        }
      }
      return [
        if (overdue.isNotEmpty) TaskSection(TaskSectionKind.overdue, overdue),
        if (dueToday.isNotEmpty) TaskSection(TaskSectionKind.today, dueToday),
      ];
    case TasksView.upcoming:
      final byDay = <DateTime, List<TaskItem>>{};
      final later = <TaskItem>[];
      final noDate = <TaskItem>[];
      for (final task in sorted) {
        final due = taskLocalDue(task.dueAt, task.allDay);
        if (due == null) {
          noDate.add(task);
          continue;
        }
        final day = localDay(due);
        if (!day.isAfter(today)) continue;
        if (day.isBefore(weekEnd)) {
          byDay.putIfAbsent(day, () => []).add(task);
        } else {
          later.add(task);
        }
      }
      final days = byDay.keys.toList()..sort();
      return [
        for (final day in days)
          TaskSection(
            day == tomorrow ? TaskSectionKind.tomorrow : TaskSectionKind.day,
            byDay[day]!,
            day: day,
          ),
        if (later.isNotEmpty) TaskSection(TaskSectionKind.later, later),
        if (noDate.isNotEmpty) TaskSection(TaskSectionKind.noDate, noDate),
      ];
    case TasksView.done:
      final completed = [...done]
        ..sort(
          (a, b) => (b.completedAt ?? b.updatedAt).compareTo(
            a.completedAt ?? a.updatedAt,
          ),
        );
      return [
        if (completed.isNotEmpty) TaskSection(TaskSectionKind.done, completed),
      ];
  }
}

/// How many open tasks are overdue or due today; the navigation badge.
int todayTaskCount(List<TaskItem> open, DateTime now) {
  final today = localDay(now);
  return open.where((task) {
    final due = taskLocalDue(task.dueAt, task.allDay);
    return due != null && (isTaskOverdue(task, now) || localDay(due) == today);
  }).length;
}

/// Open tasks, live: the agent's `tasks` tool writes the same table.
final openTasksProvider = StreamProvider.autoDispose<List<TaskItem>>((ref) {
  return ref
      .watch(tasksRepositoryProvider)
      .watch(filter: const TaskListFilter(status: TaskStatus.open, limit: 500));
});

/// Completed tasks, live.
final doneTasksProvider = StreamProvider.autoDispose<List<TaskItem>>((ref) {
  return ref
      .watch(tasksRepositoryProvider)
      .watch(filter: const TaskListFilter(status: TaskStatus.done, limit: 500));
});

/// SQL eligibility for one screen view, before a bounded keyset page.
TaskListFilter taskViewFilter(
  TasksView view,
  DateTime day, {
  TaskCursor? after,
}) {
  final tomorrow = DateTime(day.year, day.month, day.day + 1);
  return TaskListFilter(
    status: view == TasksView.done ? TaskStatus.done : TaskStatus.open,
    dueFrom: view == TasksView.upcoming ? tomorrow : null,
    dueUntil: view == TasksView.today ? tomorrow : null,
    includeUndated: view == TasksView.upcoming,
    after: after,
    limit: 50,
  );
}

/// Only the current page is materialized; previous boundaries are UI state.
final taskPageProvider = StreamProvider.autoDispose
    .family<TaskPage, ({TasksView view, DateTime day, TaskCursor? after})>((
      ref,
      request,
    ) {
      return ref
          .watch(tasksRepositoryProvider)
          .watchPage(
            filter: taskViewFilter(
              request.view,
              request.day,
              after: request.after,
            ),
          );
    });

/// The complete Today badge cohort, independent of the current screen page.
final todayTasksCountProvider = StreamProvider.autoDispose
    .family<int, DateTime>((ref, day) {
      return ref
          .watch(tasksRepositoryProvider)
          .watchCount(filter: taskViewFilter(TasksView.today, day));
    });
