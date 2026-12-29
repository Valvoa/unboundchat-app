// SPDX-License-Identifier: MIT
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import '../../../services/agent/task_reminder_binding.dart';
import '../../../core/local_data/partition_write_admission.dart';
import '../../../core/local_data/local_data_partition_controller.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../../core/database/database.dart';
import '../../../services/agent/agent_reminder_service.dart';
import '../../../services/sync/runtime_v2_sync_revision.dart';
import '../domain/task_item.dart';

part 'tasks_reminder_reconciliation.dart';

/// Internal admission code: the whole batch requires notification authority.
const taskNotificationAuthorityRequired =
    'task_notification_authority_required';

/// Reads and changes the user's saved tasks.
abstract interface class TasksRepository {
  Future<List<TaskItem>> list({TaskListFilter filter = const TaskListFilter()});
  Stream<List<TaskItem>> watch({
    TaskListFilter filter = const TaskListFilter(),
  });

  /// Bounded keyset pages; view/date eligibility is applied in SQL first.
  Stream<TaskPage> watchPage({TaskListFilter filter = const TaskListFilter()});

  /// Counts the whole eligible cohort without loading task contents.
  Stream<int> watchCount({TaskListFilter filter = const TaskListFilter()});

  /// Commits every requested row change together or commits none of them.
  Future<TaskBatchOutcome> apply(
    List<TaskOperation> operations, {
    required TaskActor actor,
    int? sourceConversationId,
    bool allowNotificationEffects = true,
  });
}

class _TaskBatchFailure implements Exception {
  const _TaskBatchFailure(this.index, this.code);
  final int index;
  final String code;
}

/// Drift-backed batch writer with reminder changes after the database commit.
class DriftTasksRepository implements TasksRepository, TaskReminderReconciler {
  DriftTasksRepository(
    this._db, {
    AgentReminderService? reminders,
    LocalDataWorkAdmissionBarrier? admission,
  }) : _reminders = reminders,
       _writeAdmission = PartitionWriteAdmission(
         identity: _db.localDataIdentity,
         barrier: admission,
       );

  final AppDatabase _db;
  final PartitionWriteAdmission _writeAdmission;
  final AgentReminderService? _reminders;
  static const _uuid = Uuid();
  static final _nativeQueues = Expando<Map<String, Future<void>>>();
  late final _taskReminderTails = _nativeQueues[_db] ??=
      <String, Future<void>>{};

  Expression<bool> _visible($TasksTable table) => table.isDeleted.equals(false);

  Expression<bool> _eligible($TasksTable t, TaskListFilter filter) {
    Expression<bool> result = _visible(t);
    if (filter.status case final status?) {
      result = result & t.status.equals(status.name);
    }
    Expression<bool> bound(
      DateTime date,
      Expression<bool> Function(Expression<DateTime>, DateTime) compare,
    ) {
      return (t.allDay.equals(true) &
              compare(_calendarDue, taskDueForStorage(date, true)!)) |
          (t.allDay.equals(false) & compare(t.dueAt, date));
    }

    if (filter.dueBefore case final date?) {
      result =
          result &
          bound(date, (due, value) => due.isSmallerOrEqualValue(value));
    }
    Expression<bool> range = const Constant(true);
    if (filter.dueFrom case final date?) {
      range =
          range & bound(date, (due, value) => due.isBiggerOrEqualValue(value));
    }
    if (filter.dueUntil case final date?) {
      range =
          range & bound(date, (due, value) => due.isSmallerThanValue(value));
    }
    if (filter.dueFrom != null || filter.dueUntil != null) {
      result =
          result & (filter.includeUndated ? range | t.dueAt.isNull() : range);
    }
    if (filter.query case final text? when text.trim().isNotEmpty) {
      result =
          result &
          t.title.like(
            '%${text.replaceAll('\\', '\\\\').replaceAll('%', '\\%').replaceAll('_', '\\_')}%',
            escapeChar: '\\',
          );
    }
    return result;
  }

  // New all-day dates are UTC midnight. Older rows are local-midnight
  // instants: resolve their calendar day using the offset on that date,
  // never today's offset (which can differ across DST). Legacy rows have no
  // origin zone; compatibility uses the device zone, just as the old reader did.
  static const _calendarDue = CustomExpression<DateTime>(
    'CASE WHEN due_at % 86400 = 0 THEN due_at '
    "ELSE CAST(strftime('%s', date(due_at, 'unixepoch', 'localtime')) AS INTEGER) END",
  );

  static DateTime? _readDue(Task row) {
    if (!row.allDay || row.dueAt == null) return row.dueAt;
    final utc = row.dueAt!.toUtc();
    final calendar =
        utc.millisecondsSinceEpoch % Duration.millisecondsPerDay == 0
        ? utc
        : utc.toLocal();
    return taskDueForStorage(calendar, true);
  }

  static const _dueMissing = CustomExpression<int>(
    'CASE WHEN due_at IS NULL THEN 1 ELSE 0 END',
  );
  static const _dueDay = CustomExpression<String>(
    "COALESCE(CASE WHEN all_day = 1 AND due_at % 86400 = 0 THEN date(due_at, 'unixepoch') "
    "ELSE date(due_at, 'unixepoch', 'localtime') END, '')",
  );
  static const _allDay = CustomExpression<int>(
    'CASE WHEN due_at IS NOT NULL AND all_day = 1 THEN 1 ELSE 0 END',
  );
  static const _due = CustomExpression<DateTime>(
    'CASE WHEN all_day = 1 THEN 0 ELSE COALESCE(due_at, 0) END',
  );
  static const _priority = CustomExpression<int>(
    "CASE priority WHEN 'high' THEN 0 WHEN 'medium' THEN 1 WHEN 'low' THEN 2 ELSE 3 END",
  );
  static const _completed = CustomExpression<DateTime>(
    'COALESCE(completed_at, updated_at)',
  );

  Expression<bool> _after($TasksTable t, TaskCursor item, bool done) {
    Expression<bool> after = const Constant(false);
    Expression<bool> equal = const Constant(true);
    void key<T extends Comparable<dynamic>>(
      Expression<T> expression,
      T value, {
      bool descending = false,
    }) {
      after =
          after |
          (equal &
              (descending
                  ? expression.isSmallerThanValue(value)
                  : expression.isBiggerThanValue(value)));
      equal = equal & expression.equals(value);
    }

    if (done) {
      key(_completed, item.completedAt ?? item.updatedAt, descending: true);
      key(t.id, item.id, descending: true);
    } else {
      final due = taskLocalDue(item.dueAt, item.allDay);
      final day = due == null
          ? ''
          : '${due.year.toString().padLeft(4, '0')}-${due.month.toString().padLeft(2, '0')}-${due.day.toString().padLeft(2, '0')}';
      key(_dueMissing, due == null ? 1 : 0);
      key(_dueDay, day);
      key(_allDay, due != null && item.allDay ? 1 : 0, descending: true);
      key(
        _due,
        item.allDay
            ? DateTime.fromMillisecondsSinceEpoch(0)
            : item.dueAt ?? DateTime.fromMillisecondsSinceEpoch(0),
      );
      key(_priority, switch (item.priority) {
        TaskPriority.high => 0,
        TaskPriority.medium => 1,
        TaskPriority.low => 2,
        TaskPriority.none => 3,
      });
      key(t.createdAt, item.createdAt);
      key(t.id, item.id);
    }
    return after;
  }

  SimpleSelectStatement<$TasksTable, Task> _query(
    TaskListFilter filter, {
    int? limit,
  }) {
    final query = _db.select(_db.tasks)..where((t) => _eligible(t, filter));
    final done = filter.status == TaskStatus.done;
    if (filter.after case final item?) {
      query.where((t) => _after(t, item, done));
    }
    query.orderBy(
      done
          ? [
              (t) => OrderingTerm.desc(_completed),
              (t) => OrderingTerm.desc(t.id),
            ]
          : [
              (t) => OrderingTerm.asc(_dueMissing),
              (t) => OrderingTerm.asc(_dueDay),
              (t) => OrderingTerm.desc(_allDay),
              (t) => OrderingTerm.asc(_due),
              (t) => OrderingTerm.asc(_priority),
              (t) => OrderingTerm.asc(t.createdAt),
              (t) => OrderingTerm.asc(t.id),
            ],
    );
    query.limit(limit ?? filter.limit.clamp(1, 500));
    return query;
  }

  @override
  Stream<TaskPage> watchPage({TaskListFilter filter = const TaskListFilter()}) {
    final size = filter.limit.clamp(1, 100);
    return _query(filter, limit: size + 1).watch().map(
      (rows) => TaskPage(
        items: List.unmodifiable(rows.take(size).map(_item)),
        hasMore: rows.length > size,
      ),
    );
  }

  @override
  Stream<int> watchCount({TaskListFilter filter = const TaskListFilter()}) {
    final count = _db.tasks.id.count();
    return (_db.selectOnly(_db.tasks)
          ..addColumns([count])
          ..where(_eligible(_db.tasks, filter)))
        .watchSingle()
        .map((row) => row.read(count) ?? 0);
  }

  TaskItem _item(Task row) => TaskItem(
    id: row.id,
    uuid: row.taskUuid,
    title: row.title,
    notes: row.notes,
    dueAt: _readDue(row),
    allDay: row.allDay,
    priority: TaskPriority.values.byName(row.priority),
    status: TaskStatus.values.byName(row.status),
    remindAt: row.remindAt,
    completedAt: row.completedAt,
    sourceConversationId: row.sourceConversationId,
    createdAt: row.createdAt,
    updatedAt: row.updatedAt,
  );

  @override
  Future<List<TaskItem>> list({
    TaskListFilter filter = const TaskListFilter(),
  }) async => (await _query(filter).get()).map(_item).toList();

  @override
  Stream<List<TaskItem>> watch({
    TaskListFilter filter = const TaskListFilter(),
  }) => _query(filter).watch().map((rows) => rows.map(_item).toList());

  Future<Task> _find(String uuid, int index) async {
    final row = await (_db.select(
      _db.tasks,
    )..where((t) => t.taskUuid.equals(uuid) & _visible(t))).getSingleOrNull();
    if (row == null) throw _TaskBatchFailure(index, 'task_not_found');
    return row;
  }

  void _validate(
    String title,
    DateTime? due,
    DateTime? remind,
    int index, {
    bool allDay = false,
    bool reminderChanged = true,
  }) {
    if (title.trim().isEmpty || title.length > 500) {
      throw _TaskBatchFailure(index, 'task_title_invalid');
    }
    // An all-day task is due for the whole day, so a reminder on the morning
    // of that day is still before it is due.
    final latest = due == null || !allDay ? due : _endOfLocalDay(due);
    if (remind != null && (latest == null || remind.isAfter(latest))) {
      throw _TaskBatchFailure(index, 'task_reminder_invalid');
    }
    // A reminder that already fired stays on the row; editing the title of
    // that task must not be refused because its reminder is in the past.
    if (remind != null &&
        reminderChanged &&
        (!remind.isAfter(DateTime.now()) ||
            remind.isAfter(DateTime.now().add(const Duration(days: 365))))) {
      throw _TaskBatchFailure(index, 'task_reminder_time_invalid');
    }
  }

  static DateTime _endOfLocalDay(DateTime value) {
    final local = taskLocalDue(value, true)!;
    return DateTime(local.year, local.month, local.day, 23, 59, 59);
  }

  bool get _canScheduleReminders => _reminders?.supportsScheduling ?? false;

  @override
  Future<TaskReminderQualification> reconcileTaskReminder(
    String uuid, {
    bool allowPermissionPrompt = false,
  }) => _withReminderAdmission(() async {
    if (!_canScheduleReminders) {
      final task = await (_db.select(
        _db.tasks,
      )..where((t) => t.taskUuid.equals(uuid))).getSingleOrNull();
      _requireReminderGraph();
      return task != null &&
              !task.isDeleted &&
              task.status == 'open' &&
              task.remindAt != null &&
              task.remindAt!.isAfter(DateTime.now())
          ? TaskReminderQualification.unavailable
          : TaskReminderQualification.qualified;
    }
    return _reconcileTask(uuid, allowPermissionPrompt: allowPermissionPrompt);
  });

  @override
  Future<TaskReminderReconciliationReport> reconcileTaskReminders() =>
      _withReminderAdmission(_reconcileReminderCohort);

  bool _changesNotificationIntent(Task before, TaskOperation operation) {
    final requested = operation is TaskUpdate
        ? operation.clearRemind
              ? null
              : operation.remindAt ?? before.remindAt
        : before.remindAt;
    if (before.remindAt == null &&
        before.reminderNotificationId == null &&
        requested == null) {
      return false;
    }
    if (operation is TaskUpdate) {
      return (operation.title?.trim() ?? before.title) != before.title ||
          (operation.notes ?? before.notes) != before.notes ||
          requested != before.remindAt;
    }
    final status = operation is TaskComplete
        ? 'done'
        : operation is TaskReopen
        ? 'open'
        : before.status;
    final deleted = operation is TaskDelete;
    return status != before.status || deleted != before.isDeleted;
  }

  @override
  Future<TaskBatchOutcome> apply(
    List<TaskOperation> operations, {
    required TaskActor actor,
    int? sourceConversationId,
    bool allowNotificationEffects = true,
  }) => _writeAdmission.run(() async {
    if (operations.isEmpty) {
      return const TaskBatchOutcome(
        success: false,
        changed: [],
        error: 'empty_batch',
      );
    }
    final changedIds = <int>[];
    final lists = <TaskListResult>[];
    var reminderUnavailable = false;
    try {
      await _db.transaction(() async {
        for (var index = 0; index < operations.length; index++) {
          final operation = operations[index];
          if (operation is TaskList) {
            final size = operation.filter.limit.clamp(1, 100);
            final rows = await _query(operation.filter, limit: size + 1).get();
            lists.add(
              TaskListResult(
                index,
                TaskPage(
                  items: List.unmodifiable(rows.take(size).map(_item)),
                  hasMore: rows.length > size,
                ),
              ),
            );
            continue;
          }
          final now = DateTime.now().toUtc();
          if (operation is TaskCreate) {
            _validate(
              operation.title,
              operation.dueAt,
              operation.remindAt,
              index,
              allDay: operation.allDay,
            );
            final requestedReminder = operation.remindAt;
            if (!allowNotificationEffects && requestedReminder != null) {
              throw _TaskBatchFailure(index, taskNotificationAuthorityRequired);
            }
            if (requestedReminder != null && !_canScheduleReminders) {
              reminderUnavailable = true;
            }
            final id = await _db
                .into(_db.tasks)
                .insert(
                  TasksCompanion.insert(
                    taskUuid: _uuid.v4(),
                    title: operation.title.trim(),
                    notes: Value(operation.notes),
                    dueAt: Value(
                      taskDueForStorage(operation.dueAt, operation.allDay),
                    ),
                    allDay: Value(operation.allDay),
                    priority: Value(operation.priority.name),
                    remindAt: Value(requestedReminder),
                    sourceConversationId: Value(sourceConversationId),
                    createdBy: Value(actor.name),
                    createdAt: Value(now),
                    updatedAt: Value(now),
                    pendingSync: const Value(true),
                  ),
                );
            changedIds.add(id);
            continue;
          }
          final uuid = switch (operation) {
            TaskUpdate(:final uuid) ||
            TaskComplete(:final uuid) ||
            TaskReopen(:final uuid) ||
            TaskDelete(:final uuid) => uuid,
            _ => throw _TaskBatchFailure(index, 'task_action_invalid'),
          };
          final before = await _find(uuid, index);
          // Read the actual row inside the write transaction, including rows
          // changed earlier in this batch. Never trust an adapter's stale plan.
          if (!allowNotificationEffects &&
              operation is! TaskUpdate &&
              _changesNotificationIntent(before, operation)) {
            throw _TaskBatchFailure(index, taskNotificationAuthorityRequired);
          }
          if (operation is TaskUpdate) {
            final allDay = operation.allDay ?? before.allDay;
            final previousDue = taskLocalDue(_readDue(before), before.allDay);
            final due = taskDueForStorage(
              operation.clearDue ? null : operation.dueAt ?? previousDue,
              allDay,
            );
            final requestedReminder = operation.clearRemind
                ? null
                : operation.remindAt ?? before.remindAt;
            _validate(
              operation.title ?? before.title,
              due,
              requestedReminder,
              index,
              allDay: allDay,
              reminderChanged: operation.remindAt != null,
            );
            if (!allowNotificationEffects &&
                _changesNotificationIntent(before, operation)) {
              throw _TaskBatchFailure(index, taskNotificationAuthorityRequired);
            }
            if (operation.remindAt != null && !_canScheduleReminders) {
              reminderUnavailable = true;
            }
            final remind = requestedReminder;
            await (_db.update(
              _db.tasks,
            )..where((t) => t.id.equals(before.id))).write(
              runtimeV2Edit(
                TasksCompanion(
                  title: operation.title == null
                      ? const Value.absent()
                      : Value(operation.title!.trim()),
                  notes: operation.notes == null
                      ? const Value.absent()
                      : Value(operation.notes),
                  dueAt:
                      operation.clearDue ||
                          operation.dueAt != null ||
                          operation.allDay != null
                      ? Value(due)
                      : const Value.absent(),
                  remindAt: operation.clearRemind || operation.remindAt != null
                      ? Value(remind)
                      : const Value.absent(),
                  allDay: operation.allDay == null
                      ? const Value.absent()
                      : Value(operation.allDay!),
                  priority: operation.priority == null
                      ? const Value.absent()
                      : Value(operation.priority!.name),
                  updatedAt: Value(now),
                  pendingSync: const Value(true),
                ),
              ),
            );
          } else {
            await (_db.update(
              _db.tasks,
            )..where((t) => t.id.equals(before.id))).write(
              runtimeV2Edit(
                TasksCompanion(
                  status: operation is TaskComplete
                      ? const Value('done')
                      : operation is TaskReopen
                      ? const Value('open')
                      : const Value.absent(),
                  completedAt: operation is TaskComplete
                      ? Value(now)
                      : operation is TaskReopen
                      ? const Value(null)
                      : const Value.absent(),
                  isDeleted: Value(operation is TaskDelete),
                  deletedAt: operation is TaskDelete
                      ? Value(now)
                      : const Value.absent(),
                  updatedAt: Value(now),
                  pendingSync: const Value(true),
                ),
              ),
            );
          }
          changedIds.add(before.id);
        }
      });
      // log-hygiene: ignore rejected batch is returned with its failing index.
    } on _TaskBatchFailure catch (error) {
      return TaskBatchOutcome(
        success: false,
        changed: const [],
        error: error.code,
        failedIndex: error.index,
      );
    }
    final changed = <TaskItem>[];
    var reminderFailed = false;
    for (final id in changedIds.toSet()) {
      final row = await (_db.select(
        _db.tasks,
      )..where((t) => t.id.equals(id))).getSingle();
      try {
        // A memory-only mutation must not repair unrelated OS drift either.
        final qualification = allowNotificationEffects
            ? await reconcileTaskReminder(
                row.taskUuid,
                allowPermissionPrompt: actor == TaskActor.user,
              )
            : TaskReminderQualification.qualified;
        if (qualification == TaskReminderQualification.unavailable) {
          reminderUnavailable = true;
        }
      } on AgentReminderException catch (error) {
        if (error.code == 'notification_permission_denied' ||
            error.code == 'unsupported_on_platform') {
          reminderUnavailable = true;
        } else {
          reminderFailed = true;
        }
      } on LocalDataWorkAdmissionException {
        rethrow;
        // log-hygiene: ignore reported by _reportNativeRetry via LogEvents.syncPushItemDegraded
      } catch (error) {
        _reportNativeRetry();
        reminderFailed = true;
      }
      final current = await (_db.select(
        _db.tasks,
      )..where((t) => t.id.equals(id))).getSingle();
      changed.add(_item(current));
    }
    return TaskBatchOutcome(
      success: true,
      changed: changed,
      lists: List.unmodifiable(lists),
      error: reminderUnavailable
          ? 'task_reminder_unavailable'
          : reminderFailed
          ? 'tasks_committed_reminder_failed'
          : null,
    );
  });

  String _localIsoWithOffset(DateTime value) {
    final local = value.toLocal();
    final offset = local.timeZoneOffset;
    final sign = offset.isNegative ? '-' : '+';
    final absolute = offset.abs();
    return '${local.toIso8601String()}$sign'
        '${absolute.inHours.toString().padLeft(2, '0')}:'
        '${(absolute.inMinutes % 60).toString().padLeft(2, '0')}';
  }
}
