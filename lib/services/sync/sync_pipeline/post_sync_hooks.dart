// SPDX-License-Identifier: MIT
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/database/database.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/database/tables.dart' hide SyncState;
import '../../../core/utils/log_ref.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../../logging/failure_diagnosis.dart';
import '../bounded_postgrest.dart';
import '../attachment_download_failure.dart';
import '../attachment_sync_service.dart'
    show AttachmentSyncFailure, AttachmentCycleResult, isAttachmentCycleTimeout;
import '../remote_blob_store.dart';
import '../sync_auth_service.dart';
import '../sync_health_monitor.dart';
import 'package:drift/drift.dart' show InsertMode;

import '../../local_data/workspace_ownership_label.dart';
import '../../storage/secure_storage_service.dart';
import '../sync_log.dart';
import '../sync_identity_guard.dart';
import '../sync_queue_manager.dart';
import '../sync_service.dart'
    show
        SyncBlockReason,
        SyncQuarantinedRow,
        SyncReasonException,
        SyncStateError,
        SyncHorizonUnavailableException,
        SyncResult,
        SyncRemainingWork,
        SyncState,
        SyncStatus,
        SyncStatusReason,
        syncDiagnosticDetail,
        writeDenialStatusReason;
import 'sync_state_machine.dart';
import 'settings_sync_outcome.dart';

/// Frozen snapshot of a single sync() run, passed to PostSyncHooks.finalize.
///
/// The numeric counters originate in the SyncProgressReporter and the
/// `_push.drain` / `_pull.apply` return values; the orchestrator copies them
/// into this struct just before invoking [PostSyncHooks.finalize].
class SyncRunSummary {
  final int totalPushed;
  final int totalPulled;

  final int totalConflicts;
  final AttachmentCycleResult attachmentCycle;

  /// Once-per-recovery attachment retries admitted during this cycle.
  final int releasedAttachmentHolds;
  final int remoteCleanupPendingCount;
  final int unavailableDeviceReminders;
  final int deviceReminderRetryCount;

  /// Remote rows retained behind the cursor until a required parent arrives.
  final int deferredDependencyCount;
  final String? writeBlockReason;
  final int pushDurationMs;
  final int pullDurationMs;
  final int attachmentDurationMs;
  final int totalDurationMs;
  final bool writesAllowed;
  final String? runId;

  /// Rows the pull fetched and decrypted but could not apply locally.
  final List<SyncQuarantinedRow> quarantined;

  const SyncRunSummary({
    required this.totalPushed,
    required this.totalPulled,
    required this.totalConflicts,
    this.attachmentCycle = const AttachmentCycleResult.skipped(),
    this.releasedAttachmentHolds = 0,
    this.remoteCleanupPendingCount = 0,
    this.unavailableDeviceReminders = 0,
    this.deviceReminderRetryCount = 0,
    this.deferredDependencyCount = 0,
    required this.writeBlockReason,
    required this.pushDurationMs,
    required this.pullDurationMs,
    required this.attachmentDurationMs,
    required this.totalDurationMs,
    this.writesAllowed = true,
    this.runId,
    this.quarantined = const [],
  });
}

/// Owns the tail end of every sync() run.
///
/// Responsibilities:
/// - reset failed-decryption attempts (passphrase is proven correct after
///   a successful pull),
/// - release old ordinary failures only where the audit can rebuild them,
/// - end-of-cycle self-healing audit: detect orphaned `pendingSync=true`
///   rows that lack a queue entry and enqueue them so the next cycle
///   picks them up,
/// - set the final SyncStatus (subscription-blocked, offline, idle),
/// - emit the "Sync complete" summary log,
/// - invoke the [onSyncComplete] callback (e.g. settings sync),
/// - update `last_sync_at` on the user_sync_profiles row (for the admin
///   dashboard's active-user view),
/// - record success / failure in SyncHealthMonitor.
///
/// The realtime pull path uses [runCallbackOnly] — it skips the audit,
/// status finalize, profile update, and health record because the
/// realtime pull is a partial sync, not a full cycle.
class PostSyncHooks {
  static const _queueCleanupInterval = Duration(hours: 24);

  final SyncTimeouts _timeouts;
  final AppDatabase _db;
  final SupabaseClient _supabase;
  final SyncStateMachine _state;
  final SyncQueueManager _queueManager;
  final SyncAuthService _auth;
  final SyncHealthMonitor _healthMonitor;

  final Future<void> Function()? _requireSyncOn;
  Future<void> Function()? _onSyncComplete;
  DateTime? _lastQueueCleanupAt;

  PostSyncHooks({
    required AppDatabase db,
    required SupabaseClient supabase,
    required SyncStateMachine state,
    required SyncQueueManager queueManager,
    required SyncAuthService auth,
    required SyncHealthMonitor healthMonitor,
    Future<void> Function()? requireSyncOn,
    SyncTimeouts timeouts = const SyncTimeouts(),
  }) : _timeouts = timeouts,
       _requireSyncOn = requireSyncOn,
       _db = db,
       _supabase = supabase,
       _state = state,
       _queueManager = queueManager,
       _auth = auth,
       _healthMonitor = healthMonitor;

  Future<T> _boundedPostSyncWrite<T>(
    Future<T> operation, {
    required String operationName,
  }) {
    return boundedRemote(
      operation,
      event: LogEvents.syncPushTimedOut,
      within: _timeouts.write,
      fields: {
        'entityType': LogValue.token('sync_profile'),
        'operation': LogValue.token(operationName),
        'budget': LogValue.elapsed(_timeouts.write),
      },
    );
  }

  void setOnSyncComplete(Future<void> Function()? callback) {
    _onSyncComplete = callback;
  }

  Future<void> Function()? get onSyncComplete => _onSyncComplete;

  /// Run every post-sync responsibility, in order, and return the
  /// `SyncResult` for the caller. Write blocks retain their precise reason so
  /// retryable client state cannot be presented as a subscription denial.
  Future<SyncResult> finalize(SyncRunSummary summary) async {
    summary.attachmentCycle.requireSuccessful();
    await _requireSyncOn?.call();
    // Reset failed decryption attempts on successful sync
    // (if we got here without encryption errors, passphrase is correct)
    if (summary.totalPulled > 0) {
      await _auth.resetFailedDecryptionAttempts();
    }

    // Run before the audit so pending work covered by the healing audit can be
    // rediscovered in this same cycle instead of waiting for another.
    await _cleanupQueueIfDue();

    final pendingCount = await _queueManager.getPendingCount();
    AppLogger.instance.event(
      LogEvents.syncPendingQueueObserved,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(summary.runId)),
        'count': LogValue.count(pendingCount),
        'phase': LogValue.token('before_audit'),
      },
    );

    final healedCount = await _runEndOfCycleAudit(summary, pendingCount);

    // Re-check queue after healing
    final remainingWork = SyncRemainingWork(
      localChanges: await _queueManager.getPendingCount(),
      serverCleanup: summary.remoteCleanupPendingCount,
      reminderRetries: summary.deviceReminderRetryCount,
      deferredDependencies: summary.deferredDependencyCount,
    );
    final finalPendingCount = remainingWork.pending;

    final quarantined = [...summary.quarantined];
    var callbackIncomplete = false;
    if (_onSyncComplete != null) {
      try {
        await _onSyncComplete!();
      } catch (e) {
        if (e is SettingsSyncIncomplete && e.blockedOnlyByDisabledDeviceSync) {
          // Device sync switched off is the user's setting, not a failed item:
          // every other setting landed, so the cycle counts as complete.
          AppLogger.instance.event(
            LogEvents.syncSyncSettingObserved,
            fields: {
              'runRef': LogValue.ref(SyncLog.runRef(summary.runId)),
              'source': LogValue.token('full'),
              'setting': LogValue.token('device_sync'),
              'enabled': LogValue.flag(false),
              'apiKeyBlockedReason': LogValue.token(
                e.result.apiKeyBlockedReason!,
              ),
            },
          );
        } else {
          // The callback wrapper predates blocked outcomes; the carried result
          // retains the refusal reason and the correct settings-state diagnosis.
          final failure = e is SettingsSyncIncomplete ? e.result : e;
          AppLogger.instance.event(
            LogEvents.syncPostSyncCallbackDegraded,
            fields: {
              'runRef': LogValue.ref(SyncLog.runRef(summary.runId)),
              'source': LogValue.token('full'),
              ...failureReasonFields(
                failure,
                fallbackCode: AppErrorCode.syncSettingsStateInvalid,
              ),
            },
            error: failure,
            localErrorDetail: true,
          );
          callbackIncomplete = true;
          quarantined.add(
            SyncQuarantinedRow(
              entityType: 'settings',
              syncRef: SyncLog.ref(null),
              step: e is SettingsSyncIncomplete && e.outcomeUnknown
                  ? 'settings_unknown'
                  : 'settings_retry',
              summary: stableDiagnosticErrorCode(failure, 'sync'),
            ),
          );
        }
      }
    }

    // Bound exported diagnostics independently of how many remote rows failed.
    // The legacy remote summary includes runtime type text, not an error code.
    for (final row in quarantined.take(5)) {
      AppLogger.instance.event(
        LogEvents.syncCycleDegraded,
        fields: {
          'kind': LogValue.token('quarantine_entry'),
          'entityType': LogValue.token(row.entityType),
          'step': LogValue.token(row.step),
          'errorCode': LogValue.errorCode(
            row.entityType == 'settings'
                ? row.summary
                : AppErrorCode.syncPullStateInvalid,
          ),
        },
      );
    }
    if (quarantined.length > 5) {
      AppLogger.instance.event(
        LogEvents.syncCycleDegraded,
        fields: {
          'kind': LogValue.token('quarantine_summary'),
          'quarantined': LogValue.count(quarantined.length),
          'omitted': LogValue.count(quarantined.length - 5),
        },
      );
    }

    final repairRequiredCount = await _queueManager.getRepairRequiredCount();
    // The settings above take a while; "off" must not end as "complete".
    await _requireSyncOn?.call();
    _setFinalStatus(
      summary,
      remainingWork,
      repairRequiredCount,
      quarantined,
      callbackIncomplete: callbackIncomplete,
    );

    final cycleEvent =
        summary.writeBlockReason == SyncBlockReason.subscriptionRequired ||
            summary.writeBlockReason == SyncBlockReason.serverWriteDenied ||
            SyncBlockReason.isRetryable(summary.writeBlockReason)
        ? LogEvents.syncCycleBlocked
        : quarantined.isNotEmpty || finalPendingCount > 0
        ? LogEvents.syncCycleDegraded
        : LogEvents.syncCycleOk;
    AppLogger.instance.event(
      cycleEvent,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(summary.runId)),
        'pushed': LogValue.count(summary.totalPushed),
        'pulled': LogValue.count(summary.totalPulled),
        'conflicts': LogValue.count(summary.totalConflicts),
        'remaining': LogValue.count(finalPendingCount),
        'localChanges': LogValue.count(remainingWork.localChanges),
        'serverCleanup': LogValue.count(remainingWork.serverCleanup),
        'reminderRetries': LogValue.count(remainingWork.reminderRetries),
        'deferredDependencies': LogValue.count(
          remainingWork.deferredDependencies,
        ),
        'healed': LogValue.count(healedCount),
        'releasedAttachmentHolds': LogValue.count(
          summary.releasedAttachmentHolds,
        ),
        'quarantined': LogValue.count(quarantined.length),
        'pushMs': LogValue.elapsed(
          Duration(milliseconds: summary.pushDurationMs),
        ),
        'pullMs': LogValue.elapsed(
          Duration(milliseconds: summary.pullDurationMs),
        ),
        'attachMs': LogValue.elapsed(
          Duration(milliseconds: summary.attachmentDurationMs),
        ),
        'elapsedMs': LogValue.elapsed(
          Duration(milliseconds: summary.totalDurationMs),
        ),
        if (summary.writeBlockReason != null)
          'reason': LogValue.token(summary.writeBlockReason!),
        if (summary.writeBlockReason ==
            SyncBlockReason.changeHorizonUnavailable)
          'errorCode': LogValue.errorCode(
            AppErrorCode.syncChangeHorizonUnavailable,
          ),
      },
    );

    if (summary.writesAllowed &&
        !callbackIncomplete &&
        !SyncBlockReason.isRetryable(summary.writeBlockReason)) {
      await _updateProfileLastSyncAt();
    }

    if (summary.writeBlockReason == SyncBlockReason.subscriptionRequired ||
        summary.writeBlockReason == SyncBlockReason.serverWriteDenied) {
      final reason = writeDenialStatusReason(summary.writeBlockReason);
      _healthMonitor.recordFailure(reason: reason.code);
      return SyncResult(
        remainingWork: remainingWork,
        success: false,
        pushedCount: summary.totalPushed,
        pulledCount: summary.totalPulled,
        conflictCount: summary.totalConflicts,
        unavailableDeviceReminders: summary.unavailableDeviceReminders,
        repairRequiredCount: repairRequiredCount,
        reason: reason,
        error: reason.code,
      );
    }
    if (quarantined.isNotEmpty) {
      // Reported ahead of the pending-queue check because it is the more
      // specific cause: unapplied rows are usually why items are still queued.
      // The run genuinely moved data, but calling it a success would hide a
      // part of the account that is not converging.
      _healthMonitor.recordFailure(reason: _quarantineReason(quarantined));
      return SyncResult.partial(
        remainingWork: remainingWork,
        quarantined: quarantined,
        remainingPendingCount: finalPendingCount,
        pushedCount: summary.totalPushed,
        pulledCount: summary.totalPulled,
        conflictCount: summary.totalConflicts,
        unavailableDeviceReminders: summary.unavailableDeviceReminders,
        repairRequiredCount: repairRequiredCount,
      );
    }
    if (SyncBlockReason.isRetryable(summary.writeBlockReason)) {
      final reason = summary.writeBlockReason == SyncBlockReason.writesPaused
          ? SyncStatusReason.encryptionUpgradePreparing
          : SyncStatusReason.pendingRetry;
      return SyncResult(
        remainingWork: remainingWork,
        success: false,
        pushedCount: summary.totalPushed,
        pulledCount: summary.totalPulled,
        conflictCount: summary.totalConflicts,
        unavailableDeviceReminders: summary.unavailableDeviceReminders,
        repairRequiredCount: repairRequiredCount,
        reason: reason,
        error: summary.writeBlockReason,
      );
    }
    if (finalPendingCount > 0 || repairRequiredCount > 0) {
      final reason = repairRequiredCount > 0
          ? SyncStatusReason.localRepairRequired
          : summary.deferredDependencyCount > 0
          ? SyncStatusReason.pendingDependencies
          : SyncStatusReason.pendingRetry;
      _healthMonitor.recordFailure(
        reason: '$finalPendingCount client sync obligations remain pending',
      );
      return SyncResult(
        remainingWork: remainingWork,
        success: false,
        pushedCount: summary.totalPushed,
        pulledCount: summary.totalPulled,
        conflictCount: summary.totalConflicts,
        unavailableDeviceReminders: summary.unavailableDeviceReminders,
        repairRequiredCount: repairRequiredCount,
        remainingPendingCount: finalPendingCount,
        reason: reason,
        error: reason.code,
      );
    }
    await _recordWorkspaceOwnership();
    _healthMonitor.recordSuccess();
    return SyncResult.success(
      remainingWork: remainingWork,
      pushedCount: summary.totalPushed,
      pulledCount: summary.totalPulled,
      conflictCount: summary.totalConflicts,
      unavailableDeviceReminders: summary.unavailableDeviceReminders,
      repairRequiredCount: repairRequiredCount,
    );
  }

  /// Stamp this workspace with a durable, opaque proof of who owns it.
  ///
  /// Recorded on a clean authenticated sync because that is the moment the
  /// workspace gains the cloud linkage which later makes ownership ambiguous:
  /// a legacy workspace that was synced by *some* account, with nothing on
  /// disk saying which, cannot be auto-imported safely. Labels close that gap
  /// going forward. A workspace that never syncs never gains the linkage and
  /// so never needs one.
  ///
  /// Deliberately best effort: failing to write a label must never fail a sync
  /// that otherwise succeeded. The cost of a missing label is a prompt on some
  /// future upgrade, not data loss.
  Future<void> _recordWorkspaceOwnership() async {
    try {
      final userId = _auth.userId;
      if (userId == null || userId.isEmpty) return;

      final storage = SecureStorageService();
      var installSecret = await storage.readWorkspaceOwnerInstallSecret();
      if (installSecret == null || installSecret.isEmpty) {
        installSecret = WorkspaceOwnershipLabel.generateInstallSecret();
        await storage.writeWorkspaceOwnerInstallSecret(installSecret);
      }

      final label = WorkspaceOwnershipLabel.compute(
        installSecret: installSecret,
        userId: userId,
      );
      await _db
          .into(_db.workspaceOwners)
          .insert(
            WorkspaceOwnersCompanion.insert(ownerLabel: label),
            mode: InsertMode.insertOrIgnore,
          );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncWorkspaceLabelTrace,
        fields: {
          'reason': LogValue.token('write_failed'),
          'errorCode': LogValue.errorCode(stableDiagnosticErrorCode(e, 'sync')),
        },
        error: e,
      );
    }
  }

  /// Health reason naming what did not converge, and one concrete example.
  String _quarantineReason(List<SyncQuarantinedRow> quarantined) {
    final byType = <String, int>{};
    for (final row in quarantined) {
      byType[row.entityType] = (byType[row.entityType] ?? 0) + 1;
    }
    final breakdown = byType.entries
        .map((entry) => '${entry.key}=${entry.value}')
        .join(', ');
    return '${quarantined.length} unapplied '
        '${quarantined.length == 1 ? 'row' : 'rows'} ($breakdown); '
        'first: ${quarantined.first}';
  }

  /// Invoke only the post-sync callback. Used by the realtime trigger,
  /// which runs a partial sync (no audit, no profile update). Logs under
  /// the "Realtime post-sync callback" label so log readers can tell the
  /// trigger source apart from full-sync failures.
  Future<void> runCallbackForRealtime() async {
    if (_onSyncComplete != null) {
      try {
        await _onSyncComplete!();
      } catch (e) {
        final failure = e is SettingsSyncIncomplete ? e.result : e;
        AppLogger.instance.event(
          LogEvents.syncPostSyncCallbackDegraded,
          fields: {
            'source': LogValue.token('realtime'),
            ...failureReasonFields(
              failure,
              fallbackCode: AppErrorCode.syncSettingsStateInvalid,
            ),
          },
          error: failure,
          localErrorDetail: true,
        );
      }
    }
  }

  /// Records the original failure or unknown deadline outcome and its status.
  SyncResult finalizeError(
    Object e,
    StackTrace stackTrace, {
    String? runId,
    int attachmentDurationMs = 0,
    String stateFailureCode = AppErrorCode.syncFinalizeStateInvalid,
  }) {
    final unwrapped = SyncLog.unwrapCause(e);
    final cause = unwrapped is AttachmentSyncFailure
        ? SyncLog.unwrapCause(unwrapped.cause)
        : unwrapped;
    final detail = cause is SyncHorizonUnavailableException
        ? SyncBlockReason.changeHorizonUnavailable
        : syncDiagnosticDetail(cause, fallback: SyncLog.errorSummary(e));
    final timedOut = isAttachmentCycleTimeout(cause);
    final blob = switch (cause) {
      RemoteBlobStoreException() => cause,
      AttachmentDownloadFailure(cause: final RemoteBlobStoreException blob)
          when !timedOut && _isNonTimeoutOfflineBlob(blob) =>
        blob,
      _ => null,
    };
    final blobOffline = blob?.knownOffline ?? false;
    final offline =
        blobOffline ||
        (!timedOut &&
            diagnoseFailure(
                  cause,
                  fallbackCode: AppErrorCode.boundedOperationFailed,
                ).code ==
                AppErrorCode.networkUnavailable);
    final migrationChanged =
        cause is SyncStateError &&
        cause.errorCode == AppErrorCode.syncMigrationRowChanged;
    final blocked =
        migrationChanged ||
        cause is SyncOwnershipException ||
        cause is SyncHorizonUnavailableException ||
        (cause is SyncReasonException &&
            const {
              SyncStatusReason.encryptionUpgradeBlocked,
              SyncStatusReason.aadUpgradeBlocked,
              SyncStatusReason.encryptionUpgradePreparing,
              SyncStatusReason.aadUpgradePreparing,
            }.contains(cause.reason));
    final reason =
        migrationChanged ||
            cause is SyncOwnershipException ||
            cause is SyncHorizonUnavailableException
        ? SyncStatusReason.pendingRetry
        : offline
        ? SyncStatusReason.networkErrorWillRetry
        : cause is SyncReasonException
        ? cause.reason
        : SyncStatusReason.fullSyncFailed;
    final status = SyncStatus(
      state: offline ? SyncState.offline : SyncState.error,
      lastSyncTime: _state.currentStatus.lastSyncTime,
      reason: reason,
      errorMessage: detail,
      diagnosticFailureRef: blob?.sourceFailureRef,
    );
    final diagnostic = AttachmentDownloadFailure.forDiagnostics(cause);
    AppLogger.instance.event(
      timedOut
          ? LogEvents.syncCycleTimedOut
          : blocked
          ? LogEvents.syncCycleBlocked
          : blobOffline
          ? LogEvents.syncCycleDegraded
          : LogEvents.syncCycleFailed,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'attachMs': LogValue.elapsed(
          Duration(milliseconds: attachmentDurationMs),
        ),
        'sourceFailureRef': LogValue.token(status.diagnosticFailureRef),
        ...syncCycleFailureFields(diagnostic, stateCode: stateFailureCode),
        'syncPhase': LogValue.token(
          blob?.syncPhase ??
              enumToken(
                (_state.currentStatus.reason ?? SyncStatusReason.syncing).name,
              ),
        ),
        'enginePhase': LogValue.name(
          _state.currentStatus.reason ?? SyncStatusReason.syncing,
        ),
        'retryState': LogValue.token(
          offline
              ? 'on_resume'
              : timedOut
              ? 'outcome_unknown'
              : blocked
              ? 'next_cycle'
              : 'caller_policy',
        ),
      },
      error: diagnostic,
      stackTrace: stackTrace,
    );
    if (!blocked) _healthMonitor.recordFailure(reason: detail);
    _state.setStatus(status);
    return SyncResult.failure(detail, reason: reason, cause: e);
  }

  Future<int> _runEndOfCycleAudit(
    SyncRunSummary summary,
    int pendingCount,
  ) async {
    // === SYNC DIAGNOSTIC: End Audit + Self-Healing ===
    // Detect orphaned records (pendingSync=true WITHOUT queue entry)
    final orphanConvRows = await _db
        .customSelect(SyncPendingAudit.orphanQueries['conversation']!)
        .get();
    final orphanMsgRows = await _db
        .customSelect(SyncPendingAudit.orphanQueries['message']!)
        .get();
    final orphanCostRows = await _db
        .customSelect(SyncPendingAudit.orphanQueries['cost_event']!)
        .get();
    final orphanAgentRunRows = await _db
        .customSelect(SyncPendingAudit.orphanQueries['agent_run']!)
        .get();

    AppLogger.instance.event(
      LogEvents.syncCycleAuditObserved,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(summary.runId)),
        'queuePending': LogValue.count(pendingCount),
        'orphanConvs': LogValue.count(orphanConvRows.length),
        'orphanMessages': LogValue.count(orphanMsgRows.length),
        'orphanCosts': LogValue.count(orphanCostRows.length),
        'orphanAgentRuns': LogValue.count(orphanAgentRunRows.length),
        'pushed': LogValue.count(summary.totalPushed),
        'pulled': LogValue.count(summary.totalPulled),
        'conflicts': LogValue.count(summary.totalConflicts),
      },
    );

    // Self-healing: enqueue any orphaned records so they get pushed
    // on the next sync cycle. Catches legacy data from before the
    // enqueue-on-write fix and any future code paths that flip
    // pendingSync without creating a queue entry.
    int healedCount = 0;

    if (orphanConvRows.isNotEmpty) {
      AppLogger.instance.event(
        LogEvents.syncOrphanHealProgress,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(summary.runId)),
          'entityType': LogValue.token('conversation'),
          'count': LogValue.count(orphanConvRows.length),
        },
      );
      for (final r in orphanConvRows) {
        final id = r.read<int>('id');
        final syncId = r.readNullable<String>('sync_id');
        await _queueManager.enqueue(
          entityType: 'conversation',
          entityId: id,
          syncId: syncId,
          operation: syncId != null
              ? SyncOperation.update
              : SyncOperation.create,
          skipIfExists: true,
        );
        healedCount++;
      }
    }

    if (orphanMsgRows.isNotEmpty) {
      AppLogger.instance.event(
        LogEvents.syncOrphanHealProgress,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(summary.runId)),
          'entityType': LogValue.token('message'),
          'count': LogValue.count(orphanMsgRows.length),
        },
      );
      for (final r in orphanMsgRows) {
        final id = r.read<int>('id');
        final syncId = r.readNullable<String>('sync_id');
        await _queueManager.enqueue(
          entityType: 'message',
          entityId: id,
          syncId: syncId,
          operation: syncId != null
              ? SyncOperation.update
              : SyncOperation.create,
          skipIfExists: true,
        );
        healedCount++;
      }
    }

    if (orphanCostRows.isNotEmpty) {
      AppLogger.instance.event(
        LogEvents.syncOrphanHealProgress,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(summary.runId)),
          'entityType': LogValue.token('cost_event'),
          'count': LogValue.count(orphanCostRows.length),
        },
      );
      for (final r in orphanCostRows) {
        final id = r.read<int>('id');
        final syncId = r.readNullable<String>('sync_id');
        await _queueManager.enqueueCostEvent(costEventId: id, syncId: syncId);
        healedCount++;
      }
    }

    if (orphanAgentRunRows.isNotEmpty) {
      AppLogger.instance.event(
        LogEvents.syncOrphanHealProgress,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(summary.runId)),
          'entityType': LogValue.token('agent_run'),
          'count': LogValue.count(orphanAgentRunRows.length),
        },
      );
      for (final row in orphanAgentRunRows) {
        final id = row.read<int>('id');
        final syncId = row.readNullable<String>('sync_id');
        final isDeleted = row.read<bool>('is_deleted');
        final localRevision = row.read<int>('local_revision');
        if (syncId == null || syncId.isEmpty) {
          await _queueManager.enqueue(
            entityType: 'agent_run',
            entityId: id,
            operation: SyncOperation.create,
            skipIfExists: true,
          );
        } else {
          await _queueManager.enqueueAgentRun(
            runId: id,
            syncId: syncId,
            operation: isDeleted
                ? SyncOperation.delete
                : localRevision <= 1
                ? SyncOperation.create
                : SyncOperation.update,
            skipIfExists: true,
          );
        }
        healedCount++;
      }
    }

    if (healedCount > 0) {
      AppLogger.instance.event(
        LogEvents.syncOrphanHealOk,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(summary.runId)),
          'count': LogValue.count(healedCount),
        },
      );
    }

    return healedCount;
  }

  Future<void> _cleanupQueueIfDue() async {
    final now = DateTime.now();
    final lastCleanup = _lastQueueCleanupAt;
    // Full sync can run after every edit; limit maintenance to once per day.
    // Only audit-covered ordinary failures age out; other intents stay held.
    if (lastCleanup != null &&
        now.difference(lastCleanup) < _queueCleanupInterval) {
      return;
    }

    await _queueManager.cleanup();
    _lastQueueCleanupAt = now;
  }

  void _setFinalStatus(
    SyncRunSummary summary,
    SyncRemainingWork remainingWork,
    int repairRequiredCount,
    List<SyncQuarantinedRow> quarantined, {
    required bool callbackIncomplete,
  }) {
    final finalPendingCount = remainingWork.pending;
    if (summary.writeBlockReason == SyncBlockReason.subscriptionRequired ||
        summary.writeBlockReason == SyncBlockReason.serverWriteDenied) {
      final reason = writeDenialStatusReason(summary.writeBlockReason);
      // Confirmed policy failures need user-visible error state. Pull still
      // completed so locally available cloud data remains accessible.
      _state.setStatus(
        SyncStatus(
          remainingWork: remainingWork,
          unavailableDeviceReminders: summary.unavailableDeviceReminders,
          repairRequiredCount: repairRequiredCount,
          state: SyncState.error,
          reason: reason,
          errorMessage: reason.code,
          pendingChanges: finalPendingCount,
          lastSyncTime: callbackIncomplete
              ? _state.currentStatus.lastSyncTime
              : DateTime.now(),
        ),
      );
    } else if (quarantined.isNotEmpty) {
      // Keep the detailed diagnostics warning. The footer can use its warning
      // tone only when this is the sole remaining problem.
      _state.setStatus(
        SyncStatus(
          remainingWork: remainingWork,
          unavailableDeviceReminders: summary.unavailableDeviceReminders,
          repairRequiredCount: repairRequiredCount,
          state: SyncState.error,
          reason: SyncStatusReason.quarantinedItems,
          errorMessage: SyncBlockReason.isRetryable(summary.writeBlockReason)
              ? summary.writeBlockReason
              : SyncStatusReason.quarantinedItems.code,
          pendingChanges: finalPendingCount,
          lastSyncTime: callbackIncomplete
              ? _state.currentStatus.lastSyncTime
              : DateTime.now(),
        ),
      );
    } else if (SyncBlockReason.isRetryable(summary.writeBlockReason)) {
      _state.setStatus(
        SyncStatus(
          remainingWork: remainingWork,
          unavailableDeviceReminders: summary.unavailableDeviceReminders,
          repairRequiredCount: repairRequiredCount,
          state: SyncState.offline,
          progress: 0,
          reason: summary.writeBlockReason == SyncBlockReason.writesPaused
              ? SyncStatusReason.encryptionUpgradePreparing
              : SyncStatusReason.pendingRetry,
          errorMessage: summary.writeBlockReason,
          pendingChanges: finalPendingCount,
          lastSyncTime: _state.currentStatus.lastSyncTime,
        ),
      );
    } else if (finalPendingCount > 0 || repairRequiredCount > 0) {
      // A completed network cycle can still leave client work to retry.
      _state.setStatus(
        SyncStatus(
          remainingWork: remainingWork,
          unavailableDeviceReminders: summary.unavailableDeviceReminders,
          repairRequiredCount: repairRequiredCount,
          state: repairRequiredCount > 0 ? SyncState.error : SyncState.idle,
          progress: 0,
          reason: repairRequiredCount > 0
              ? SyncStatusReason.localRepairRequired
              : summary.deferredDependencyCount > 0
              ? SyncStatusReason.pendingDependencies
              : SyncStatusReason.pendingRetry,
          pendingChanges: finalPendingCount,
          lastSyncTime: callbackIncomplete
              ? _state.currentStatus.lastSyncTime
              : DateTime.now(),
        ),
      );
    } else {
      // Everything synced successfully
      _state.setStatus(
        SyncStatus(
          remainingWork: remainingWork,
          unavailableDeviceReminders: summary.unavailableDeviceReminders,
          repairRequiredCount: repairRequiredCount,
          state: SyncState.idle,
          progress: 1.0,
          reason: SyncStatusReason.complete,
          pendingChanges: 0,
          lastSyncTime: callbackIncomplete
              ? _state.currentStatus.lastSyncTime
              : DateTime.now(),
        ),
      );
    }
  }

  Future<void> _updateProfileLastSyncAt() async {
    try {
      final userId = _auth.userId;
      if (userId != null) {
        final result = await _boundedPostSyncWrite(
          _supabase
              .from('user_sync_profiles')
              .update({
                'last_sync_at': DateTime.now().toUtc().toIso8601String(),
              })
              .eq('id', userId)
              .select('id'),
          operationName: 'last_sync_at',
        );
        AppLogger.instance.event(
          LogEvents.syncProfileLastSyncTrace,
          fields: {
            'userRef': LogValue.ref(LogRef.uuid(userId)),
            'matched': LogValue.count(result.length),
          },
        );
      }
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncProfileLastSyncDegraded,
        error: e,
        localErrorDetail: true,
      );
    }
  }
}

bool _isNonTimeoutOfflineBlob(RemoteBlobStoreException blob) =>
    !blob.timedOut && blob.knownOffline;
