// SPDX-License-Identifier: MIT
part of 'tasks_repository.dart';

/// Cloud intent can be committed even when this device cannot notify.
enum TaskReminderQualification { qualified, unavailable }

enum _TaskReminderAttempt { qualified, unavailable, stale }

/// Device permission refusal does not prevent cloud convergence. A native
/// failure remains explicitly retryable; no portable intent is rewritten.
final class TaskReminderReconciliationReport {
  const TaskReminderReconciliationReport({
    this.unavailableCount = 0,
    this.retryCount = 0,
  });
  final int unavailableCount;
  final int retryCount;
}

/// Reconciles device-owned OS effects without rewriting portable task intent.
abstract interface class TaskReminderReconciler {
  Future<TaskReminderQualification> reconcileTaskReminder(
    String uuid, {
    bool allowPermissionPrompt = false,
  });

  /// Returns the number of requested reminders unavailable on this device.
  Future<TaskReminderReconciliationReport> reconcileTaskReminders();
}

extension _TasksReminderOwnership on DriftTasksRepository {
  void _reportNativeRetry() {
    AppLogger.instance.event(
      LogEvents.syncPushItemDegraded,
      fields: {
        'entityType': LogValue.token('task_reminder'),
        'reason': LogValue.token('native_effect_retry'),
        'errorCode': LogValue.errorCode('task_reminder_native_failed'),
      },
    );
  }

  Future<int> _unavailableReminders() async {
    _requireReminderGraph();
    final count = _db.tasks.id.count();
    final row =
        await (_db.selectOnly(_db.tasks)
              ..addColumns([count])
              ..where(
                _db.tasks.remindAt.isBiggerThanValue(DateTime.now()) &
                    _db.tasks.status.equals('open') &
                    _db.tasks.isDeleted.equals(false),
              ))
            .getSingle();
    _requireReminderGraph();
    return row.read(count) ?? 0;
  }

  Future<TaskReminderReconciliationReport> _reconcileReminderCohort() async {
    _requireReminderGraph();
    if (!_canScheduleReminders) {
      return TaskReminderReconciliationReport(
        unavailableCount: await _unavailableReminders(),
      );
    }
    final List<PendingNotificationRequest> inventory;
    try {
      inventory = await _nativeInventory();
    } on LocalDataWorkAdmissionException {
      rethrow;
      // log-hygiene: ignore reported by _reportNativeRetry via LogEvents.syncPushItemDegraded
    } on AgentReminderException catch (error) {
      if (error.code == 'unsupported_on_platform') {
        return TaskReminderReconciliationReport(
          unavailableCount: await _unavailableReminders(),
        );
      }
      _reportNativeRetry();
      return const TaskReminderReconciliationReport(retryCount: 1);
      // log-hygiene: ignore reported by _reportNativeRetry via LogEvents.syncPushItemDegraded
    } catch (error) {
      _reportNativeRetry();
      return const TaskReminderReconciliationReport(retryCount: 1);
    }
    await _reminders!.reconcileVisibility();
    _requireReminderGraph();
    var retries = 0;
    var unavailable = 0;
    final reconciled = <String>{};
    final owner = TaskReminderBinding.ownerFor(_db.localDataIdentity);
    for (final request in inventory) {
      final binding = TaskReminderBinding.parse(request.payload);
      if (binding == null ||
          binding.owner != owner ||
          !reconciled.add(binding.taskUuid)) {
        continue;
      }
      try {
        // Native UUID ownership remains authoritative when a restore has
        // cleared the device receipt, including completed and deleted rows.
        final outcome = await _reconcileTask(
          binding.taskUuid,
          allowPermissionPrompt: false,
        );
        if (outcome == TaskReminderQualification.unavailable) unavailable++;
      } on LocalDataWorkAdmissionException {
        rethrow;
        // log-hygiene: ignore reported by _reportNativeRetry via LogEvents.syncPushItemDegraded
      } catch (error) {
        _reportNativeRetry();
        retries++;
      }
    }
    final upper =
        (await _db
                .customSelect('SELECT MAX(id) AS last FROM tasks')
                .getSingle())
            .readNullable<int>('last') ??
        0;
    var after = 0;
    while (after < upper) {
      _requireReminderGraph();
      final page =
          await (_db.select(_db.tasks)
                ..where(
                  (t) =>
                      t.id.isBiggerThanValue(after) &
                      t.id.isSmallerOrEqualValue(upper) &
                      (t.reminderNotificationId.isNotNull() |
                          (t.remindAt.isBiggerThanValue(DateTime.now()) &
                              t.status.equals('open') &
                              t.isDeleted.equals(false))),
                )
                ..orderBy([(t) => OrderingTerm.asc(t.id)])
                ..limit(200))
              .get();
      _requireReminderGraph();
      if (page.isEmpty) break;
      for (final row in page) {
        if (!reconciled.add(row.taskUuid)) continue;
        try {
          final outcome = await _reconcileTask(
            row.taskUuid,
            allowPermissionPrompt: false,
          );
          if (outcome == TaskReminderQualification.unavailable) unavailable++;
        } on LocalDataWorkAdmissionException {
          rethrow;
          // log-hygiene: ignore reported by _reportNativeRetry via LogEvents.syncPushItemDegraded
        } catch (error) {
          _reportNativeRetry();
          retries++;
        }
      }
      after = page.last.id;
    }
    return TaskReminderReconciliationReport(
      unavailableCount: unavailable,
      retryCount: retries,
    );
  }

  void _requireReminderGraph() {
    if (isQuiescentMaintenanceOwned(_db.localDataIdentity)) return;
    _writeAdmission.barrier?.requireGeneration(
      _writeAdmission.identity,
      _writeAdmission.generation!,
    );
  }

  Future<T> _withReminderAdmission<T>(Future<T> Function() action) {
    if (isQuiescentMaintenanceOwned(_db.localDataIdentity)) return action();
    return _writeAdmission.run(action);
  }

  Future<T> _joinTaskNative<T>(String uuid, Future<T> Function() action) async {
    final previous = _taskReminderTails[uuid];
    final done = Completer<void>();
    _taskReminderTails[uuid] = done.future;
    try {
      await previous;
      _requireReminderGraph();
      return await action();
    } finally {
      done.complete();
      if (identical(_taskReminderTails[uuid], done.future)) {
        unawaited(_taskReminderTails.remove(uuid));
      }
    }
  }

  String _reminderIntent(Task row) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            row.taskUuid,
            row.title,
            row.notes,
            row.remindAt?.toUtc().toIso8601String(),
            row.status,
            row.isDeleted,
          ]),
        ),
      )
      .toString();

  Expression<bool> _reminderCas(
    $TasksTable t,
    Task row, {
    bool deviceIdCleared = false,
  }) =>
      t.id.equals(row.id) &
      t.taskUuid.equals(row.taskUuid) &
      t.localRevision.equals(row.localRevision) &
      t.updatedAt.equals(row.updatedAt) &
      t.title.equals(row.title) &
      (row.notes == null ? t.notes.isNull() : t.notes.equals(row.notes!)) &
      (row.remindAt == null
          ? t.remindAt.isNull()
          : t.remindAt.equals(row.remindAt!)) &
      t.status.equals(row.status) &
      t.isDeleted.equals(row.isDeleted) &
      (deviceIdCleared || row.reminderNotificationId == null
          ? t.reminderNotificationId.isNull()
          : t.reminderNotificationId.equals(row.reminderNotificationId!));

  Future<List<PendingNotificationRequest>> _nativeInventory() async {
    final rows = await _reminders!.listUnrestricted();
    _requireReminderGraph();
    if (rows.length > 4096) {
      throw const AgentReminderException(
        'native_inventory_excessive',
        'Retry after checking device notifications.',
      );
    }
    return rows;
  }

  Future<TaskReminderQualification> _reconcileTask(
    String uuid, {
    required bool allowPermissionPrompt,
  }) => _joinTaskNative(uuid, () async {
    for (var attempt = 0; attempt < 3; attempt++) {
      final outcome = await _reconcileOneTask(
        uuid,
        await _nativeInventory(),
        allowPermissionPrompt: allowPermissionPrompt && attempt == 0,
      );
      if (outcome == _TaskReminderAttempt.qualified) {
        return TaskReminderQualification.qualified;
      }
      if (outcome == _TaskReminderAttempt.unavailable) {
        return TaskReminderQualification.unavailable;
      }
    }
    throw const AgentReminderException(
      'native_task_changed',
      'Task saved; retry the device reminder.',
    );
  });

  Future<_TaskReminderAttempt> _reconcileOneTask(
    String uuid,
    List<PendingNotificationRequest> inventory, {
    required bool allowPermissionPrompt,
  }) async {
    final row = await (_db.select(
      _db.tasks,
    )..where((t) => t.taskUuid.equals(uuid))).getSingleOrNull();
    _requireReminderGraph();
    final owner = TaskReminderBinding.ownerFor(_db.localDataIdentity);
    final owned = <PendingNotificationRequest>[
      for (final request in inventory)
        if (TaskReminderBinding.parse(request.payload) case final binding?
            when binding.owner == owner && binding.taskUuid == uuid)
          request,
    ];
    final desired =
        row != null &&
        !row.isDeleted &&
        row.status == 'open' &&
        row.remindAt != null &&
        row.remindAt!.isAfter(DateTime.now());
    PendingNotificationRequest? matching;
    if (desired) {
      final copy = await _reminders!.deliveryCopy(row.title, row.notes ?? '');
      _requireReminderGraph();
      for (final request in owned) {
        final binding = TaskReminderBinding.parse(request.payload)!;
        if (binding.intentHash == _reminderIntent(row) &&
            request.title == copy.title &&
            request.body == copy.body &&
            matching == null) {
          matching = request;
        }
      }
    }
    final cancelled = <int>{};
    for (final request in owned) {
      if (request.id == matching?.id) continue;
      _requireReminderGraph();
      await _reminders!.cancelUnrestricted(request.id);
      cancelled.add(request.id);
    }
    if (row == null) return _TaskReminderAttempt.qualified;
    if (row.reminderNotificationId case final old?
        when old != matching?.id && !cancelled.contains(old)) {
      for (final request in inventory) {
        if (request.id != old) continue;
        final binding = TaskReminderBinding.parse(request.payload);
        if (ChatReminderBinding.parse(request.payload) != null) break;
        if (binding != null &&
            (binding.owner != owner || binding.taskUuid != uuid)) {
          break;
        }
        // A legacy device-local receipt remains compatible; a newly bound
        // notification belonging to another task/account is never cancelled.
        _requireReminderGraph();
        await _reminders!.cancelUnrestricted(old);
        break;
      }
    }
    _requireReminderGraph();
    final changed =
        await (_db.update(_db.tasks)..where((t) => _reminderCas(t, row))).write(
          TasksCompanion(reminderNotificationId: Value(matching?.id)),
        );
    if (changed == 0) return _TaskReminderAttempt.stale;
    if (!desired || matching != null) {
      return _TaskReminderAttempt.qualified;
    }
    final captured = row;
    final binding = TaskReminderBinding(
      owner: owner,
      taskUuid: captured.taskUuid,
      localId: captured.id,
      revision: captured.localRevision,
      intentHash: _reminderIntent(captured),
    );
    final ({int id, DateTime local}) scheduled;
    try {
      scheduled = await _reminders!.scheduleTask(
        binding: binding,
        title: captured.title,
        body: captured.notes ?? '',
        at: _localIsoWithOffset(captured.remindAt!),
        allowPermissionPrompt: allowPermissionPrompt,
        requireCurrent: _requireReminderGraph,
      );
    } on AgentReminderException catch (error) {
      if (error.code == 'notification_permission_denied' ||
          error.code == 'unsupported_on_platform' ||
          error.code == 'past_time' ||
          error.code == 'time_too_far') {
        return _TaskReminderAttempt.unavailable;
      }
      rethrow;
    }
    try {
      _requireReminderGraph();
      final installed =
          await (_db.update(
                _db.tasks,
              )..where((t) => _reminderCas(t, captured, deviceIdCleared: true)))
              .write(
                TasksCompanion(reminderNotificationId: Value(scheduled.id)),
              );
      if (installed == 1) return _TaskReminderAttempt.qualified;
    } catch (error, stack) {
      await _reminders.cancelUnrestricted(scheduled.id);
      Error.throwWithStackTrace(error, stack);
    }
    await _reminders.cancelUnrestricted(scheduled.id);
    return _TaskReminderAttempt.stale;
  }
}
