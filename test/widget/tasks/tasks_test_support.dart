// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' show ConversationKind;
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';

/// In-memory [TasksRepository]: synchronous, so widget tests run on the fake
/// clock, and live, so a write from "the agent" reaches a watching screen.
/// The Drift repository has its own unit tests.
class FakeTasksRepository implements TasksRepository {
  FakeTasksRepository({DateTime? now}) : _now = now ?? DateTime(2026, 9, 28);

  final DateTime _now;
  final _items = <TaskItem>[];
  final _changes = StreamController<void>.broadcast();
  final applied = <({List<TaskOperation> operations, TaskActor actor})>[];
  var _id = 0;

  /// Makes the next apply fail with [code] (a refusal, not a fault).
  String? refuseWith;

  /// Holds reminder qualification after committing the in-memory batch.
  Future<void>? reminderSettlement;

  List<TaskItem> _filtered(TaskListFilter filter) {
    final rows = _items.where((task) {
      if (filter.status != null && task.status != filter.status) return false;
      final due = task.dueAt;
      if (filter.dueBefore != null &&
          (due == null || due.isAfter(filter.dueBefore!))) {
        return false;
      }
      if (filter.dueFrom != null || filter.dueUntil != null) {
        if (due == null) return filter.includeUndated;
        if (filter.dueFrom != null && due.isBefore(filter.dueFrom!)) {
          return false;
        }
        if (filter.dueUntil != null && !due.isBefore(filter.dueUntil!)) {
          return false;
        }
      }
      return filter.query == null ||
          task.title.toLowerCase().contains(filter.query!.toLowerCase());
    }).toList();
    int compare(TaskItem a, TaskItem b) => TaskCursor.from(
      a,
    ).compareTo(TaskCursor.from(b), done: filter.status == TaskStatus.done);
    rows.sort(compare);
    return rows
        .where(
          (task) =>
              filter.after == null ||
              TaskCursor.from(task).compareTo(
                    filter.after!,
                    done: filter.status == TaskStatus.done,
                  ) >
                  0,
        )
        .toList();
  }

  @override
  Stream<TaskPage> watchPage({
    TaskListFilter filter = const TaskListFilter(),
  }) => watch(filter: filter).map((rows) {
    final size = filter.limit.clamp(1, 100);
    return TaskPage(
      items: rows.take(size).toList(),
      hasMore: rows.length > size,
    );
  });

  @override
  Stream<int> watchCount({TaskListFilter filter = const TaskListFilter()}) =>
      watch(filter: filter).map((rows) => rows.length);

  @override
  Future<List<TaskItem>> list({
    TaskListFilter filter = const TaskListFilter(),
  }) async => _filtered(filter);

  @override
  Stream<List<TaskItem>> watch({
    TaskListFilter filter = const TaskListFilter(),
  }) async* {
    yield _filtered(filter);
    await for (final _ in _changes.stream) {
      yield _filtered(filter);
    }
  }

  @override
  Future<TaskBatchOutcome> apply(
    List<TaskOperation> operations, {
    required TaskActor actor,
    int? sourceConversationId,
    bool allowNotificationEffects = true,
  }) async {
    applied.add((operations: operations, actor: actor));
    if (refuseWith case final code?) {
      refuseWith = null;
      return TaskBatchOutcome(success: false, changed: const [], error: code);
    }
    final changed = <TaskItem>[];
    final lists = <TaskListResult>[];
    for (var index = 0; index < operations.length; index++) {
      final operation = operations[index];
      switch (operation) {
        case TaskList():
          final rows = _filtered(operation.filter);
          final size = operation.filter.limit.clamp(1, 100);
          lists.add(
            TaskListResult(
              index,
              TaskPage(
                items: rows.take(size).toList(),
                hasMore: rows.length > size,
              ),
            ),
          );
        case TaskCreate():
          final task = TaskItem(
            id: ++_id,
            uuid: 'task-$_id',
            title: operation.title,
            notes: operation.notes,
            dueAt: operation.dueAt,
            allDay: operation.allDay,
            priority: operation.priority,
            remindAt: operation.remindAt,
            sourceConversationId: sourceConversationId,
            createdAt: _now.add(Duration(seconds: _id)),
            updatedAt: _now,
          );
          _items.add(task);
          changed.add(task);
        case TaskUpdate():
          final index = _items.indexWhere((t) => t.uuid == operation.uuid);
          final before = _items[index];
          final updated = TaskItem(
            id: before.id,
            uuid: before.uuid,
            title: operation.title ?? before.title,
            notes: operation.notes ?? before.notes,
            dueAt: operation.clearDue ? null : operation.dueAt ?? before.dueAt,
            allDay: operation.allDay ?? before.allDay,
            priority: operation.priority ?? before.priority,
            remindAt: operation.clearRemind
                ? null
                : operation.remindAt ?? before.remindAt,
            status: before.status,
            sourceConversationId: before.sourceConversationId,
            createdAt: before.createdAt,
            updatedAt: _now,
          );
          _items[index] = updated;
          changed.add(updated);
        case TaskComplete() || TaskReopen():
          final uuid = operation is TaskComplete
              ? operation.uuid
              : (operation as TaskReopen).uuid;
          final index = _items.indexWhere((t) => t.uuid == uuid);
          final before = _items[index];
          final done = operation is TaskComplete;
          final updated = TaskItem(
            id: before.id,
            uuid: before.uuid,
            title: before.title,
            notes: before.notes,
            dueAt: before.dueAt,
            allDay: before.allDay,
            priority: before.priority,
            remindAt: before.remindAt,
            status: done ? TaskStatus.done : TaskStatus.open,
            completedAt: done ? _now : null,
            sourceConversationId: before.sourceConversationId,
            createdAt: before.createdAt,
            updatedAt: _now,
          );
          _items[index] = updated;
          changed.add(updated);
        case TaskDelete():
          _items.removeWhere((t) => t.uuid == operation.uuid);
      }
    }
    _changes.add(null);
    await reminderSettlement;
    return TaskBatchOutcome(success: true, changed: changed, lists: lists);
  }

  /// The current tasks.
  List<TaskItem> get items => List.unmodifiable(_items);
}

/// A saved chat for the source-chat link.
Conversation testChat(int id, String title) => Conversation(
  id: id,
  title: title,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
  isBookmarked: false,
  isAgentic: false,
  kind: ConversationKind.local,
  localRevision: 0,
  pendingSync: false,
  isDeleted: false,
);

/// Overrides for the Tasks screen: [repository], reminders available (or
/// not), a fixed presentation clock, and [chats] for source-chat titles.
List<Override> taskOverrides({
  required FakeTasksRepository repository,
  required DateTime now,
  bool remindersSupported = true,
  Map<int, Conversation> chats = const {},
}) => [
  tasksRepositoryProvider.overrideWithValue(repository),
  taskRemindersSupportedProvider.overrideWithValue(remindersSupported),
  chatNowProvider.overrideWithValue(now),
  conversationProvider.overrideWith((ref, id) async => chats[id]),
  liveConversationProvider.overrideWith((ref, id) => Stream.value(chats[id])),
];
