// SPDX-License-Identifier: MIT
enum TaskStatus { open, done, cancelled }

enum TaskPriority { none, low, medium, high }

class TaskItem {
  const TaskItem({
    required this.id,
    required this.uuid,
    required this.title,
    this.notes,
    this.dueAt,
    this.allDay = false,
    this.priority = TaskPriority.none,
    this.status = TaskStatus.open,
    this.remindAt,
    this.completedAt,
    this.sourceConversationId,
    required this.createdAt,
    required this.updatedAt,
  });
  final int id;
  final String uuid;
  final String title;
  final String? notes;

  /// All-day values carry a calendar date at UTC midnight; timed values are instants.
  final DateTime? dueAt;
  final bool allDay;
  final TaskPriority priority;
  final TaskStatus status;
  final DateTime? remindAt;
  final DateTime? completedAt;
  final int? sourceConversationId;
  final DateTime createdAt;
  final DateTime updatedAt;
}

sealed class TaskOperation {
  const TaskOperation();
}

/// A read snapshot taken at this position in an atomic batch.
final class TaskList extends TaskOperation {
  const TaskList({this.filter = const TaskListFilter()});
  final TaskListFilter filter;
}

class TaskListResult {
  const TaskListResult(this.operationIndex, this.page);
  final int operationIndex;
  final TaskPage page;
}

final class TaskCreate extends TaskOperation {
  const TaskCreate({
    required this.title,
    this.notes,
    this.dueAt,
    this.allDay = false,
    this.priority = TaskPriority.none,
    this.remindAt,
  });
  final String title;
  final String? notes;
  final DateTime? dueAt;
  final bool allDay;
  final TaskPriority priority;
  final DateTime? remindAt;
}

final class TaskUpdate extends TaskOperation {
  const TaskUpdate({
    required this.uuid,
    this.title,
    this.notes,
    this.dueAt,
    this.allDay,
    this.clearDue = false,
    this.priority,
    this.remindAt,
    this.clearRemind = false,
  });
  final String uuid;
  final String? title;
  final String? notes;
  final DateTime? dueAt;
  final bool? allDay;
  final bool clearDue;
  final TaskPriority? priority;
  final DateTime? remindAt;
  final bool clearRemind;
}

final class TaskComplete extends TaskOperation {
  const TaskComplete(this.uuid);
  final String uuid;
}

final class TaskReopen extends TaskOperation {
  const TaskReopen(this.uuid);
  final String uuid;
}

final class TaskDelete extends TaskOperation {
  const TaskDelete(this.uuid);
  final String uuid;
}

/// Encodes calendar fields without applying the device timezone.
DateTime? taskDueForStorage(DateTime? due, bool allDay) =>
    due == null || !allDay ? due : DateTime.utc(due.year, due.month, due.day);

/// Resolves all-day calendar fields for local pickers, labels and day grouping.
DateTime? taskLocalDue(DateTime? due, bool allDay) => due == null
    ? null
    : allDay
    ? DateTime(due.year, due.month, due.day)
    : due.toLocal();

/// A bare ISO date names a local calendar day, not a midnight deadline.
bool isDateOnlyTaskDue(String? value) =>
    value != null && RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value);

/// Decodes the batch form, and the same fields at top level for one operation.
List<TaskOperation> decodeTaskOperations(Map<String, Object?> args) {
  final raw = args['operations'];
  final entries = raw == null ? [args] : (raw as List).cast<Map>();
  return entries.map((entry) {
    final item = entry.cast<String, Object?>();
    final id = (item['id'] ?? item['uuid']) as String?;
    final due = item['due'] as String?;
    final remind = item['remind_at'] as String?;
    final priority = item['priority'] as String?;
    final parsedPriority = priority == null
        ? null
        : TaskPriority.values.byName(priority);
    return switch (item['action']) {
      'create' => TaskCreate(
        title: item['title'] as String,
        notes: item['notes'] as String?,
        dueAt: due == null ? null : DateTime.parse(due),
        allDay: isDateOnlyTaskDue(due) || (item['all_day'] as bool? ?? false),
        priority: parsedPriority ?? TaskPriority.none,
        remindAt: remind == null ? null : DateTime.parse(remind),
      ),
      'update' => TaskUpdate(
        uuid: id ?? (throw const FormatException('task_id_required')),
        title: item['title'] as String?,
        notes: item['notes'] as String?,
        dueAt: due == null ? null : DateTime.parse(due),
        allDay: isDateOnlyTaskDue(due)
            ? true
            : item['all_day'] as bool? ?? (due == null ? null : false),
        clearDue: item['clear_due'] as bool? ?? false,
        priority: parsedPriority,
        remindAt: remind == null ? null : DateTime.parse(remind),
        clearRemind: item['clear_remind'] as bool? ?? false,
      ),
      'complete' => TaskComplete(
        id ?? (throw const FormatException('task_id_required')),
      ),
      'reopen' => TaskReopen(
        id ?? (throw const FormatException('task_id_required')),
      ),
      'delete' => TaskDelete(
        id ?? (throw const FormatException('task_id_required')),
      ),
      _ => throw const FormatException('task_action_invalid'),
    };
  }).toList();
}

enum TaskActor { user, agent, migration, sync }

class TaskListFilter {
  const TaskListFilter({
    this.status,
    this.dueBefore,
    this.dueFrom,
    this.dueUntil,
    this.includeUndated = false,
    this.after,
    this.query,
    this.limit = 100,
  });
  final TaskStatus? status;
  final DateTime? dueBefore;

  /// Inclusive lower and exclusive upper date bounds, applied before paging.
  final DateTime? dueFrom;
  final DateTime? dueUntil;

  /// Keeps undated work alongside a date range (the Upcoming view).
  final bool includeUndated;

  /// Immutable ordering boundary of the preceding page, never an SQL offset.
  final TaskCursor? after;
  final String? query;
  final int limit;
}

class TaskBatchOutcome {
  const TaskBatchOutcome({
    required this.success,
    required this.changed,
    this.error,
    this.failedIndex,
    this.lists = const [],
  });
  final bool success;
  final List<TaskItem> changed;
  final String? error;
  final int? failedIndex;
  final List<TaskListResult> lists;
}

/// A bounded live page, with a boundary for the next query.
class TaskPage {
  const TaskPage({required this.items, required this.hasMore});
  final List<TaskItem> items;
  final bool hasMore;
  TaskCursor? get next => items.isEmpty ? null : TaskCursor.from(items.last);
}

/// Content-free ordering metadata retained between task pages.
/// A boundary remains usable after its row is edited or deleted.
class TaskCursor {
  const TaskCursor({
    required this.id,
    required this.dueAt,
    required this.allDay,
    required this.priority,
    required this.completedAt,
    required this.updatedAt,
    required this.createdAt,
  });
  TaskCursor.from(TaskItem item)
    : id = item.id,
      dueAt = item.dueAt,
      allDay = item.allDay,
      priority = item.priority,
      completedAt = item.completedAt,
      updatedAt = item.updatedAt,
      createdAt = item.createdAt;
  final int id;
  final DateTime? dueAt;
  final bool allDay;
  final TaskPriority priority;
  final DateTime? completedAt;
  final DateTime updatedAt;
  final DateTime createdAt;

  /// The same total ordering used by SQL and the Tasks screen.
  int compareTo(TaskCursor other, {bool done = false}) {
    if (done) {
      final order = (other.completedAt ?? other.updatedAt).compareTo(
        completedAt ?? updatedAt,
      );
      return order != 0 ? order : other.id.compareTo(id);
    }
    final due = taskLocalDue(dueAt, allDay);
    final otherDue = taskLocalDue(other.dueAt, other.allDay);
    if (due != null && otherDue != null) {
      final byDay = DateTime(
        due.year,
        due.month,
        due.day,
      ).compareTo(DateTime(otherDue.year, otherDue.month, otherDue.day));
      if (byDay != 0) return byDay;
      if (allDay != other.allDay) return allDay ? -1 : 1;
      final byTime = due.compareTo(otherDue);
      if (byTime != 0) return byTime;
    } else if (due != null || otherDue != null) {
      return due == null ? 1 : -1;
    }
    int rank(TaskPriority value) => switch (value) {
      TaskPriority.high => 0,
      TaskPriority.medium => 1,
      TaskPriority.low => 2,
      TaskPriority.none => 3,
    };
    final byPriority = rank(priority).compareTo(rank(other.priority));
    if (byPriority != 0) return byPriority;
    final byCreation = createdAt.compareTo(other.createdAt);
    return byCreation != 0 ? byCreation : id.compareTo(other.id);
  }
}
