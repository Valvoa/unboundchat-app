// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:unboundchat/services/agent/task_reminder_binding.dart';
import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';

import '../../../../helpers/test_database.dart';

class _Reminders extends AgentReminderService {
  _Reminders()
    : super(
        channelName: () => 'Tasks',
        channelDescription: () => 'Tasks',
        platform: TargetPlatform.android,
      );

  final scheduled = <String>[];
  final targets = <int?>[];
  final taskIds = <int?>[];
  final cancelled = <int>[];
  final native = <PendingNotificationRequest>[];

  @override
  Future<({int id, DateTime local})> schedule({
    required String title,
    required String body,
    required String at,
    required String repeat,
    int? conversationId,
    int? taskId,
  }) async {
    scheduled.add(title);
    targets.add(conversationId);
    taskIds.add(taskId);
    return (id: 42, local: DateTime.parse(at));
  }

  @override
  Future<List<PendingNotificationRequest>> list() async => List.of(native);

  // Task reconciliation owns UUID/account checks and uses the unrestricted
  // native inventory, rather than the chat-filtered reminder API.
  @override
  Future<List<PendingNotificationRequest>> listUnrestricted() async =>
      List.of(native);

  @override
  Future<void> cancelUnrestricted(int id) => cancel(id);

  @override
  Future<({int id, DateTime local})> scheduleTask({
    required TaskReminderBinding binding,
    required String title,
    required String body,
    required String at,
    required void Function() requireCurrent,
    bool allowPermissionPrompt = false,
  }) async {
    requireCurrent();
    final result = await schedule(
      title: title,
      body: body,
      at: at,
      repeat: 'none',
      taskId: binding.localId,
    );
    native.add(
      PendingNotificationRequest(result.id, title, body, binding.payload),
    );
    return result;
  }

  @override
  Future<void> cancel(int id) async {
    native.removeWhere((request) => request.id == id);
    cancelled.add(id);
  }
}

class _FailFirstReminder extends _Reminders {
  var attempts = 0;

  @override
  Future<({int id, DateTime local})> schedule({
    required String title,
    required String body,
    required String at,
    required String repeat,
    int? conversationId,
    int? taskId,
  }) async {
    attempts++;
    if (attempts == 1) {
      throw const AgentReminderException('device_unavailable', 'Try again.');
    }
    return super.schedule(
      title: title,
      body: body,
      at: at,
      repeat: repeat,
      conversationId: conversationId,
      taskId: taskId,
    );
  }
}

class _DenyNextReminder extends _Reminders {
  var deny = false;

  @override
  Future<({int id, DateTime local})> schedule({
    required String title,
    required String body,
    required String at,
    required String repeat,
    int? conversationId,
    int? taskId,
  }) async {
    if (deny) {
      throw const AgentReminderException(
        'notification_permission_denied',
        'Allow notifications.',
      );
    }
    return super.schedule(
      title: title,
      body: body,
      at: at,
      repeat: repeat,
      conversationId: conversationId,
      taskId: taskId,
    );
  }
}

/// Fails to schedule after [meanwhile] ran, e.g. a sync push acknowledging
/// the batch that set the reminder.
class _FailAfter extends _Reminders {
  _FailAfter(this.meanwhile);

  final Future<void> Function() meanwhile;

  @override
  Future<({int id, DateTime local})> schedule({
    required String title,
    required String body,
    required String at,
    required String repeat,
    int? conversationId,
    int? taskId,
  }) async {
    await meanwhile();
    throw const AgentReminderException('device_unavailable', 'Try again.');
  }
}

class _SucceedAfter extends _Reminders {
  _SucceedAfter(this.meanwhile);
  final Future<void> Function() meanwhile;

  @override
  Future<({int id, DateTime local})> schedule({
    required String title,
    required String body,
    required String at,
    required String repeat,
    int? conversationId,
    int? taskId,
  }) async {
    await meanwhile();
    return super.schedule(
      title: title,
      body: body,
      at: at,
      repeat: repeat,
      conversationId: conversationId,
      taskId: taskId,
    );
  }
}

void main() {
  test(
    'late reminder refusal preserves newer synced reminder intent',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final due = DateTime.now()
          .toUtc()
          .copyWith(millisecond: 0, microsecond: 0)
          .add(const Duration(hours: 4));
      final newerReminder = due.subtract(const Duration(minutes: 15));
      final repository = DriftTasksRepository(
        db,
        reminders: _FailAfter(() async {
          await db
              .update(db.tasks)
              .write(
                TasksCompanion(
                  title: const Value('New remote task'),
                  remindAt: Value(newerReminder),
                  localRevision: const Value(7),
                  pendingSync: const Value(false),
                ),
              );
        }),
      );
      final outcome = await repository.apply([
        TaskCreate(title: 'Original task', dueAt: due, remindAt: due),
      ], actor: TaskActor.user);
      expect(outcome.success, isTrue);
      final task = await db.select(db.tasks).getSingle();
      expect(task.title, 'New remote task');
      expect(task.remindAt!.isAtSameMomentAs(newerReminder), isTrue);
      expect(task.localRevision, 7);
      expect(task.pendingSync, isFalse);
      expect(task.reminderNotificationId, isNull);
    },
  );

  test(
    'late native scheduling success cannot attach to completed task',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final due = DateTime.now()
          .toUtc()
          .copyWith(millisecond: 0, microsecond: 0)
          .add(const Duration(hours: 4));
      final reminders = _SucceedAfter(() async {
        await db
            .update(db.tasks)
            .write(
              const TasksCompanion(
                status: Value('done'),
                localRevision: Value(7),
                pendingSync: Value(false),
              ),
            );
      });
      final repository = DriftTasksRepository(db, reminders: reminders);
      final outcome = await repository.apply([
        TaskCreate(title: 'Original task', dueAt: due, remindAt: due),
      ], actor: TaskActor.user);
      expect(outcome.success, isTrue);
      final task = await db.select(db.tasks).getSingle();
      expect(task.status, 'done');
      expect(task.reminderNotificationId, isNull);
      expect(reminders.cancelled, [42]);
      expect(task.localRevision, 7);
      expect(task.pendingSync, isFalse);
    },
  );

  test(
    'native scheduling refusal preserves acknowledged portable reminder intent',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final before = DateTime.utc(2020);
      final repository = DriftTasksRepository(
        db,
        reminders: _FailAfter(
          () => db
              .update(db.tasks)
              .write(
                TasksCompanion(
                  updatedAt: Value(before),
                  pendingSync: const Value(false),
                ),
              ),
        ),
      );
      final due = DateTime.now().add(const Duration(days: 1));

      await repository.apply([
        TaskCreate(title: 'Call home', dueAt: due, remindAt: due),
      ], actor: TaskActor.user);

      final row = await db.select(db.tasks).getSingle();
      expect(row.remindAt, isNotNull);
      expect(row.pendingSync, isFalse);
      expect(row.updatedAt.isAtSameMomentAs(before), isTrue);
      expect(row.reminderNotificationId, isNull);
    },
  );

  test('an invalid second operation rolls back the whole task batch', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = DriftTasksRepository(db);

    final result = await repository.apply([
      const TaskCreate(title: 'First'),
      const TaskComplete('missing'),
    ], actor: TaskActor.agent);

    expect(result.success, isFalse);
    expect(result.failedIndex, 1);
    expect(await repository.list(), isEmpty);
  });

  test('batch saves tasks when reminders are unavailable', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = DriftTasksRepository(db);
    final due = DateTime.now().add(const Duration(days: 1));

    final result = await repository.apply([
      const TaskCreate(title: 'First'),
      TaskCreate(title: 'Needs reminder', dueAt: due, remindAt: due),
    ], actor: TaskActor.agent);

    expect(result.success, isTrue);
    expect(result.error, 'task_reminder_unavailable');
    expect(result.changed, hasLength(2));
    final tasks = await repository.list();
    expect(tasks, hasLength(2));
    expect(tasks.map((task) => task.title), ['Needs reminder', 'First']);
    final portable = tasks.singleWhere(
      (task) => task.title == 'Needs reminder',
    );
    expect(
      portable.remindAt?.toUtc(),
      due.toUtc().copyWith(millisecond: 0, microsecond: 0),
    );
    expect(
      portable.uuid,
      result.changed.singleWhere((task) => task.title == 'Needs reminder').uuid,
    );
    final saved = await (db.select(
      db.tasks,
    )..where((t) => t.taskUuid.equals(portable.uuid))).getSingle();
    expect(saved.remindAt, portable.remindAt);
    expect(saved.reminderNotificationId, isNull);
  });

  test(
    'denied permission keeps edited reminder intent and cancels old native effect',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final reminders = _DenyNextReminder();
      final repository = DriftTasksRepository(db, reminders: reminders);
      final due = DateTime.now().add(const Duration(days: 1));
      final created = await repository.apply([
        TaskCreate(title: 'Old', dueAt: due, remindAt: due),
      ], actor: TaskActor.agent);
      expect(created.success, isTrue);
      final uuid = created.changed.single.uuid;

      reminders.deny = true;
      final updated = await repository.apply([
        TaskUpdate(uuid: uuid, title: 'New', dueAt: due, remindAt: due),
      ], actor: TaskActor.agent);

      expect(updated.success, isTrue);
      expect(updated.error, 'task_reminder_unavailable');
      expect(reminders.cancelled, [42]);
      final task = (await repository.list()).single;
      expect(task.title, 'New');
      expect(task.remindAt, isNotNull);
      expect(updated.changed.single.remindAt, isNotNull);
      final row = await (db.select(
        db.tasks,
      )..where((t) => t.taskUuid.equals(uuid))).getSingle();
      expect(row.reminderNotificationId, isNull);
    },
  );

  test(
    'task reminder is scheduled after create and cancelled on complete',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      await db.customStatement(
        "INSERT INTO conversations (title) VALUES ('chat')",
      );
      final reminders = _Reminders();
      final repository = DriftTasksRepository(db, reminders: reminders);
      final due = DateTime.now().add(const Duration(days: 1));
      final created = await repository.apply(
        [TaskCreate(title: 'Call home', dueAt: due, remindAt: due)],
        actor: TaskActor.agent,
        sourceConversationId: 1,
      );
      expect(created.success, isTrue);
      expect(reminders.scheduled, ['Call home']);

      final completed = await repository.apply([
        TaskComplete(created.changed.single.uuid),
      ], actor: TaskActor.agent);
      expect(completed.success, isTrue);
      expect(reminders.cancelled, [42]);
    },
  );

  test('one failed reminder does not skip later committed tasks', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    await db.customStatement(
      "INSERT INTO conversations (title) VALUES ('chat')",
    );
    final reminders = _FailFirstReminder();
    final repository = DriftTasksRepository(db, reminders: reminders);
    final due = DateTime.now().add(const Duration(days: 1));

    final result = await repository.apply(
      [
        TaskCreate(title: 'First', dueAt: due, remindAt: due),
        TaskCreate(title: 'Second', dueAt: due, remindAt: due),
      ],
      actor: TaskActor.agent,
      sourceConversationId: 1,
    );

    expect(result.success, isTrue);
    expect(result.error, 'tasks_committed_reminder_failed');
    expect(result.changed, hasLength(2));
    expect(reminders.attempts, 2);
    expect(reminders.scheduled, ['Second']);
    expect(await repository.list(), hasLength(2));
  });

  test('a task made without a chat can still carry a reminder', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final reminders = _Reminders();
    final repository = DriftTasksRepository(db, reminders: reminders);
    final due = DateTime.now().add(const Duration(days: 2));

    final result = await repository.apply([
      TaskCreate(title: 'Pay rent', dueAt: due, remindAt: due),
    ], actor: TaskActor.user);

    expect(result.success, isTrue);
    expect(result.error, isNull);
    expect(reminders.scheduled, ['Pay rent']);
    expect(reminders.targets, [null]);
    expect(reminders.taskIds, [result.changed.single.id]);
  });

  test('an all-day task accepts a reminder on the morning it is due', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final reminders = _Reminders();
    final repository = DriftTasksRepository(db, reminders: reminders);
    final tomorrow = DateTime.now().add(const Duration(days: 1));
    final day = DateTime(tomorrow.year, tomorrow.month, tomorrow.day);

    final result = await repository.apply([
      TaskCreate(
        title: 'Bins out',
        dueAt: day,
        allDay: true,
        remindAt: day.add(const Duration(hours: 9)),
      ),
    ], actor: TaskActor.user);

    expect(result.success, isTrue, reason: result.error);
    expect(reminders.scheduled, ['Bins out']);
  });

  test('a timed task still refuses a reminder after it is due', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = DriftTasksRepository(db, reminders: _Reminders());
    final due = DateTime.now().add(const Duration(days: 1));

    final result = await repository.apply([
      TaskCreate(
        title: 'Late',
        dueAt: due,
        remindAt: due.add(const Duration(hours: 1)),
      ),
    ], actor: TaskActor.user);

    expect(result.success, isFalse);
    expect(result.error, 'task_reminder_invalid');
  });

  test('a task whose reminder already fired can still be edited', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final reminders = _Reminders();
    final repository = DriftTasksRepository(db, reminders: reminders);
    final due = DateTime.now().add(const Duration(days: 1));
    final created = await repository.apply([
      TaskCreate(title: 'Call', dueAt: due, remindAt: due),
    ], actor: TaskActor.user);
    final uuid = created.changed.single.uuid;
    // The reminder fired: its time is now in the past.
    await db
        .customStatement('UPDATE tasks SET remind_at = ? WHERE task_uuid = ?', [
          DateTime.now()
                  .subtract(const Duration(hours: 1))
                  .millisecondsSinceEpoch ~/
              1000,
          uuid,
        ]);

    final renamed = await repository.apply([
      TaskUpdate(uuid: uuid, title: 'Call the bank'),
    ], actor: TaskActor.user);

    expect(renamed.success, isTrue, reason: renamed.error);
    expect(renamed.error, isNull);
    expect((await repository.list()).single.title, 'Call the bank');
  });
}
