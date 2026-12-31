// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../async/bounded.dart';
import '../config/interaction_budgets.dart';
import '../../services/logging/app_logger.dart';
import '../../services/security/app_lock_service.dart';
import '../../services/agent/browser/agent_browser_session_service.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../../services/logging/recovery_diagnostics.dart';
import '../config/supabase_providers.dart';
import '../database/database.dart';
import '../database/database_encryption.dart';
import '../database/restore_open_guard.dart';
import '../errors/exceptions.dart';
import 'local_data_identity.dart';
import 'local_data_partition_hooks.dart';
import 'local_data_partition_state.dart';
import 'account_deletion.dart';
import 'account_deletion_cutover_progress.dart';
import '../../services/agent/browser/agent_browser_profile_gate.dart';

export 'local_data_partition_hooks.dart';
export 'local_data_partition_state.dart';

part 'local_data_work_admission_barrier.dart';
part 'quiescent_maintenance.dart';

/// Awaitable lease barrier for exports that hold an account-bound data graph.
///
/// Partition transitions stop new exports through [localDataPartitionAccessProvider]
/// before awaiting existing leases, so the database cannot close underneath an
/// operation that has already captured repositories.
final class LocalDataExportOperationBarrier {
  int _activeOperations = 0;
  Completer<void>? _idle;

  LocalDataExportOperationLease begin() {
    _activeOperations++;
    return LocalDataExportOperationLease._(this);
  }

  Future<void> waitForIdle() {
    if (_activeOperations == 0) return Future<void>.value();
    return (_idle ??= Completer<void>()).future;
  }

  void _release() {
    _activeOperations--;
    if (_activeOperations == 0) {
      _idle?.complete();
      _idle = null;
    }
  }
}

final class LocalDataExportOperationLease {
  LocalDataExportOperationLease._(this._barrier);

  LocalDataExportOperationBarrier? _barrier;

  void release() {
    _barrier?._release();
    _barrier = null;
  }
}

final localDataExportOperationBarrierProvider =
    Provider<LocalDataExportOperationBarrier>(
      (_) => LocalDataExportOperationBarrier(),
    );

final localDataPartitionControllerProvider =
    NotifierProvider<LocalDataPartitionController, LocalDataPartitionState>(
      LocalDataPartitionController.new,
    );

typedef _FailedSwitch = ({
  LocalDataPartitionState state,
  LocalDataWorkAdmissionBarrier admission,
  int generation,
});

/// Serializes identity changes and keeps the app fail-closed after any failed
/// data-boundary operation.
class LocalDataPartitionController extends Notifier<LocalDataPartitionState> {
  Future<void> _transitionTail = Future<void>.value();
  StreamSubscription<String?>? _authSubscription;

  /// From the moment a switch is announced, or a rebuild starts, until a
  /// rebuild finishes. Reopening an owner meanwhile resumes that work, so it
  /// erases nothing. Set before the first wait, which may end the switch.
  bool switchUnfinished = false;

  Future<void> Function()? _failedOperationRetry;
  _FailedSwitch? _lostKeySwitch;

  bool _ownsAccount(LocalDataIdentity target) =>
      ref.mounted &&
      !_accountDeletionOwnsIdentityTransition &&
      !ref.read(isAppLockedProvider) &&
      ref.read(localDataIdentityProvider) == target &&
      ref.read(supabaseClientProvider).auth.currentUser?.id == target.userId;

  /// Only the exact failed switch shown by the confirmation may be resumed.
  Future<bool> startFreshForAccount(LocalDataPartitionState failure) async {
    final failed = _lostKeySwitch;
    if (failed == null ||
        ref.read(isAppLockedProvider) ||
        !identical(failed.state, failure) ||
        !identical(state, failure)) {
      return false;
    }
    final target = failure.activeIdentity;
    final result = await _enqueueSwitch(
      target,
      () => _ownsAccount(target),
      failedSwitch: failed,
      recoverClose: true,
      confirmed: true,
    );
    return result.isReady && result.activeIdentity == target;
  }

  ({LocalDataIdentity identity, Future<void> Function() retry})?
  _failedMaintenance;
  bool _accountDeletionOwnsIdentityTransition = false;
  int _finishedIdentityTransitions = 0;

  /// Switches/deletion cutovers finished ready; maintenance never counts.
  int get finishedIdentityTransitions => _finishedIdentityTransitions;

  @override
  LocalDataPartitionState build() {
    ref.onDispose(() {
      final subscription = _authSubscription;
      if (subscription != null) {
        runDetachedAction(
          event: LogEvents.storageLocalDataObserverCleanupDegraded,
          within: InteractionBudgets.storage,
          action: subscription.cancel,
        );
      }
    });
    _failedOperationRetry = null;
    // Eagerly bind the admission barrier to the identity that this controller
    // publishes as ready. A transition must never discover it lazily after
    // quiescence has already begun.
    ref.read(localDataWorkAdmissionBarrierProvider);
    return LocalDataPartitionState.ready(ref.read(localDataIdentityProvider));
  }

  /// Follow Supabase auth changes after its persisted session has been
  /// restored. The startup caller initializes [localDataIdentityProvider]
  /// before attaching this stream. Only an identity that is already ready is
  /// skipped: a repeat after a failed or retired switch must still converge,
  /// so dropping raw repeats is the caller's job.
  void observeAuthenticatedUserIds(Stream<String?> userIds) {
    if (_authSubscription != null) {
      throw StateError('Auth identity observation is already active');
    }
    _authSubscription = userIds.listen((userId) {
      if (_accountDeletionOwnsIdentityTransition) return;
      final target = userId == null
          ? const LocalDataIdentity.guest()
          : LocalDataIdentity.authenticated(userId);
      if (state.isReady && state.activeIdentity == target) return;
      final activeIdentity = state.activeIdentity;
      unawaited(
        switchTo(target).catchError((Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            LogEvents.storageLocalDataPartitionSwitchFailed,
            fields: {
              'activeKind': LogValue.name(activeIdentity.kind),
              'targetKind': LogValue.name(target.kind),
            },
            error: error,
            stackTrace: stackTrace,
          );
          return LocalDataPartitionState.error(
            activeIdentity: activeIdentity,
            targetIdentity: target,
            errorCode: _sanitizedErrorCode(error),
          );
        }),
      );
    });
  }

  /// Retries the preserved boundary operation. Database replacements retry
  /// recovery only, because their install lease and candidate are consumed.
  Future<bool> retryFailedOperation() async {
    final retry = _failedOperationRetry;
    if (retry == null ||
        (state.accountFailure != null && ref.read(isAppLockedProvider)) ||
        (state.status != LocalDataPartitionStatus.error &&
            !state.isAccountDeletionPending)) {
      return false;
    }
    final committed = _failedMaintenance;
    final recovery = switch (ref.read(localDataPartitionHooksProvider)) {
      LocalDataCommittedMaintenanceRecovery owner => owner,
      _ => null,
    };
    if (committed != null &&
        identical(committed.retry, retry) &&
        recovery != null &&
        await recovery.hasPendingCommittedMaintenance(committed.identity)) {
      if (!ref.mounted ||
          state.status != LocalDataPartitionStatus.error ||
          ref.read(localDataIdentityProvider) != committed.identity) {
        return false;
      }
      // This new controller owner reads fresh graph/session evidence during
      // rebuild. It never calls the disposed caller's destructive callback.
      final result = await runQuiescentMaintenance(
        expectedIdentity: committed.identity,
        isCurrent: () =>
            ref.mounted &&
            ref.read(localDataIdentityProvider) == committed.identity,
        mutate: () async {
          if (!await recovery.hasPendingCommittedMaintenance(
            committed.identity,
          )) {
            throw StateError('Committed maintenance marker is unavailable');
          }
        },
        finalize: () async {
          if (await recovery.hasPendingCommittedMaintenance(
            committed.identity,
          )) {
            throw StateError('Committed maintenance recovery remains pending');
          }
        },
      );
      return result.success;
    }
    _failedOperationRetry = null;
    await retry();
    return true;
  }

  /// Called only after startup recovery verifies the durable intent is resolved.
  /// A retired deletion may have cleared its intent before losing authority;
  /// its replacement must resume ordinary auth observation after selection.
  Future<LocalDataPartitionState> finishStartupRecovery(
    LocalDataIdentity identity, {
    required bool Function() isCurrent,
  }) async {
    final result = await switchTo(identity, isCurrent: isCurrent);
    if (ref.mounted &&
        isCurrent() &&
        result.isReady &&
        result.activeIdentity == identity) {
      _accountDeletionOwnsIdentityTransition = false;
    }
    return result;
  }

  /// Runs committed database maintenance with all partition writers drained.
  /// A failed committed phase stays closed; retry resumes without repeating the
  /// mutation. The caller must make the mutation itself transactional.
  Future<LocalDataMaintenanceResult> runQuiescentMaintenance({
    required LocalDataIdentity expectedIdentity,
    required bool Function() isCurrent,
    required Future<void> Function() mutate,
    required Future<void> Function() finalize,
  }) => _enqueueMaintenance(
    expectedIdentity: expectedIdentity,
    isCurrent: isCurrent,
    mutate: mutate,
    finalize: finalize,
    progress: _MaintenanceProgress(),
  );

  Future<LocalDataMaintenanceResult> _enqueueMaintenance({
    required LocalDataIdentity expectedIdentity,
    required bool Function() isCurrent,
    required Future<void> Function() mutate,
    required Future<void> Function() finalize,
    required _MaintenanceProgress progress,
  }) {
    final result = Completer<LocalDataMaintenanceResult>();
    Future<void> retry() async {
      await _enqueueMaintenance(
        expectedIdentity: expectedIdentity,
        isCurrent: isCurrent,
        mutate: mutate,
        finalize: finalize,
        progress: progress,
      );
    }

    _transitionTail = _transitionTail.then((_) async {
      void requireCurrent() {
        if (!ref.mounted ||
            !isCurrent() ||
            ref.read(localDataIdentityProvider) != expectedIdentity) {
          throw const LocalDataWorkAdmissionException();
        }
      }

      try {
        requireCurrent();
        final idle = ref
            .read(localDataWorkAdmissionBarrierProvider)
            .closeAndWait();
        _announceSwitch(expectedIdentity, expectedIdentity);
        final hooks = ref.read(localDataPartitionHooksProvider);
        final authority = _MaintenanceAuthority(
          expectedIdentity,
          requireCurrent,
        );
        try {
          await runZoned(
            () => _executeQuiescentMaintenance(
              progress: progress,
              requireCurrent: requireCurrent,
              quiesce: () async {
                await idle;
                requireCurrent();
                await hooks.cancelChatStreamingIfActive();
                requireCurrent();
                await hooks.cancelAgentRunsIfActive();
                requireCurrent();
                await hooks.quiesceBackupsIfActive();
                requireCurrent();
                await ref
                    .read(localDataExportOperationBarrierProvider)
                    .waitForIdle();
                requireCurrent();
                await hooks.quiesceSyncIfActive();
              },
              mutate: mutate,
              close: hooks.closeDatabaseIfActive,
              rebuild: () => hooks.invalidateAndRebuild(expectedIdentity),
              finalize: finalize,
            ),
            zoneValues: {_maintenanceZoneKey: authority},
          );
        } finally {
          authority.active = false;
        }
        requireCurrent();
        state = LocalDataPartitionState.ready(expectedIdentity);
        ref
            .read(localDataPartitionAccessProvider.notifier)
            .setAccess(LocalDataPartitionAccess.ready);
        ref.read(localDataWorkAdmissionBarrierProvider).open(expectedIdentity);
        _failedOperationRetry = null;
        result.complete(
          LocalDataMaintenanceResult(
            success: true,
            committed: progress.committed,
            rebuilt: progress.rebuilt,
          ),
        );
      } catch (error, stackTrace) {
        if (ref.mounted &&
            ref.read(localDataIdentityProvider) == expectedIdentity) {
          state = LocalDataPartitionState.error(
            activeIdentity: expectedIdentity,
            targetIdentity: expectedIdentity,
            errorCode: _sanitizedErrorCode(error),
          );
          ref
              .read(localDataPartitionAccessProvider.notifier)
              .setAccess(LocalDataPartitionAccess.error);
          _failedOperationRetry = retry;
          _failedMaintenance = progress.committed
              ? (identity: expectedIdentity, retry: retry)
              : null;
        }
        AppLogger.instance.event(
          LogEvents.storageLocalDataPartitionSwitchFailed,
          error: error,
          stackTrace: stackTrace,
        );
        result.complete(
          LocalDataMaintenanceResult(
            success: false,
            committed: progress.committed,
            rebuilt: progress.rebuilt,
            errorCode: _sanitizedErrorCode(error),
          ),
        );
      }
    });
    return result.future;
  }

  /// Queue an identity transition. Failures resolve as an error state instead
  /// of escaping an auth-stream callback as an unhandled asynchronous error.
  Future<LocalDataPartitionState> switchTo(
    LocalDataIdentity targetIdentity, {
    bool Function()? isCurrent,
  }) => _enqueueSwitch(targetIdentity, isCurrent);

  Future<LocalDataPartitionState> _enqueueSwitch(
    LocalDataIdentity targetIdentity,
    bool Function()? isCurrent, {
    _FailedSwitch? failedSwitch,
    bool recoverClose = false,
    bool confirmed = false,
  }) {
    final result = Completer<LocalDataPartitionState>();
    _transitionTail = _transitionTail
        .then((_) async {
          // A switch ahead of Retry may have published another identity or
          // another failure, even when neither request has an auth callback.
          if (failedSwitch != null &&
              (!ref.mounted ||
                  !identical(state, failedSwitch.state) ||
                  !identical(
                    ref.read(localDataWorkAdmissionBarrierProvider),
                    failedSwitch.admission,
                  ) ||
                  failedSwitch.admission.graphGeneration !=
                      failedSwitch.generation)) {
            result.complete(ref.mounted ? state : failedSwitch.state);
            return;
          }
          final nextState = await _performSwitch(
            targetIdentity,
            isCurrent,
            recoverClose: recoverClose,
            confirmed: confirmed,
          );
          if (!result.isCompleted) result.complete(nextState);
          if (ref.mounted && (isCurrent?.call() ?? true)) {
            _failedOperationRetry = nextState.isReady
                ? null
                : _captureSwitchRetry(targetIdentity, isCurrent, nextState);
          }
        })
        .catchError((Object error, StackTrace stackTrace) async {
          // _performSwitch converts every boundary failure into blocked state.
          // This is a defensive chain reset so a programming error cannot
          // prevent a later explicit retry from being serialized.
          await ref.read(localDataWorkAdmissionBarrierProvider).closeAndWait();
          final activeIdentity = ref.read(localDataIdentityProvider);
          AppLogger.instance.event(
            LogEvents.storageLocalDataPartitionSwitchFailed,
            fields: {
              'activeKind': LogValue.name(activeIdentity.kind),
              'targetKind': LogValue.name(targetIdentity.kind),
            },
            error: error,
            stackTrace: stackTrace,
          );
          final blocked = LocalDataPartitionState.error(
            activeIdentity: activeIdentity,
            targetIdentity: targetIdentity,
            errorCode: _sanitizedErrorCode(error),
          );
          state = blocked;
          ref
              .read(localDataPartitionAccessProvider.notifier)
              .setAccess(LocalDataPartitionAccess.error);
          if (!result.isCompleted) result.complete(blocked);
          _failedOperationRetry = _captureSwitchRetry(
            targetIdentity,
            isCurrent,
            blocked,
          );
        });
    return result.future;
  }

  Future<void> Function() _captureSwitchRetry(
    LocalDataIdentity targetIdentity,
    bool Function()? isCurrent,
    LocalDataPartitionState failedState, {
    bool recoverClose = true,
  }) {
    final admission = ref.read(localDataWorkAdmissionBarrierProvider);
    final failedSwitch = (
      state: failedState,
      admission: admission,
      generation: admission.graphGeneration,
    );
    _lostKeySwitch = failedState.canStartFresh ? failedSwitch : null;
    // The sign-in operation's authority expires on return. An explicit
    // account retry must still own the current session and partition.
    final retryCurrent = failedState.accountFailure == null
        ? isCurrent
        : () => _ownsAccount(targetIdentity);
    return () async {
      // Only the saved Retry owns recovery. A regular switch gets the cached
      // close outcome without starting another settlement window.
      await _enqueueSwitch(
        targetIdentity,
        retryCurrent,
        failedSwitch: failedSwitch,
        recoverClose: recoverClose,
      );
    };
  }

  /// Erase the active authenticated account and publish Guest only after every
  /// local cleanup stage succeeds. The complete cutover shares the serialized
  /// transition queue with ordinary identity switches and database restores.
  /// [requireConfirmedIntent] also defers browser erasure until the pin is set.
  Future<LocalDataPartitionState> deleteActiveAccountAndSwitchToGuest({
    required LocalDataIdentity expectedIdentity,
    bool Function()? isCurrent,
    bool Function()? canRetry,
    bool requireConfirmedIntent = false,
    required Future<void> Function() deleteRemoteAccount,
    LocalDataAccountErasureIntent? Function()? confirmedRemoteIntent,
    required Future<void> Function() clearAuthStorage,
    required Future<void> Function() finalizeDeletion,
  }) {
    _accountDeletionOwnsIdentityTransition = true;
    var browserErased = false;
    Future<void> eraseBrowserProfile() async {
      if (browserErased) return;
      await ref
          .read(agentBrowserProfileGateProvider)
          .depart(trigger: BrowserEraseTrigger.accountDeletion);
      browserErased = true;
    }

    return _enqueueAccountDeletionCutover(
      expectedIdentity: expectedIdentity,
      isCurrent: isCurrent,
      canRetry: canRetry,
      eraseBrowserProfile: eraseBrowserProfile,
      requireConfirmedIntent: requireConfirmedIntent,
      deleteRemoteAccount: deleteRemoteAccount,
      clearAuthStorage: clearAuthStorage,
      finalizeDeletion: finalizeDeletion,
      progress: AccountDeletionCutoverProgress(
        confirmedRemoteIntent: confirmedRemoteIntent,
        intents: ref.read(localDataAccountErasureIntentPersistenceProvider),
        intentReadBudget: requireConfirmedIntent
            ? InteractionBudgets.storage
            : null,
      ),
    );
  }

  Future<LocalDataPartitionState> _enqueueAccountDeletionCutover({
    required LocalDataIdentity expectedIdentity,
    bool Function()? isCurrent,
    required bool Function()? canRetry,
    required Future<void> Function() eraseBrowserProfile,
    required bool requireConfirmedIntent,
    required Future<void> Function() deleteRemoteAccount,
    required Future<void> Function() clearAuthStorage,
    required Future<void> Function() finalizeDeletion,
    required AccountDeletionCutoverProgress progress,
  }) {
    const targetIdentity = LocalDataIdentity.guest();
    late final Future<void> Function() retry;
    retry = () async {
      await _enqueueAccountDeletionCutover(
        expectedIdentity: expectedIdentity,
        isCurrent: isCurrent,
        canRetry: canRetry,
        eraseBrowserProfile: eraseBrowserProfile,
        requireConfirmedIntent: requireConfirmedIntent,
        deleteRemoteAccount: deleteRemoteAccount,
        clearAuthStorage: clearAuthStorage,
        finalizeDeletion: finalizeDeletion,
        progress: progress,
      );
    };
    final result = Completer<LocalDataPartitionState>();
    _transitionTail = _transitionTail
        .then((_) async {
          final nextState = await _performAccountDeletionCutover(
            expectedIdentity: expectedIdentity,
            isCurrent: isCurrent,
            eraseBrowserProfile: eraseBrowserProfile,
            requireConfirmedIntent: requireConfirmedIntent,
            deleteRemoteAccount: deleteRemoteAccount,
            clearAuthStorage: clearAuthStorage,
            finalizeDeletion: finalizeDeletion,
            progress: progress,
          );
          if (!result.isCompleted) result.complete(nextState);
          if (ref.mounted && (isCurrent?.call() ?? true)) {
            _failedOperationRetry =
                nextState.isReady || !(canRetry?.call() ?? true) ? null : retry;
          }
        })
        .catchError((Object error, StackTrace stackTrace) async {
          if (!ref.mounted || !(isCurrent?.call() ?? true)) {
            if (!result.isCompleted) {
              result.complete(
                LocalDataPartitionState.error(
                  activeIdentity: expectedIdentity,
                  targetIdentity: targetIdentity,
                  errorCode: AppErrorCode.localDataWorkAdmissionBlocked,
                ),
              );
            }
            AppLogger.instance.event(
              LogEvents.storageAccountDeletionCutoverFailed,
              fields: {
                'errorCode': LogValue.errorCode(
                  accountDeletionErrorCode(error),
                ),
              },
              error: error,
              stackTrace: stackTrace,
            );
            return;
          }
          await ref.read(localDataWorkAdmissionBarrierProvider).closeAndWait();
          final blocked = _blockDeletion(error, stackTrace);
          if (!result.isCompleted) result.complete(blocked);
          _failedOperationRetry = (canRetry?.call() ?? true) ? retry : null;
        });
    return result.future;
  }

  /// Run a staged replacement of the active database under the same
  /// quiescence boundary used for account switches.
  Future<LocalDataPartitionOperationResult> replaceActiveDatabase({
    Future<void> Function()? prepare,
    required Future<void> Function() install,
    required bool Function(Object error) canResumePreviousDatabase,
    Future<void> Function()? finalizeBeforeCommit,
    Future<void> Function()? rollbackSidecars,
    LocalDataDatabaseReplacementStageReporter? onStage,
  }) {
    final identity = ref.read(localDataIdentityProvider);
    // Retry only recovery. Install callbacks retain a consumed restore lease
    // and may point at plaintext already removed by the failed operation.
    Future<void> retry() async {
      final errorCode =
          state.errorCode ?? AppErrorCode.databaseRestoreRecoveryUnavailable;
      final recovery = await runQuiescentMaintenance(
        expectedIdentity: identity,
        isCurrent: () =>
            ref.mounted && ref.read(localDataIdentityProvider) == identity,
        mutate: () async {},
        finalize: () async {},
      );
      if (!recovery.success &&
          ref.mounted &&
          ref.read(localDataIdentityProvider) == identity) {
        state = LocalDataPartitionState.error(
          activeIdentity: identity,
          targetIdentity: identity,
          errorCode: errorCode,
        );
        _failedOperationRetry = retry;
      }
    }

    final result = Completer<LocalDataPartitionOperationResult>();
    _transitionTail = _transitionTail
        .then((_) async {
          final operationResult = await _performDatabaseReplacement(
            prepare: prepare,
            install: install,
            canResumePreviousDatabase: canResumePreviousDatabase,
            finalizeBeforeCommit: finalizeBeforeCommit,
            rollbackSidecars: rollbackSidecars,
            onStage: onStage,
          );
          if (!result.isCompleted) result.complete(operationResult);
          _failedOperationRetry = state.status == LocalDataPartitionStatus.error
              ? retry
              : null;
        })
        .catchError((Object error, StackTrace stackTrace) async {
          await ref.read(localDataWorkAdmissionBarrierProvider).closeAndWait();
          final identity = ref.read(localDataIdentityProvider);
          AppLogger.instance.event(
            LogEvents.storageDatabaseReplacementFailed,
            fields: {
              'identityKind': LogValue.name(identity.kind),
              'recovered': LogValue.flag(false),
            },
            error: error,
            stackTrace: stackTrace,
          );
          state = LocalDataPartitionState.error(
            activeIdentity: identity,
            targetIdentity: identity,
            errorCode: AppErrorCode.databaseRestoreRecoveryUnavailable,
          );
          ref
              .read(localDataPartitionAccessProvider.notifier)
              .setAccess(LocalDataPartitionAccess.error);
          if (!result.isCompleted) {
            result.complete(
              const LocalDataPartitionOperationResult.failed(
                recoveredPreviousDatabase: false,
                errorCode: AppErrorCode.databaseRestoreRecoveryUnavailable,
              ),
            );
          }
          _failedOperationRetry = retry;
        });
    return result.future;
  }

  /// Content-free id linking one switch's start, step and terminal events.
  static int _nextSwitchOperationId = 0;

  void _announceSwitch(LocalDataIdentity active, LocalDataIdentity target) {
    if (active != target) switchUnfinished = true;
    state = LocalDataPartitionState.switching(
      activeIdentity: active,
      targetIdentity: target,
    );
    ref
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.switching);
  }

  Future<LocalDataPartitionState> _performSwitch(
    LocalDataIdentity targetIdentity,
    bool Function()? isCurrent, {
    required bool recoverClose,
    required bool confirmed,
  }) async {
    bool valid() => ref.mounted && (isCurrent?.call() ?? true);
    LocalDataPartitionState retired() => LocalDataPartitionState.error(
      activeIdentity: targetIdentity,
      targetIdentity: targetIdentity,
      errorCode: AppErrorCode.localDataWorkAdmissionBlocked,
    );
    if (!valid()) return retired();
    void checkAuthority() {
      if (!valid()) throw const LocalDataWorkAdmissionException();
    }

    final activeIdentity = ref.read(localDataIdentityProvider);
    if (activeIdentity == targetIdentity &&
        state.activeIdentity == targetIdentity &&
        state.isReady) {
      return state;
    }

    final admission = ref.read(localDataWorkAdmissionBarrierProvider);
    final admissionIdle = recoverClose
        ? admission._retryClose()
        : admission.closeAndWait();
    _announceSwitch(activeIdentity, targetIdentity);

    final hooks = ref.read(localDataPartitionHooksProvider);
    // Diagnostics only: `step` is the fixed token of the step being awaited,
    // so a stalled switch is located by its last finished step.
    final operationId = ++_nextSwitchOperationId;
    final elapsed = Stopwatch()..start();
    var step = 'admission_idle';
    void finishStep() {
      AppLogger.instance.event(
        LogEvents.storageLocalDataPartitionSwitchProgress,
        fields: {
          'step': LogValue.token(step),
          'elapsedMs': LogValue.elapsed(elapsed.elapsed),
          'operationId': LogValue.count(operationId),
        },
      );
      checkAuthority();
    }

    AppLogger.instance.event(
      LogEvents.storageLocalDataPartitionSwitchStarted,
      fields: {
        'operationId': LogValue.count(operationId),
        'activeKind': LogValue.name(activeIdentity.kind),
        'targetKind': LogValue.name(targetIdentity.kind),
      },
    );
    try {
      await admissionIdle;
      finishStep();
      step = 'cancel_chat_streaming';
      await hooks.cancelChatStreamingIfActive();
      finishStep();
      step = 'cancel_agent_runs';
      await hooks.cancelAgentRunsIfActive();
      finishStep();
      step = 'quiesce_backups';
      await hooks.quiesceBackupsIfActive();
      finishStep();
      step = 'export_idle';
      await ref.read(localDataExportOperationBarrierProvider).waitForIdle();
      finishStep();
      step = 'quiesce_sync';
      await hooks.quiesceSyncIfActive();
      finishStep();
      if (activeIdentity != targetIdentity) {
        step = 'browser_identity_erasure';
        final erase = ref.read(agentBrowserIdentityDepartureErasureProvider);
        await erase(activeIdentity, admission.closeAndWait(), targetIdentity);
        finishStep();
      }
      step = 'close_database';
      await hooks.closeDatabaseIfActive();
      finishStep();
      if (targetIdentity.isAuthenticated && hooks is LocalDataAccountRecovery) {
        step = 'recover_closed_account';
        await (hooks as LocalDataAccountRecovery).recoverClosedAccount(
          targetIdentity,
          confirmed: confirmed,
          checkAuthority: checkAuthority,
        );
        finishStep();
      }
      step = 'activate_identity';
      await ref
          .read(localDataIdentityProvider.notifier)
          .activate(targetIdentity);
      finishStep();
      step = 'activate_sync_confirmation';
      await ref
          .read(localDataSyncConfirmationProvider.notifier)
          .activate(targetIdentity);
      finishStep();
      step = 'rebuild';
      // Replaying a durable reset is safe only within this actual drained
      // identity switch, never from an unrelated caller observing switching.
      await _withQuiescentMaintenanceAuthority(
        targetIdentity,
        checkAuthority,
        () => hooks.invalidateAndRebuild(targetIdentity),
      );
      finishStep();

      final ready = LocalDataPartitionState.ready(targetIdentity);
      _finishedIdentityTransitions++;
      state = ready;
      ref
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      ref.read(localDataWorkAdmissionBarrierProvider).open(targetIdentity);
      AppLogger.instance.event(
        LogEvents.storageLocalDataPartitionOk,
        fields: {
          'identityKind': LogValue.name(targetIdentity.kind),
          'elapsedMs': LogValue.elapsed(elapsed.elapsed),
          'operationId': LogValue.count(operationId),
        },
      );
      return ready;
    } catch (error, stackTrace) {
      if (!valid()) {
        AppLogger.instance.event(
          LogEvents.storageLocalDataPartitionSwitchFailed,
          fields: {
            'step': LogValue.token(step),
            'elapsedMs': LogValue.elapsed(elapsed.elapsed),
            'operationId': LogValue.count(operationId),
          },
          error: error,
          stackTrace: stackTrace,
          localErrorDetail: true,
        );
        _publishRetiredTransition(retryFrom: activeIdentity);
        return retired();
      }
      final currentIdentity = ref.read(localDataIdentityProvider);
      final blocked = LocalDataPartitionState.error(
        activeIdentity: currentIdentity,
        targetIdentity: targetIdentity,
        errorCode: _sanitizedErrorCode(error),
        accountFailure:
            step == 'rebuild' &&
                targetIdentity.isAuthenticated &&
                currentIdentity == targetIdentity &&
                error is DatabaseEncryptionException &&
                error.identity == targetIdentity &&
                (error.reason == DatabaseEncryptionReason.missingKey ||
                    error.reason == DatabaseEncryptionReason.keyStoreUnreadable)
            ? DatabaseEncryptionException(
                'Account database unavailable',
                reason: error.reason,
                identity: targetIdentity,
              )
            : null,
      );
      state = blocked;
      ref
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.error);
      AppLogger.instance.event(
        LogEvents.storageLocalDataPartitionSwitchFailed,
        fields: {
          'activeKind': LogValue.name(currentIdentity.kind),
          'targetKind': LogValue.name(targetIdentity.kind),
          'step': LogValue.token(step),
          'elapsedMs': LogValue.elapsed(elapsed.elapsed),
          'operationId': LogValue.count(operationId),
        },
        error: error,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return blocked;
    }
  }

  /// A retired fenced transition must not leave the root boundary switching
  /// after quiescing the active graph. A switch publishes [retryFrom], the
  /// identity it started from, blocked: never its stale target, which may
  /// already be persisted. A retry rebuilds it, and only that rebuild reopens
  /// admission. A deletion cutover publishes the persisted identity (Guest
  /// only after erasure) with no retry. Only the running live deletion can
  /// retire its pending state. A queued successor can publish its own state
  /// when it takes the transition.
  void _publishRetiredTransition({
    LocalDataIdentity? retryFrom,
    LocalDataIdentity? retirePendingDeletionFor,
  }) {
    if (!ref.mounted ||
        state.status != LocalDataPartitionStatus.switching ||
        (state.isAccountDeletionPending &&
            state.activeIdentity != retirePendingDeletionFor)) {
      return;
    }
    final LocalDataIdentity active =
        retryFrom ?? ref.read(localDataIdentityProvider);
    state = LocalDataPartitionState.error(
      activeIdentity: active,
      targetIdentity: active,
      errorCode: AppErrorCode.localDataWorkAdmissionBlocked,
    );
    ref
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.error);
    _failedOperationRetry = retryFrom == null
        ? null
        : _captureSwitchRetry(retryFrom, null, state, recoverClose: false);
  }

  /// Publishes a server-confirmed pending operation without opening admission.
  /// The live cutover or startup recovery owner retains its retry schedule.
  void observeAccountDeletionPending(
    LocalDataIdentity expectedIdentity,
    RemoteAccountDeletionPending pending,
  ) {
    if (!ref.mounted ||
        !_accountDeletionOwnsIdentityTransition ||
        ref.read(localDataIdentityProvider) != expectedIdentity) {
      return;
    }
    state = LocalDataPartitionState.accountDeletionPending(expectedIdentity);
    ref
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.switching);
    AppLogger.instance.event(
      LogEvents.storageAccountDeletionCutoverProgress,
      fields: {
        'stage': LogValue.token('remote_delete_pending'),
        'retryDelay': LogValue.elapsed(pending.retryDelay),
        'retryable': LogValue.flag(pending.retryable),
      },
      error: pending,
    );
  }

  Future<LocalDataPartitionState> _performAccountDeletionCutover({
    required LocalDataIdentity expectedIdentity,
    bool Function()? isCurrent,
    required Future<void> Function() eraseBrowserProfile,
    required bool requireConfirmedIntent,
    required Future<void> Function() deleteRemoteAccount,
    required Future<void> Function() clearAuthStorage,
    required Future<void> Function() finalizeDeletion,
    required AccountDeletionCutoverProgress progress,
  }) async {
    LocalDataPartitionState retired() => LocalDataPartitionState.error(
      activeIdentity: expectedIdentity,
      targetIdentity: const LocalDataIdentity.guest(),
      errorCode: AppErrorCode.localDataWorkAdmissionBlocked,
    );
    bool valid() => ref.mounted && (isCurrent?.call() ?? true);
    if (!valid()) return retired();
    void checkAuthority() {
      if (!valid()) throw const LocalDataWorkAdmissionException();
      final identity = ref.read(localDataIdentityProvider);
      if (identity != expectedIdentity &&
          !(progress.identityActivated && identity.isGuest)) {
        throw const LocalDataWorkAdmissionException();
      }
    }

    final activeIdentity = ref.read(localDataIdentityProvider);
    const targetIdentity = LocalDataIdentity.guest();
    final admissionIdle = ref
        .read(localDataWorkAdmissionBarrierProvider)
        .closeAndWait();
    final canResumeActivatedGuest =
        progress.identityActivated && activeIdentity == targetIdentity;
    if (!expectedIdentity.isAuthenticated ||
        (activeIdentity != expectedIdentity && !canResumeActivatedGuest)) {
      await admissionIdle;
      final blocked = LocalDataPartitionState.error(
        activeIdentity: activeIdentity,
        targetIdentity: targetIdentity,
        errorCode: AppErrorCode.localAccountDeletionCutoverFailed,
      );
      AppLogger.instance.event(
        LogEvents.storageAccountDeletionCutoverFailed,
        fields: {'errorCode': LogValue.errorCode(blocked.errorCode!)},
      );
      state = blocked;
      ref
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.error);
      return blocked;
    }

    _announceSwitch(activeIdentity, targetIdentity);

    final hooks = ref.read(localDataPartitionHooksProvider);
    try {
      AppLogger.instance.event(LogEvents.storageAccountDeletionCutoverStarted);
      await admissionIdle;
      checkAuthority();
      if (!progress.quiesced) {
        await hooks.cancelChatStreamingIfActive();
        checkAuthority();
        await hooks.cancelAgentRunsIfActive();
        checkAuthority();
        await hooks.quiesceBackupsIfActive();
        checkAuthority();
        await ref.read(localDataExportOperationBarrierProvider).waitForIdle();
        checkAuthority();
        await hooks.quiesceSyncIfActive();
        checkAuthority();
        if (!requireConfirmedIntent) {
          await eraseBrowserProfile();
          checkAuthority();
        }
        progress.quiesced = true;
      }
      if (!progress.remoteDeleted) {
        await deleteRemoteAccount();
        checkAuthority();
        progress.remoteDeleted = true;
      }
      // Outside the send block: a Retry must not erase unchecked.
      final pinned = await progress.pinConfirmedIntent(checkAuthority);
      if (requireConfirmedIntent &&
          progress.confirmedIntent?.identity != expectedIdentity) {
        throw const AccountDeletionException(
          AppErrorCode.localAccountDeletionCutoverFailed,
        );
      }
      if (!progress.authStorageCleared) {
        if (requireConfirmedIntent) {
          await progress.recheckIntent('browser_erase', checkAuthority);
          checkAuthority();
          await eraseBrowserProfile();
          checkAuthority();
        }
        if (!pinned || requireConfirmedIntent) {
          await progress.recheckIntent('auth_clear', checkAuthority);
        }
        checkAuthority();
        await clearAuthStorage();
        checkAuthority();
        progress.authStorageCleared = true;
      }
      if (!progress.activeDataErased) {
        await _withQuiescentMaintenanceAuthority(
          expectedIdentity,
          checkAuthority,
          () async {
            await progress.recheckIntent('active_erase', checkAuthority);
            checkAuthority();
            await hooks.eraseActiveAccountData(expectedIdentity);
          },
        );
        checkAuthority();
        progress.activeDataErased = true;
      }
      if (!progress.databaseClosed) {
        await hooks.closeDatabaseIfActive();
        checkAuthority();
        progress.databaseClosed = true;
      }
      if (!progress.closedDatabaseErased) {
        await progress.recheckIntent('closed_erase', checkAuthority);
        checkAuthority();
        await hooks.eraseClosedAccountDatabase(expectedIdentity);
        checkAuthority();
        progress.closedDatabaseErased = true;
      }
      if (!progress.deletionFinalized) {
        await finalizeDeletion();
        checkAuthority();
        progress.deletionFinalized = true;
      }
      if (!progress.identityActivated) {
        await ref
            .read(localDataIdentityProvider.notifier)
            .activate(targetIdentity);
        progress.identityActivated = true;
        checkAuthority();
      }
      if (!progress.syncConfirmationActivated) {
        await ref
            .read(localDataSyncConfirmationProvider.notifier)
            .activate(targetIdentity);
        checkAuthority();
        progress.syncConfirmationActivated = true;
      }
      // The new Guest graph must settle device effects before admission opens,
      // under this same serialized cutover's exact target identity authority.
      await _withQuiescentMaintenanceAuthority(
        targetIdentity,
        checkAuthority,
        () => hooks.invalidateAndRebuild(targetIdentity),
      );
      checkAuthority();

      final ready = LocalDataPartitionState.ready(targetIdentity);
      _finishedIdentityTransitions++;
      state = ready;
      ref
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      ref.read(localDataWorkAdmissionBarrierProvider).open(targetIdentity);
      _accountDeletionOwnsIdentityTransition = false;
      AppLogger.instance.event(
        LogEvents.storageAccountDeletionCutoverOk,
        fields: {'targetKind': LogValue.name(targetIdentity.kind)},
      );
      return ready;
    } catch (error) {
      if (!valid()) {
        AppLogger.instance.event(
          LogEvents.storageAccountDeletionCutoverFailed,
          fields: {
            'errorCode': LogValue.errorCode(accountDeletionErrorCode(error)),
          },
          error: error,
        );
        // Durable deletion intent belongs to startup recovery; a stale owner's
        // destructive cutover is never offered as an in-app retry.
        _publishRetiredTransition(
          retirePendingDeletionFor: requireConfirmedIntent
              ? expectedIdentity
              : null,
        );
        return retired();
      }
      if (error is RemoteAccountDeletionPending && error.retryable) {
        observeAccountDeletionPending(expectedIdentity, error);
        return state;
      }
      return _blockDeletion(error);
    }
  }

  /// Blocks the partition on a failed deletion cutover, then logs the failure.
  LocalDataPartitionState _blockDeletion(Object error, [StackTrace? trace]) {
    final activeIdentity = ref.read(localDataIdentityProvider);
    final blocked = LocalDataPartitionState.error(
      activeIdentity: activeIdentity,
      targetIdentity: const LocalDataIdentity.guest(),
      errorCode: accountDeletionErrorCode(error),
    );
    state = blocked;
    ref
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.error);
    AppLogger.instance.event(
      LogEvents.storageAccountDeletionCutoverFailed,
      fields: {
        'activeKind': LogValue.name(activeIdentity.kind),
        'errorCode': LogValue.errorCode(blocked.errorCode!),
      },
      error: error,
      stackTrace: trace,
    );
    return blocked;
  }

  Future<LocalDataPartitionOperationResult> _performDatabaseReplacement({
    Future<void> Function()? prepare,
    required Future<void> Function() install,
    required bool Function(Object error) canResumePreviousDatabase,
    Future<void> Function()? finalizeBeforeCommit,
    Future<void> Function()? rollbackSidecars,
    LocalDataDatabaseReplacementStageReporter? onStage,
  }) async {
    final identity = ref.read(localDataIdentityProvider);
    final elapsed = Stopwatch()..start();
    var databaseClosed = false;
    Future<T> runStage<T>(
      LocalDataDatabaseReplacementStage stage,
      Future<T> Function() action,
    ) {
      return traceRecoveryStage<T>(
        operation: RecoveryDiagnosticOperation.databaseReplacement,
        stage: stage.name,
        totalElapsed: elapsed,
        action: () async {
          try {
            await onStage?.call(stage);
          } catch (error) {
            AppLogger.instance.event(
              LogEvents.storageDatabaseReplacementStageDegraded,
              fields: {'stage': LogValue.name(stage)},
              error: error,
              localErrorDetail: true,
            );
          }
          final graphStage =
              stage == LocalDataDatabaseReplacementStage.rebuildingProviders ||
              stage ==
                  LocalDataDatabaseReplacementStage
                      .recoveringPreviousDatabase ||
              stage == LocalDataDatabaseReplacementStage.finalizingRestore;
          // Graph recovery gets maintenance authority only after joined closure.
          if (!graphStage || !databaseClosed) return action();
          // Rebuilt writers must remain closed to ordinary work, but device
          // recovery needs the exact authority of this serialized replacement.
          return _withQuiescentMaintenanceAuthority(identity, () {
            if (!ref.mounted ||
                ref.read(localDataIdentityProvider) != identity ||
                ref.read(localDataPartitionAccessProvider) !=
                    LocalDataPartitionAccess.switching) {
              throw const LocalDataWorkAdmissionException();
            }
          }, action);
        },
      );
    }

    final admissionIdle = ref
        .read(localDataWorkAdmissionBarrierProvider)
        .closeAndWait();
    _announceSwitch(identity, identity);
    final hooks = ref.read(localDataPartitionHooksProvider);
    var quiescenceCompleted = false;
    var prepareCompleted = prepare == null;
    var installAttempted = false;
    var installCompleted = false;

    try {
      await runStage(
        LocalDataDatabaseReplacementStage.waitingForWorkAdmission,
        () => admissionIdle,
      );
      await runStage(
        LocalDataDatabaseReplacementStage.cancellingChatStreaming,
        hooks.cancelChatStreamingIfActive,
      );
      await runStage(
        LocalDataDatabaseReplacementStage.cancellingAgentRuns,
        hooks.cancelAgentRunsIfActive,
      );
      await runStage(
        LocalDataDatabaseReplacementStage.quiescingBackups,
        hooks.quiesceBackupsIfActive,
      );
      await runStage(
        LocalDataDatabaseReplacementStage.waitingForExports,
        () => ref.read(localDataExportOperationBarrierProvider).waitForIdle(),
      );
      await runStage(
        LocalDataDatabaseReplacementStage.quiescingSync,
        hooks.quiesceSyncIfActive,
      );
      quiescenceCompleted = true;
      if (prepare != null) {
        await runStage(
          LocalDataDatabaseReplacementStage.preparingReplacement,
          () => _withQuiescentMaintenanceAuthority(identity, () {
            if (!ref.mounted ||
                ref.read(localDataIdentityProvider) != identity ||
                ref.read(localDataPartitionAccessProvider) !=
                    LocalDataPartitionAccess.switching) {
              throw const LocalDataWorkAdmissionException();
            }
          }, prepare),
        );
      }
      prepareCompleted = true;
      await runStage(
        LocalDataDatabaseReplacementStage.closingDatabase,
        hooks.closeDatabaseIfActive,
      );
      databaseClosed = true;
      installAttempted = true;
      await runStage(
        LocalDataDatabaseReplacementStage.installingDatabase,
        install,
      );
      installCompleted = true;
      // Nobody else opens the new database until its last check has passed.
      await RestoreGuard.hold(identity, () async {
        await runStage(
          LocalDataDatabaseReplacementStage.rebuildingProviders,
          () => hooks.invalidateAndRebuild(identity),
        );
        await runStage(
          LocalDataDatabaseReplacementStage.finalizingRestore,
          () async {
            await AppDatabase.requireValidInProcessInstalledRestores();
            await finalizeBeforeCommit?.call();
            if (!await AppDatabase.finalizeInProcessInstalledRestores()) {
              throw StateError('Database restore finalization was incomplete');
            }
          },
        );
      });
      state = LocalDataPartitionState.ready(identity);
      ref
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      ref.read(localDataWorkAdmissionBarrierProvider).open(identity);
      return const LocalDataPartitionOperationResult.success();
    } catch (error) {
      if (!quiescenceCompleted) {
        return _blockDatabaseReplacement(identity, error);
      }
      if (!prepareCompleted) {
        try {
          // Preparation may refuse an intact database. Its graph can only be
          // replaced after all owners drain and the old database close joins.
          await runStage(
            LocalDataDatabaseReplacementStage.closingDatabase,
            hooks.closeDatabaseIfActive,
          );
          databaseClosed = true;
          await runStage(
            LocalDataDatabaseReplacementStage.recoveringPreviousDatabase,
            () => hooks.invalidateAndRebuild(identity),
          );
          state = LocalDataPartitionState.ready(identity);
          ref
              .read(localDataPartitionAccessProvider.notifier)
              .setAccess(LocalDataPartitionAccess.ready);
          ref.read(localDataWorkAdmissionBarrierProvider).open(identity);
          return LocalDataPartitionOperationResult.failed(
            recoveredPreviousDatabase: false,
            errorCode: _databaseReplacementErrorCode(error),
          );
        } catch (rebuildError) {
          return _blockDatabaseReplacement(identity, rebuildError);
        }
      }
      if (installCompleted) {
        var previousDatabaseRestored = false;
        await AppDatabase.abandonInProcessInstalledRestores();
        try {
          await runStage(
            LocalDataDatabaseReplacementStage.recoveringPreviousDatabase,
            () async {
              await RestoreGuard.discard(hooks.closeDatabaseIfActive);
              final recoveryMarkers =
                  await AppDatabase.rollbackInProcessInstalledRestores(
                    preserveRecoveryMarkers: true,
                  );
              // This receipt describes disk recovery even if graph recovery
              // below fails again. Callers must still restore preferences and
              // assets rather than treating the candidate as installed.
              previousDatabaseRestored = recoveryMarkers.isNotEmpty;
              try {
                await rollbackSidecars?.call();
                await hooks.invalidateAndRebuild(identity);
              } finally {
                AppDatabase.clearInProcessInstalledRestoreMarkers(
                  recoveryMarkers,
                );
              }
            },
          );
          state = LocalDataPartitionState.ready(identity);
          ref
              .read(localDataPartitionAccessProvider.notifier)
              .setAccess(LocalDataPartitionAccess.ready);
          ref.read(localDataWorkAdmissionBarrierProvider).open(identity);
          AppLogger.instance.event(
            LogEvents.storageDatabaseReplacementDegraded,
            fields: {
              'identityKind': LogValue.name(identity.kind),
              'phase': LogValue.token('finalization'),
              'recovered': LogValue.flag(true),
            },
            error: error,
          );
          return LocalDataPartitionOperationResult.failed(
            recoveredPreviousDatabase: true,
            errorCode: _databaseReplacementErrorCode(error),
          );
        } catch (rebuildError) {
          return _blockDatabaseReplacement(
            identity,
            rebuildError,
            recoveredPreviousDatabase: previousDatabaseRestored,
          );
        }
      }
      if (!installAttempted) {
        return _blockDatabaseReplacement(identity, error);
      }
      await rollbackSidecars?.call();
      final canResume = canResumePreviousDatabase(error);
      if (canResume) {
        try {
          await runStage(
            LocalDataDatabaseReplacementStage.recoveringPreviousDatabase,
            () => hooks.invalidateAndRebuild(identity),
          );
          state = LocalDataPartitionState.ready(identity);
          ref
              .read(localDataPartitionAccessProvider.notifier)
              .setAccess(LocalDataPartitionAccess.ready);
          ref.read(localDataWorkAdmissionBarrierProvider).open(identity);
          AppLogger.instance.event(
            LogEvents.storageDatabaseReplacementDegraded,
            fields: {
              'identityKind': LogValue.name(identity.kind),
              'phase': LogValue.token('installation'),
              'recovered': LogValue.flag(true),
            },
            error: error,
          );
          return LocalDataPartitionOperationResult.failed(
            recoveredPreviousDatabase: true,
            errorCode: _databaseReplacementErrorCode(error),
          );
        } catch (rebuildError) {
          return _blockDatabaseReplacement(identity, rebuildError);
        }
      }
      return _blockDatabaseReplacement(identity, error);
    }
  }

  LocalDataPartitionOperationResult _blockDatabaseReplacement(
    LocalDataIdentity identity,
    Object error, {
    bool recoveredPreviousDatabase = false,
  }) {
    final errorCode = recoveredPreviousDatabase
        ? AppErrorCode.databaseRestorePreviousDatabaseAvailable
        : AppErrorCode.databaseRestoreRecoveryUnavailable;
    state = LocalDataPartitionState.error(
      activeIdentity: identity,
      targetIdentity: identity,
      errorCode: errorCode,
    );
    ref
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.error);
    AppLogger.instance.event(
      LogEvents.storageDatabaseReplacementFailed,
      fields: {
        'identityKind': LogValue.name(identity.kind),
        'recovered': LogValue.flag(recoveredPreviousDatabase),
      },
      error: error,
    );
    return LocalDataPartitionOperationResult.failed(
      recoveredPreviousDatabase: recoveredPreviousDatabase,
      errorCode: errorCode,
    );
  }
}

String _databaseReplacementErrorCode(Object error) => error is LoggableError
    ? error.errorCode
    : AppErrorCode.databaseRestoreRecoveryUnavailable;

String _sanitizedErrorCode(Object? error) {
  if (error is LoggableError) return error.errorCode;

  // Legacy fallback: runtime-type-derived and therefore obfuscation-unstable.
  final code = error.runtimeType.toString().replaceAll(
    RegExp(r'[^A-Za-z0-9_.-]'),
    '_',
  );
  return code.isEmpty ? 'unknown_error' : code;
}
