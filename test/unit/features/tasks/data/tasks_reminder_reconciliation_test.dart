// SPDX-License-Identifier: MIT
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/services/notifications/notification_content_settings.dart';
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import 'package:unboundchat/services/agent/task_reminder_binding.dart';

import '../../../../helpers/task_reminder_native_fixture.dart';
import '../../../../helpers/silent_error_log_capture.dart';

void main() {
  final identity = LocalDataIdentity.authenticated('native-owner-fixture');
  late AppDatabase db;
  late TaskReminderNativeFixture native;
  late DriftTasksRepository repository;
  late LocalDataWorkAdmissionBarrier admission;
  var permissionGranted = true;
  var prompts = 0;
  Completer<bool>? permissionResponse;
  Completer<void>? permissionEntered;
  var visibility = NotificationContentVisibility.showContent;
  DateTime future() => DateTime.now()
      .toUtc()
      .copyWith(millisecond: 0, microsecond: 0)
      .add(const Duration(hours: 4));

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    db = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: identity,
    );
    native = TaskReminderNativeFixture();
    admission = LocalDataWorkAdmissionBarrier(identity);
    permissionGranted = true;
    prompts = 0;
    permissionResponse = null;
    permissionEntered = null;
    visibility = NotificationContentVisibility.showContent;
    repository = DriftTasksRepository(
      db,
      admission: admission,
      reminders: AgentReminderService(
        contentVisibility: () async => visibility,
        genericCopy: () => (title: 'Generic', body: 'Open app'),
        channelName: () => 'Tasks',
        channelDescription: () => 'Fixture',
        platform: TargetPlatform.android,
        notifications: native,
        notificationPermissionStatus: () async => permissionGranted,
        requestNotificationPermission: () async {
          prompts++;
          permissionEntered?.complete();
          return permissionResponse == null
              ? permissionGranted
              : await permissionResponse!.future;
        },
      ),
    );
  });
  tearDown(() async {
    await db.close();
  });

  Future<Task> remoteTask() async {
    final due = future();
    await db
        .into(db.tasks)
        .insert(
          TasksCompanion.insert(
            taskUuid: 'c79f031b-fdcb-4b4a-97de-323ba113babc',
            title: 'Native task fixture',
            remindAt: Value(due),
            dueAt: Value(due),
            syncId: const Value('remote-task'),
            localRevision: const Value(5),
          ),
        );
    return db.select(db.tasks).getSingle();
  }

  test('user permission waits after the entire atomic batch commits', () async {
    permissionResponse = Completer<bool>();
    permissionEntered = Completer<void>();
    final due = future();
    var settled = false;
    final saving = repository
        .apply([
          const TaskCreate(title: 'First in batch'),
          TaskCreate(title: 'Reminder in batch', dueAt: due, remindAt: due),
        ], actor: TaskActor.user)
        .then((outcome) {
          settled = true;
          return outcome;
        });
    await permissionEntered!.future;
    expect(await db.select(db.tasks).get(), hasLength(2));
    expect(settled, isFalse);
    permissionResponse!.complete(true);
    expect((await saving).success, isTrue);
    expect(await db.select(db.tasks).get(), hasLength(2));
    expect(native.requests, hasLength(1));
    expect(prompts, 1);
  });

  test(
    'privacy change reconciles a task without changing due time or ownership',
    () async {
      final task = await remoteTask();
      await repository.reconcileTaskReminders();
      expect(native.requests.single.title, task.title);
      final before = TaskReminderBinding.parse(native.requests.single.payload)!;
      visibility = NotificationContentVisibility.anonymous;
      await repository.reconcileTaskReminders();
      expect(native.requests.single.title, 'Generic');
      expect(native.requests.single.body, 'Open app');
      final after = TaskReminderBinding.parse(native.requests.single.payload)!;
      expect(after.payload, before.payload);
      expect((await db.select(db.tasks).getSingle()).remindAt, task.remindAt);
      visibility = NotificationContentVisibility.showContent;
      await repository.reconcileTaskReminders();
      expect(native.requests.single.title, task.title);
    },
  );

  test(
    'missing native inventory qualifies device without poisoning saved intent',
    () async {
      final before = await remoteTask();
      native.inventoryUnavailable = true;
      final report = await repository.reconcileTaskReminders();
      expect(report.retryCount, 0);
      expect(report.unavailableCount, 1);
      expect((await db.select(db.tasks).getSingle()).remindAt, before.remindAt);
      expect(prompts, 0);
    },
  );

  test(
    'startup preserves denied intent and retries real native failure before readiness',
    () async {
      final before = await remoteTask();
      final container = ProviderContainer(
        overrides: [tasksRepositoryProvider.overrideWithValue(repository)],
      );
      addTearDown(container.dispose);
      permissionGranted = false;
      await reconcileStartupTaskReminders(container, isCurrent: () => true);
      expect(native.requests, isEmpty);
      expect((await db.select(db.tasks).getSingle()).remindAt, before.remindAt);
      permissionGranted = true;
      native.failNextSchedule = true;
      await expectLater(
        reconcileStartupTaskReminders(container, isCurrent: () => true),
        throwsStateError,
      );
      await reconcileStartupTaskReminders(container, isCurrent: () => true);
      expect(native.requests, hasLength(1));
      expect(prompts, 0);
    },
  );

  test(
    'native UUID tap resolves restored ID and refuses foreign or retired graph',
    () async {
      final task = await remoteTask();
      TaskReminderBinding binding(String owner) => TaskReminderBinding(
        owner: owner,
        taskUuid: task.taskUuid,
        localId: 999,
        revision: 5,
        intentHash:
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      );
      final owned = binding(TaskReminderBinding.ownerFor(identity));
      expect(
        await resolveTaskReminderTarget(db, owned, isCurrent: () => true),
        task.id,
      );
      expect(
        await resolveTaskReminderTarget(
          db,
          binding('guest'),
          isCurrent: () => true,
        ),
        isNull,
      );
      var checks = 0;
      expect(
        await resolveTaskReminderTarget(
          db,
          owned,
          isCurrent: () => ++checks == 1,
        ),
        isNull,
      );
      await (db.update(db.tasks)..where((t) => t.id.equals(task.id))).write(
        const TasksCompanion(isDeleted: Value(true)),
      );
      expect(
        await resolveTaskReminderTarget(db, owned, isCurrent: () => true),
        isNull,
      );
    },
  );

  test(
    'silent reconciliation preserves cloud intent when permission is denied',
    () async {
      final before = await remoteTask();
      permissionGranted = false;
      final report = await repository.reconcileTaskReminders();
      expect(report.unavailableCount, 1);
      expect(report.retryCount, 0);
      expect(prompts, 0);
      expect(native.requests, isEmpty);
      final after = await db.select(db.tasks).getSingle();
      expect(after.remindAt, before.remindAt);
      expect(after.localRevision, 5);
      expect(after.pendingSync, isFalse);
      expect(after.reminderNotificationId, isNull);
    },
  );

  test(
    'actual bound native inventory deduplicates restored local IDs and preserves foreign notices',
    () async {
      final task = await remoteTask();
      expect((await repository.reconcileTaskReminders()).retryCount, 0);
      final ownedId = native.requests.single.id;
      final payload = native.requests.single.payload!;
      final parsed = TaskReminderBinding.parse(payload)!;
      expect(parsed.taskUuid, task.taskUuid);
      final foreign = TaskReminderBinding(
        owner: TaskReminderBinding.ownerFor(
          LocalDataIdentity.authenticated('another-owner'),
        ),
        taskUuid: task.taskUuid,
        localId: task.id,
        revision: 5,
        intentHash: parsed.intentHash,
      );
      native.requests.add(
        PendingNotificationRequest(
          AgentReminderService.firstId + 1,
          'Foreign fixture',
          '',
          foreign.payload,
        ),
      );
      // Restore scrubs the device ID. UUID resolution adopts the actual native
      // receipt without creating a second effect or trusting its old local ID.
      await db
          .update(db.tasks)
          .write(const TasksCompanion(reminderNotificationId: Value(null)));
      final report = await repository.reconcileTaskReminders();
      expect(report.retryCount, 0);
      expect(native.scheduleCalls, 1);
      expect(native.requests, hasLength(2));
      expect(
        (await db.select(db.tasks).getSingle()).reminderNotificationId,
        ownedId,
      );
      expect(native.cancelled, isEmpty);
    },
  );

  test(
    'native scheduling failure remains retryable after cloud task commit',
    () async {
      final task = await remoteTask();
      native.failNextSchedule = true;
      final first = await repository.reconcileTaskReminders();
      expect(first.retryCount, 1);
      expect(first.unavailableCount, 0);
      expect((await db.select(db.tasks).getSingle()).remindAt, task.remindAt);
      expect((await db.select(db.tasks).getSingle()).pendingSync, isFalse);
      expect((await repository.reconcileTaskReminders()).retryCount, 0);
      expect(native.requests, hasLength(1));
      expect(prompts, 0);
    },
  );

  test(
    'erasure cancels only exact owner and retains retryable native debt',
    () async {
      await remoteTask();
      await repository.reconcileTaskReminders();
      final owned = native.requests.single;
      final binding = TaskReminderBinding.parse(owned.payload)!;
      final foreign = TaskReminderBinding(
        owner: TaskReminderBinding.ownerFor(
          LocalDataIdentity.authenticated('other'),
        ),
        taskUuid: binding.taskUuid,
        localId: binding.localId,
        revision: binding.revision,
        intentHash: binding.intentHash,
      );
      native.requests.add(
        PendingNotificationRequest(99, 'Other account', '', foreign.payload),
      );
      final service = AgentReminderService(
        channelName: () => 'Tasks',
        channelDescription: () => 'Fixture',
        platform: TargetPlatform.android,
        notifications: native,
      );
      native.failNextCancel = true;
      await expectLater(
        service.eraseOwnedTaskReminders(
          identity: identity,
          requireCurrent: () {},
        ),
        throwsStateError,
      );
      expect(native.requests, hasLength(2));
      expect(
        await service.eraseOwnedTaskReminders(
          identity: identity,
          requireCurrent: () {},
        ),
        isTrue,
      );
      expect(native.requests.single.id, 99);
      expect(native.cancelled, [owned.id]);
      expect(prompts, 0);
    },
  );

  test(
    'failed owned cancellation retries without clearing portable intent',
    () async {
      final before = await remoteTask();
      await repository.reconcileTaskReminders();
      final installed = await db.select(db.tasks).getSingle();
      await (db.update(
        db.tasks,
      )..where((t) => t.id.equals(installed.id))).write(
        const TasksCompanion(status: Value('done'), localRevision: Value(6)),
      );
      native.failNextCancel = true;
      final failed = await repository.reconcileTaskReminders();
      expect(failed.retryCount, 1);
      expect(native.requests, hasLength(1));
      expect((await db.select(db.tasks).getSingle()).remindAt, before.remindAt);
      final retried = await repository.reconcileTaskReminders();
      expect(retried.retryCount, 0);
      expect(native.requests, isEmpty);
      expect(
        (await db.select(db.tasks).getSingle()).reminderNotificationId,
        isNull,
      );
      expect(prompts, 0);
    },
  );
  for (final inactive in ['done', 'deleted', 'expired', 'cleared']) {
    test(
      'inventory reconciles restored $inactive task without receipt',
      () async {
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        await remoteTask();
        await repository.reconcileTaskReminders();
        final owned = native.requests.single;
        await db
            .update(db.tasks)
            .write(
              TasksCompanion(
                status: Value(inactive == 'done' ? 'done' : 'open'),
                isDeleted: Value(inactive == 'deleted'),
                remindAt: inactive == 'cleared'
                    ? const Value(null)
                    : inactive == 'expired'
                    ? Value(DateTime.now().subtract(const Duration(days: 1)))
                    : const Value.absent(),
                reminderNotificationId: const Value(null),
              ),
            );
        native.failNextCancel = true;
        final failed = await repository.reconcileTaskReminders();
        expect(failed.retryCount, 1);
        expect(
          logs.lines,
          contains(
            allOf(
              contains('event=sync.push_item.degraded'),
              contains('reason=native_effect_retry'),
            ),
          ),
        );
        expect(native.requests.single.id, owned.id);
        expect((await repository.reconcileTaskReminders()).retryCount, 0);
        expect(native.requests, isEmpty);
        expect(prompts, 0);
      },
    );
  }

  test(
    'partition closure joins and cancels its admitted late native effect',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final cancelEntered = Completer<void>();
      final cancelRelease = Completer<void>();
      native.afterScheduleCommitted = () async {
        entered.complete();
        await release.future;
      };
      native.beforeCancel = () async {
        cancelEntered.complete();
        await cancelRelease.future;
      };
      final due = future();
      final action = repository.apply([
        TaskCreate(title: 'Held native fixture', dueAt: due, remindAt: due),
      ], actor: TaskActor.user);
      final refused = expectLater(
        action,
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      try {
        await entered.future;
        expect(native.requests, hasLength(1));
        var closed = false;
        final closing = admission.closeAndWait().then((_) {
          closed = true;
        });
        release.complete();
        await cancelEntered.future;
        expect(closed, isFalse);
        cancelRelease.complete();
        await refused;
        await closing;
        expect(native.requests, isEmpty);
        expect(
          (await db.select(db.tasks).getSingle()).reminderNotificationId,
          isNull,
        );
      } finally {
        if (!release.isCompleted) release.complete();
        if (!cancelRelease.isCompleted) cancelRelease.complete();
        await refused;
      }
    },
  );
}
