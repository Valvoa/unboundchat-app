// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../privacy/ai_transfer_consent_provider.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/database/database.dart';
import '../../core/database/database_encryption.dart'
    show DatabaseEncryptionException;
import '../../core/database/database_provider.dart';
import '../../core/database/restore_open_guard.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/departed_account_erasure.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_set_aside.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../core/local_data/startup_recovery_controller.dart';
import '../../core/utils/app_directories.dart';
import '../../features/agent/data/providers/agent_chat_settings_provider.dart';
import '../../features/byoc/data/byoc_setup_providers.dart';
import '../../features/byoc/data/account_provisioning_store.dart';
import '../../features/workspace/data/workspace_storage_paths.dart';
import '../../features/chat/data/providers/draft_provider.dart';
import '../../features/chat/data/providers/model_presets_provider.dart';
import '../../features/chat/data/providers/web_search_settings_provider.dart';
import '../../features/chat/presentation/providers/chat_providers.dart';
import '../../features/models/data/providers/model_settings_provider.dart';
import '../../features/models/data/repositories/model_repository.dart';
import '../../features/settings/data/providers/settings_backup_controller.dart';
import '../../features/settings/data/providers/budget_provider.dart';
import '../../features/tasks/data/tasks_providers.dart';
import '../../features/tasks/data/tasks_repository.dart';
import '../../features/settings/presentation/providers/backup_path_provider.dart';
import '../../features/settings/presentation/providers/backup_provider.dart';
import '../backup/backup_service.dart';
import '../e2e/device_key_store.dart';
import '../byoc/boot_admission_providers.dart';
import '../hermes/hermes_media_vault.dart';
import '../hermes/hermes_media_android_export.dart';
import '../agent/agent_orchestrator_service.dart';
import '../agent/agent_run_lifecycle.dart';
import '../chat/chat_streaming_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../logging/recovery_diagnostics.dart';
import '../helpers/helper_model_notifier.dart';
import '../privacy/privacy_settings_provider.dart';
import '../retention/chat_retention_provider.dart';
import '../settings/agent_semantic_memory_provider.dart';
import '../storage/desktop_preferences.dart';
import '../storage/windows_secure_store.dart';
import '../storage/secure_storage_provider.dart';
import '../storage/secure_storage_read_cache.dart';
import '../subscription/subscription_providers.dart';
import '../subscription/subscription_sync_service.dart';
import '../sync/sync_providers.dart';
import '../sync/sync_auth_service.dart';
import '../sync/sync_generation_reconciliation.dart';
import '../sync/sync_scheduler.dart';
import '../voice/audio_recorder_providers.dart' show transcriptionStateProvider;

/// Production implementation of the account-partition lifecycle boundary.
/// Optional services are inspected with `exists`. Cold account departure records
/// a durable cache erase intent without opening the outgoing database.
final class RiverpodLocalDataPartitionHooks
    implements
        LocalDataPartitionHooks,
        LocalDataCommittedMaintenanceRecovery,
        LocalDataAccountRecovery {
  RiverpodLocalDataPartitionHooks(this._ref);

  final Ref _ref;
  LocalDataIdentity? _closedMediaIdentity;
  LocalDataIdentity? _closedKeyIdentity;
  AppDatabase? _closedDatabase;

  /// The database a confirmed account deletion could not open. Only its files
  /// are left to erase, so nothing about it may stop the deletion any more.
  AppDatabase? _unopenableDatabase;

  @override
  Future<bool> hasPendingCommittedMaintenance(
    LocalDataIdentity identity,
  ) async {
    final database = _ref.read(databaseProvider);
    if (database.localDataIdentity != identity ||
        _ref.read(localDataIdentityProvider) != identity) {
      throw const LocalDataWorkAdmissionException();
    }
    final marker = await database
        .select(database.syncGenerationReconciliations)
        .getSingleOrNull();
    if (!_ref.mounted || _ref.read(localDataIdentityProvider) != identity) {
      throw const LocalDataWorkAdmissionException();
    }
    return marker != null;
  }

  LocalDataPartitionController get _controller =>
      _ref.read(localDataPartitionControllerProvider.notifier);

  @override
  Future<void> cancelChatStreamingIfActive() async {
    if (_ref.exists(chatStreamingServiceProvider)) {
      await _ref.read(chatStreamingServiceProvider).cancelAllSessionsAndWait();
    }
  }

  @override
  Future<void> cancelAgentRunsIfActive() async {
    if (_ref.exists(agentOrchestratorServiceProvider)) {
      await _ref.read(agentOrchestratorServiceProvider).cancelAllRunsAndWait();
    }
  }

  @override
  Future<void> quiesceBackupsIfActive() async {
    final backups = _ref.read(backupPartitionLifecycleProvider);
    await Future.wait([
      HermesMediaVault.quiescePartition(_ref.read(localDataIdentityProvider)),
      if (_ref.read(localDataIdentityProvider).namespace case final namespace?)
        HermesMediaAndroidExport.quiescePartition(namespace),
      backups.quiesce(),
    ]);
    await _ref.read(settingsBackupSchedulerProvider).unbindActiveIdentity();
  }

  @override
  Future<void> quiesceSyncIfActive() async {
    if (_ref.exists(byocSetupRetirementProvider)) {
      await _ref.read(byocSetupRetirementProvider).quiesce();
    }
    if (_ref.exists(syncServiceProvider)) {
      await _ref.read(syncServiceProvider).beginLocalDataPartitionSwitch();
    }
  }

  @override
  Future<void> recoverClosedAccount(
    LocalDataIdentity target, {
    required bool confirmed,
    required void Function() checkAuthority,
  }) async {
    final file = await AppDatabase.getDatabaseFile(identity: target);
    final pending = await LocalDataSetAside.hasPending(file);
    if (!pending && !confirmed) return;
    final setAside = LocalDataSetAside();
    if (!pending && !await setAside.keyStillMissing(file, target)) return;
    final package = pending ? null : await PackageInfo.fromPlatform();
    await setAside.run(
      checkAuthority: pending ? null : checkAuthority,
      database: file,
      identity: target,
      reason: pending ? null : 'missing_key',
      appVersion: package == null
          ? ''
          : '${package.version}+${package.buildNumber}',
    );
  }

  @override
  Future<void> closeDatabaseIfActive() async {
    SecureStorageReadCache.clearAll();
    try {
      final identity = _ref.read(localDataIdentityProvider);
      _closedKeyIdentity = identity;
      final transition = _ref.read(localDataPartitionControllerProvider);
      final leaving = (transition.targetIdentity ?? identity) != identity;
      final departingAccount = identity.isAuthenticated && leaving;
      if (_ref.exists(subscriptionSyncServiceProvider)) {
        await _ref.read(subscriptionSyncServiceProvider).quiesce();
      }
      final database = _ref.exists(databaseProvider)
          ? _ref.read(databaseProvider)
          : null;
      final unopenable =
          database != null && identical(database, _unopenableDatabase);
      if (departingAccount && !unopenable) {
        await SubscriptionSyncService.retireDepartingCache(
          identity.userId!,
          openDatabase: database?.hasOpened == true ? database : null,
        );
      }
      if (database != null) {
        var tracesLeft = false;
        if (unopenable) {
          await _closeReplaced(database);
        } else {
          tracesLeft = await _closeDatabase(database, leaving: leaving);
        }
        _closedMediaIdentity = database.localDataIdentity;
        if (!unopenable && _ref.exists(backupServiceProvider)) {
          await _ref.read(backupServiceProvider).protectCommittedMediaRestore();
        }
        // A restore already on record finishes forward and keeps the file.
        if (tracesLeft &&
            !AppDatabase.hasInProcessInstalledRestore(
              await database.resolveDatabaseFile(),
            )) {
          throw StateError('The kept database still holds agent traces');
        }
      }
    } finally {
      // Shutdown can itself read keys; discard those snapshots as well.
      SecureStorageReadCache.clearAll();
    }
  }

  /// Closes [database] and erases its private traces first. Resuming an
  /// unfinished switch erases nothing: it is about to reopen this owner, and
  /// one that failed after its close finds [database] already retired. Leaving
  /// never waits long for the erasure, nor stops for it, nor writes to a
  /// restore that is still to decide: what stays is in the owner's own
  /// encrypted database, beside the chats. Returns whether a file that is about
  /// to be discarded kept its traces; when starting fresh that stops the close.
  Future<bool> _closeDatabase(
    AppDatabase database, {
    required bool leaving,
  }) async {
    if (identical(database, _closedDatabase)) return false;
    final failure = await database.settledOpenFailure();
    final erases = leaving
        ? !AppDatabase.hasInstalledRestoreOf(database.localDataIdentity)
        : !_controller.switchUnfinished;
    var tracesLeft = false;
    if (erases && failure == null && database.hasOpened) {
      try {
        final erasure = database.clearPrivateAgentTraces();
        await (leaving ? erasure.timeout(InteractionBudgets.storage) : erasure);
      } catch (error) {
        if (!leaving && !RestoreGuard.discards) rethrow;
        tracesLeft = !leaving;
        _reportDegraded(
          leaving ? 'left_without_trace_erasure' : 'discarded_database_traces',
          error,
        );
      }
    }
    await _closeReplaced(database);
    if (!tracesLeft) _closedDatabase = database;
    return tracesLeft;
  }

  /// A connection that never opened has nothing to lose, and drift's close
  /// repeats why: whatever that says is no obstacle. Nothing at all may stop
  /// the close a confirmed deletion waits for.
  Future<void> _closeReplaced(AppDatabase database) async {
    try {
      await database.close();
    } catch (error) {
      if (database.hasOpened &&
          !identical(error, database.openFailure) &&
          !identical(database, _unopenableDatabase)) {
        rethrow;
      }
    }
  }

  /// Whether the rebuild needs a new connection. A [newOwner] may have its own
  /// already, which a live screen may be opening: a second one would collide
  /// with its start-up writes ("database is locked"). Once that open settles,
  /// it goes only if it failed. It goes at once if this process installed a
  /// restore that recovery may still move away: waiting would let that screen
  /// read it. Any other unfinished restore refuses to open. Decided before the
  /// graph resets, so nothing in it builds twice.
  Future<bool> _retireDatabase({required bool newOwner}) async {
    _closedDatabase = null;
    if (!newOwner || !_ref.exists(databaseProvider)) return true;
    final database = _ref.read(databaseProvider);
    Object? failure;
    if (!AppDatabase.hasInstalledRestoreOf(database.localDataIdentity)) {
      failure = await database.settledOpenFailure();
      if (failure == null) return false;
    }
    await _closeReplaced(database);
    if (failure != null) _reportDegraded('failed_open_replaced');
    return true;
  }

  void _reportDegraded(String stage, [Object? error]) =>
      AppLogger.instance.event(
        LogEvents.storageDatabaseCloseDegraded,
        fields: {'stage': LogValue.token(stage)},
        error: error,
      );

  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async {
    if (!identity.isAuthenticated) {
      throw StateError('Account deletion requires an authenticated partition');
    }
    final database = _ref.read(databaseProvider);
    final storage = _ref.read(secureStorageProvider);
    if (database.localDataIdentity != identity ||
        storage.localDataIdentity != identity) {
      throw StateError('Account deletion cleanup used the wrong partition');
    }

    void requireErasureOwner() {
      if (!isQuiescentMaintenanceOwned(identity) ||
          !_ref.mounted ||
          _ref.read(databaseProvider) != database ||
          _ref.read(localDataIdentityProvider) != identity) {
        throw const LocalDataWorkAdmissionException();
      }
    }

    final deviceQualified = await _ref
        .read(taskReminderServiceProvider)
        .eraseOwnedTaskReminders(
          identity: identity,
          requireCurrent: requireErasureOwner,
        );
    if (!deviceQualified) {
      AppLogger.instance.event(
        LogEvents.syncPushItemDegraded,
        fields: {
          'entityType': LogValue.token('task_reminder'),
          'reason': LogValue.token('device_unavailable'),
        },
      );
    }

    await eraseAiTransferConsentAccount(_ref, identity);
    final preferences = await SharedPreferences.getInstance();
    final customBackupRoot = preferences.getString(
      localDataPreferenceKey(identity, 'custom_backup_path'),
    );
    if (customBackupRoot != null && customBackupRoot.trim().isNotEmpty) {
      await eraseLocalDataAccountDirectories(
        identity,
        ownedDirectories: [
          localDataAccountCustomBackupDirectory(identity, customBackupRoot),
        ],
      );
    }
    await HermesMediaAndroidExport.quiescePartition(identity.namespace!);
    await HermesMediaVault.erasePartition(identity);
    final opened = await _opensForErasure(database, requireErasureOwner);
    if (opened) {
      // A whole-account wipe owns these device-local records outright. It must
      // never request cloud reconciliation, salt adoption, or per-file retry.
      await database.transaction(() async {
        await database.delete(database.runtimeV2SyncAliases).go();
        await database.delete(database.runtimeV2FileCleanupIntents).go();
        await database.delete(database.syncGenerationReconciliations).go();
        await _ref.read(conversationRepositoryProvider).wipeAllLocalData();
      });
    }
    // The server confirmed the deletion: the third and last erasure owner.
    await DeviceKeyStore(
      identity: identity,
    ).wipe(DepartedAccountErasure.accountDeletion(identity));
    await storage.deleteAccountNamespace();
    await eraseLocalDataAccountPreferences(identity, preferences: preferences);
    await eraseLocalDataAccountDirectories(identity);
    // Exact device-local stage debt is credited only after the whole physical
    // partition purge has settled. A failed purge leaves its SQL owner intact.
    if (opened) {
      await database.delete(database.workspacePublicationStages).go();
    }
  }

  /// The server has confirmed the deletion, so a database that does not open
  /// cannot hold it up, whatever the reason: its rows go with all its files
  /// once the partition closes. One that opens and then fails still stops the
  /// deletion, and the retry finds its files.
  Future<bool> _opensForErasure(
    AppDatabase database,
    void Function() requireOwner,
  ) async {
    try {
      await database.customSelect('SELECT 1').get();
      _unopenableDatabase = null;
      return true;
    } catch (error) {
      requireOwner();
      _unopenableDatabase = database;
      AppLogger.instance.event(
        LogEvents.storageAccountDeletionCutoverProgress,
        fields: {'stage': LogValue.token('database_rows_skipped')},
        error: error,
      );
      return false;
    }
  }

  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async {
    if (!identity.isAuthenticated) {
      throw StateError('Account deletion requires an authenticated partition');
    }
    await eraseLocalDataAccountDatabaseArtifacts(identity);
    await HermesMediaVault.releaseClosedPartition(identity);
    _closedMediaIdentity = null;
    _unopenableDatabase = null;
    await Future.wait([
      DesktopPreferences.eraseUnreadable(requiredForErasure: true),
      WindowsSecureStore.eraseUnreadable(),
    ]);
  }

  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity targetIdentity) async {
    SecureStorageReadCache.clearAll();
    _controller.switchUnfinished = true;
    final closedKeyIdentity = _closedKeyIdentity;
    final newOwner =
        closedKeyIdentity != null && closedKeyIdentity != targetIdentity;
    await traceProviderRebuild<void>(
      provider: 'closed_identity_resources',
      action: () async {
        if (newOwner) {
          // A transition only quiesces; it never erases device keys. A
          // startup failure, its Retry, a lost session or another sign-in keep
          // them. Only Sign out, Sign out everywhere and account deletion
          // erase, each with a DepartedAccountErasure for its own account.
          // Guest is a retained local partition, not a signed-out account.
          if (closedKeyIdentity.isGuest) {
            AppLogger.instance.event(
              LogEvents.apiBootAdmissionOk,
              fields: {'operation': LogValue.token('guest_partition_retained')},
            );
          }
          _closedKeyIdentity = null;
        }
        final closedIdentity = _closedMediaIdentity;
        if (closedIdentity != null && closedIdentity != targetIdentity) {
          await HermesMediaVault.releaseClosedPartition(closedIdentity);
          _closedMediaIdentity = null;
        }
      },
    );
    // Screens ask the new graph for data at once; recovery looks first. Inside
    // this hold nothing may wait for their queries, for example until a
    // connection has opened: they wait for the end of the hold.
    Future<void> reset({required bool replaceDatabase}) => RestoreGuard.hold(
      targetIdentity,
      () => _resetGraph(replaceDatabase: replaceDatabase),
    );
    final replaceDatabase = await _retireDatabase(newOwner: newOwner);
    await reset(replaceDatabase: replaceDatabase);
    // A screen may have been the first to open the kept connection meanwhile.
    if (!replaceDatabase && await _retireDatabase(newOwner: newOwner)) {
      await reset(replaceDatabase: true);
    }
    await _resumeGraph(targetIdentity);
  }

  /// Replaces the account's providers and finishes an interrupted restore.
  Future<void> _resetGraph({required bool replaceDatabase}) async {
    // These roots either retain database repositories, account-scoped secure
    // storage, auth subscriptions, encryption keys, or active in-memory state.
    // Dependents of databaseProvider/secureStorageProvider are invalidated by
    // Riverpod automatically; explicit roots cover services that use ref.read.
    await traceProviderRebuild<void>(
      provider: 'account_graph_invalidation',
      action: () {
        _ref.invalidate(chatStreamingServiceProvider);
        _ref.invalidate(bootAdmissionKeyAvailableProvider);
        _ref.invalidate(bootAdmissionProvider);
        _ref.invalidate(byocSetupControllerProvider);
        _ref.invalidate(byocSetupBindingsProvider);
        _ref.invalidate(byocSetupRetirementProvider);
        _ref.invalidate(agentOrchestratorServiceProvider);
        _ref.invalidate(agentRunLifecycleRegistryProvider);
        _ref.invalidate(syncServiceProvider);
        _ref.invalidate(syncAuthProvider);
        _ref.invalidate(syncEncryptionProvider);
        _ref.invalidate(syncQueueManagerProvider);
        _ref.invalidate(attachmentSyncServiceProvider);
        _ref.invalidate(syncConflictHandlerProvider);
        _ref.invalidate(agentChatSettingsProvider);
        _ref.invalidate(draftProvider);
        _ref.invalidate(transcriptionStateProvider);
        _ref.invalidate(modelPresetsProvider);
        _ref.invalidate(webSearchSettingsProvider);
        _ref.invalidate(modelsNotifierProvider);
        _ref.invalidate(selectedModelKeyProvider);
        _ref.invalidate(modelSettingsProvider);
        _ref.invalidate(lastUsedModelProvider);
        _ref.invalidate(recentModelsProvider);
        _ref.invalidate(helperModelSettingsProvider);
        _ref.invalidate(privacySettingsProvider);
        _ref.invalidate(chatRetentionSettingsProvider);
        _ref.invalidate(agentSemanticMemoryEnabledProvider);
        _ref.invalidate(budgetProvider);
        _ref.invalidate(backupPathProvider);
        _ref.invalidate(backupProgressProvider);
        _ref.invalidate(googleDriveStateProvider);
        _ref.invalidate(backupEncryptionStateProvider);
        _ref.invalidate(scheduledBackupSettingsProvider);
        _ref.invalidate(settingsBackupSchedulerProvider);
        _ref.invalidate(backupServiceProvider);
        if (replaceDatabase) _ref.invalidate(databaseProvider);
        _ref.invalidate(secureStorageProvider);
      },
    );
    await traceProviderRebuild<void>(
      provider: 'backup_service',
      action: () => _ref.read(backupServiceProvider).recoverPendingRestore(),
    );
  }

  Future<void> _resumeGraph(LocalDataIdentity targetIdentity) async {
    await traceProviderRebuild<void>(
      provider: 'database_workspace_recovery',
      action: () async {
        final database = _ref.read(databaseProvider);
        final storage = _ref.read(secureStorageProvider);
        if (database.localDataIdentity != targetIdentity) {
          throw StateError('Publication recovery used the wrong partition');
        }
        final publicationPending = await RestoreGuard.pass(
          () => (database.select(
            database.workspacePublicationStages,
          )..limit(1)).get(),
        );
        if (publicationPending.isNotEmpty) {
          final paths = await WorkspaceStoragePaths.forIdentity(targetIdentity);
          await RestoreGuard.pass(
            () => paths.recoverPublicationStages(database: database),
          );
        }
        final reconciliation = await RestoreGuard.pass(
          () => database
              .select(database.syncGenerationReconciliations)
              .getSingleOrNull(),
        );
        final cleanup = await RestoreGuard.pass(
          () => database.select(database.runtimeV2FileCleanupIntents).get(),
        );
        if (reconciliation != null || cleanup.isNotEmpty) {
          final auth = _ref.read(syncAuthProvider);
          await RestoreGuard.pass(
            () => completePendingSyncGenerationReconciliation(
              db: database,
              auth: auth,
            ),
          );
        }
        if (database.localDataIdentity != targetIdentity ||
            storage.localDataIdentity != targetIdentity) {
          throw StateError(
            'Account-bound provider rebuild used wrong identity',
          );
        }
      },
    );
    Future<void> reconcileReminders() async {
      if (!_ref.mounted ||
          _ref.read(localDataIdentityProvider) != targetIdentity) {
        throw const LocalDataWorkAdmissionException();
      }
      await traceProviderRebuild<void>(
        provider: 'tasks_repository',
        action: () {
          final tasks = _ref.read(tasksRepositoryProvider);
          return RestoreGuard.pass(() => _reconcileTaskReminderGraph(tasks));
        },
      );
    }

    if (!BackupService.deferRestoreTaskReminders(reconcileReminders)) {
      await reconcileReminders();
    }
    await traceProviderRebuild<void>(
      provider: 'settings_backup_scheduler',
      action: () =>
          _ref.read(settingsBackupSchedulerProvider).rebindActiveIdentity(),
    );

    if (_ref.exists(syncSchedulerProvider)) {
      await traceProviderRebuild<void>(
        provider: 'sync_scheduler',
        action: () => _ref.read(syncSchedulerProvider).rebindActiveIdentity(),
      );
    }
    await traceProviderRebuild<void>(
      provider: 'backup_partition_lifecycle',
      action: () => _ref.read(backupPartitionLifecycleProvider).resume(),
    );
    _controller.switchUnfinished = false;
  }
}

Future<void> _reconcileTaskReminderGraph(TasksRepository repository) async {
  if (repository is! TaskReminderReconciler) {
    throw StateError('Task repository cannot reconcile device reminders');
  }
  final report = await (repository as TaskReminderReconciler)
      .reconcileTaskReminders();
  if (report.retryCount > 0) {
    throw StateError('Task reminder reconciliation remains retryable');
  }
}

/// Rechecks only this partition's native task ownership before startup opens
/// live UI. Permission refusal qualifies the device; failed native cleanup
/// remains a visible, retryable startup failure.
Future<void> reconcileStartupTaskReminders(
  ProviderContainer container, {
  required bool Function() isCurrent,
}) async {
  if (!isCurrent()) throw const LocalDataWorkAdmissionException();
  await _reconcileTaskReminderGraph(container.read(tasksRepositoryProvider));
  if (!isCurrent()) throw const LocalDataWorkAdmissionException();
}

/// Startup calls this after selecting the exact account graph and before live
/// services/UI admission. An interrupted committed reset resumes its recorded
/// choice; it never repeats the destructive mutation or guesses a new choice.
Future<void> resumePendingSyncGenerationReconciliation(
  ProviderContainer container, {
  required bool Function() isCurrent,
}) async {
  final identity = container.read(localDataIdentityProvider);
  final db = container.read(databaseProvider);
  final marker = await db
      .select(db.syncGenerationReconciliations)
      .getSingleOrNull();
  final intents = await db.select(db.runtimeV2FileCleanupIntents).get();
  final stages = await (db.select(
    db.workspacePublicationStages,
  )..limit(1)).get();
  if (!isCurrent()) throw const LocalDataWorkAdmissionException();
  if (marker == null && intents.isEmpty && stages.isEmpty) return;
  final result = await container
      .read(localDataPartitionControllerProvider.notifier)
      .runQuiescentMaintenance(
        expectedIdentity: identity,
        isCurrent: isCurrent,
        mutate: () async {},
        finalize: () => completePendingSyncGenerationReconciliation(
          db: container.read(databaseProvider),
          auth: container.read(syncAuthProvider),
        ),
      );
  if (!result.success) {
    throw StateError('Sync generation recovery remains blocked');
  }
}

/// A startup step that fails after the account changed belongs to an attempt
/// the auth listener already retired: report it once and return true, so the
/// successor attempt runs. Returns false, so the caller rethrows, when startup
/// is [detached], when [authEpoch] is still the attempt's [attemptEpoch], and
/// for a database key failure, which startup's own handler still receives.
bool retireStartup(
  Object error,
  bool detached,
  int attemptEpoch,
  int authEpoch,
) {
  if (detached || attemptEpoch == authEpoch) return false;
  if (error is DatabaseEncryptionException) return false;
  AppLogger.instance.event(
    LogEvents.performanceBoundedOperationCancelled,
    fields: {
      'stage': LogValue.token('startup_local_data'),
      'reason': LogValue.token('auth_epoch_changed'),
    },
    error: error,
  );
  return true;
}

/// Builds the startup-only retry owner. The container must outlive live work;
/// disposal invalidates callbacks but does not claim to cancel an operation.
///
/// [restoredUserId] is the account the auth SDK restored. When the server
/// refuses the intent of a different account for lack of that account's own
/// verified session, recovery ends ready with the intent kept: the restored
/// account starts, and the deletion resumes once its owner is restored here.
StartupRecoveryController createStartupAccountRecovery(
  ProviderContainer container, {
  DateTime Function()? clock,
  bool Function()? isCurrent,
  Future<void>? waitForPreviousAttempt,
  String? restoredUserId,
  Future<void> Function(
    LocalDataAccountErasureIntent intent, {
    required bool retryHermesCleanup,
  })?
  deleteRemoteAccount,
  Future<void> Function(LocalDataAccountErasureIntent intent)?
  clearRestoredAuthStorage,
}) {
  var started = false;
  var withdrawn = false;
  RemoteAccountDeletionPending? pending;
  Object? remoteError;
  String? refusedUserId;
  StartupRecoveryAttempt? currentAttempt;
  return StartupRecoveryController(
    clock: clock,
    isCurrent: isCurrent,
    attempt: (attempt) async {
      // An invalidated owner still holds any live remote/local cutover.
      await waitForPreviousAttempt;
      if (!attempt.isCurrent()) {
        return const StartupRecoveryResult(StartupRecoveryStatus.unresolved);
      }
      currentAttempt = attempt;
      pending = null;
      remoteError = null;
      if (!started) {
        withdrawn = false;
        final LocalDataIdentity? identity;
        try {
          identity = await resumePendingLocalAccountErasure(
            container,
            isCurrent: () => currentAttempt?.isCurrent() ?? false,
            returnBlockedIdentity: true,
            deleteRemoteAccount:
                (intent, {required bool retryHermesCleanup}) async {
                  try {
                    if (deleteRemoteAccount == null) {
                      throw const AccountDeletionException(
                        AppErrorCode.localAccountDeletionPersistenceUnavailable,
                      );
                    }
                    await deleteRemoteAccount(
                      intent,
                      retryHermesCleanup: currentAttempt!.retryHermesCleanup,
                    );
                  } catch (error) {
                    remoteError = error;
                    refusedUserId = intent.identity.userId;
                    rethrow;
                  }
                },
            clearRestoredAuthStorage: clearRestoredAuthStorage,
            onRemotePending: (value) => pending = value,
            onIntentWithdrawn: () => withdrawn = true,
          );
        } on AccountErasureIntentReadUnavailable catch (error, stackTrace) {
          // A pending deletion is unknown, so startup stays blocked. Retry
          // reads again, but the restart notice shows at once.
          AppLogger.instance.event(
            LogEvents.storageAccountDeletionCutoverFailed,
            fields: {
              'stage': LogValue.token('intent_read'),
              'errorCode': LogValue.errorCode(error.errorCode),
            },
            error: error,
            stackTrace: stackTrace,
          );
          return const StartupRecoveryResult(
            StartupRecoveryStatus.unresolved,
            retryUnavailable: true,
          );
        }
        if (!attempt.isCurrent()) {
          return const StartupRecoveryResult(StartupRecoveryStatus.unresolved);
        }
        // A withdrawn intent never reached the server. The next attempt starts
        // over and admits the restored identity instead of retrying the cutover.
        started = identity != null && !withdrawn;
        if (identity == null) return const StartupRecoveryResult.ready();
      } else {
        withdrawn = false;
        await container
            .read(localDataPartitionControllerProvider.notifier)
            .retryFailedOperation();
        // Withdrawn on this Retry: the next attempt starts over, as above.
        if (withdrawn) started = false;
      }
      if (!attempt.isCurrent()) {
        return const StartupRecoveryResult(StartupRecoveryStatus.unresolved);
      }
      if (container.read(localDataPartitionControllerProvider).isReady) {
        return const StartupRecoveryResult.ready();
      }
      final response = pending;
      if (response != null) {
        if (response.retryable && response.pausedReason == null) {
          return StartupRecoveryResult(
            StartupRecoveryStatus.retrying,
            retryDelay: response.retryDelay,
          );
        }
        return StartupRecoveryResult(
          StartupRecoveryStatus.paused,
          accountDeletionStarted: started,
          pausedReason: switch (response.pausedReason) {
            RemoteAccountDeletionPausedReason.inventoryUnqualified =>
              StartupRecoveryPausedReason.inventoryUnqualified,
            RemoteAccountDeletionPausedReason.automaticRetriesExhausted =>
              StartupRecoveryPausedReason.automaticRetriesExhausted,
            null => StartupRecoveryPausedReason.server,
          },
        );
      }
      final error = remoteError;
      if (restoredUserId != null &&
          refusedUserId != restoredUserId &&
          error is AccountDeletionException &&
          error.errorCode ==
              AppErrorCode.remoteAccountDeletionAuthorizationRequired) {
        // Nothing was erased and the intent stays durable. The caller's
        // serialized switch to the restored account replaces the blocked
        // cutover; it never signs that account out.
        AppLogger.instance.event(
          LogEvents.storageAccountDeletionCutoverProgress,
          fields: {
            'stage': LogValue.token('remote_delete_deferred'),
            'reason': LogValue.token('deletion_deferred_other_account'),
            'errorCode': LogValue.errorCode(error.errorCode),
          },
        );
        return const StartupRecoveryResult.ready();
      }
      final offline =
          error is SocketException ||
          (error is DioException &&
              (error.type == DioExceptionType.connectionError ||
                  error.error is SocketException));
      return StartupRecoveryResult(
        offline
            ? StartupRecoveryStatus.offline
            : StartupRecoveryStatus.unresolved,
        accountDeletionStarted: started,
      );
    },
  );
}

/// Storage faults are exceptions; an invalid stored intent is a StateError and
/// stays the blocking failure it is on every launch.
Future<LocalDataAccountErasureIntent?> _readPendingIntent(
  LocalDataAccountErasureIntentPersistence persistence,
) async {
  try {
    return await persistence.read();
  } on Exception catch (_, stackTrace) {
    Error.throwWithStackTrace(
      const AccountErasureIntentReadUnavailable(),
      stackTrace,
    );
  }
}

/// Completes a deletion cutover interrupted by process death or an ambiguous
/// server response before any normal Guest graph can be used.
Future<LocalDataIdentity?> resumePendingLocalAccountErasure(
  ProviderContainer container, {
  Future<void> Function(
    LocalDataAccountErasureIntent intent, {
    required bool retryHermesCleanup,
  })?
  deleteRemoteAccount,
  Future<void> Function(LocalDataAccountErasureIntent intent)?
  clearRestoredAuthStorage,
  Future<void> Function(Duration delay)? waitBeforePendingRetry,
  void Function(RemoteAccountDeletionPending pending)? onRemotePending,
  void Function()? onIntentWithdrawn,
  bool Function()? isCurrent,
  bool returnBlockedIdentity = false,
}) async {
  final persistence = container.read(
    localDataAccountErasureIntentPersistenceProvider,
  );
  final admission = container.read(localDataWorkAdmissionBarrierProvider);
  await admission.closeAndWait();
  if (isCurrent != null && !isCurrent()) {
    throw StateError('Startup recovery authority expired');
  }
  container
      .read(localDataPartitionAccessProvider.notifier)
      .setAccess(LocalDataPartitionAccess.switching);
  final pendingIntent = await _readPendingIntent(persistence);
  if (isCurrent != null && !isCurrent()) {
    throw StateError('Startup recovery authority expired');
  }
  if (pendingIntent == null) {
    // Normal identity selection is the caller's next mandatory boundary.
    // Drop the provisional Guest-bound barrier. Normal startup selects its
    // restored identity before the real partition controller binds admission.
    container.invalidate(localDataWorkAdmissionBarrierProvider);
    container
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.ready);
    return null;
  }
  final remoteDeletion = deleteRemoteAccount;
  final pendingIdentity = pendingIntent.identity;
  RemoteAccountDeletionPausedReason? pausedReason;
  var serverPaused = false;
  RemoteAccountDeletionPending? lastPending;
  var retryHermesCleanupOnNextRequest = false;
  // Set before the first call is awaited: a send that timed out or failed may
  // still have started the server's durable deletion.
  var remoteSendStarted = false;
  // Only a normal return from the server send confirms the deletion.
  LocalDataAccountErasureIntent? confirmed;

  await container
      .read(localDataIdentityProvider.notifier)
      .activate(pendingIdentity);
  if (isCurrent != null && !isCurrent()) {
    throw StateError('Startup recovery authority expired');
  }
  await container
      .read(localDataSyncConfirmationProvider.notifier)
      .activate(pendingIdentity);
  if (isCurrent != null && !isCurrent()) {
    throw StateError('Startup recovery authority expired');
  }
  final controller = container.read(
    localDataPartitionControllerProvider.notifier,
  );
  final partition = await controller.deleteActiveAccountAndSwitchToGuest(
    expectedIdentity: pendingIdentity,
    isCurrent: isCurrent,
    deleteRemoteAccount: () async {
      final intentState = await readAccountDeletionIntentState(
        persistence,
        pendingIntent,
      );
      if (intentState != null) {
        logAccountDeletionIntentRecheck('pre_send', intentState.logToken);
        // After any earlier send the server may hold this exact intent, so
        // an absent record keeps sending it. Anything else sends nothing.
        if (intentState != AccountDeletionIntentState.absent ||
            !remoteSendStarted) {
          if (intentState == AccountDeletionIntentState.absent) {
            onIntentWithdrawn?.call();
          }
          throw AccountDeletionIntentChanged(
            step: 'pre_send',
            state: intentState,
          );
        }
      }
      if (!retryHermesCleanupOnNextRequest &&
          pausedReason ==
              RemoteAccountDeletionPausedReason.automaticRetriesExhausted) {
        retryHermesCleanupOnNextRequest = true;
      }
      final retryHermesCleanup = retryHermesCleanupOnNextRequest;
      retryHermesCleanupOnNextRequest = false;
      try {
        if (remoteDeletion == null) {
          throw const AccountDeletionException(
            AppErrorCode.localAccountDeletionPersistenceUnavailable,
          );
        }
        remoteSendStarted = true;
        await remoteDeletion(
          pendingIntent,
          retryHermesCleanup: retryHermesCleanup,
        );
        confirmed = pendingIntent;
        pausedReason = null;
        serverPaused = false;
      } on RemoteAccountDeletionPending catch (pending) {
        lastPending = pending;
        pausedReason = pending.pausedReason;
        serverPaused = !pending.retryable || pending.pausedReason != null;
        onRemotePending?.call(pending);
        rethrow;
      }
    },
    confirmedRemoteIntent: () => confirmed,
    clearAuthStorage: () async {},
    finalizeDeletion: () async {
      if (isCurrent != null && !isCurrent()) {
        throw StateError('Startup recovery authority expired');
      }
      await clearRestoredAuthStorage?.call(pendingIntent);
      if (isCurrent != null && !isCurrent()) {
        throw StateError('Startup recovery authority expired');
      }
      await persistence.clear(pendingIntent);
    },
  );
  if (!partition.isReady && returnBlockedIdentity) return pendingIdentity;
  // The existing explicit Retry boundary consumes a server-paused identity.
  // Startup itself must use the owner and its readiness gate, never this value.
  if (!partition.isReady &&
      serverPaused &&
      partition.activeIdentity == pendingIdentity &&
      partition.errorCode == AppErrorCode.remoteAccountDeletionPending) {
    return pendingIdentity;
  }
  if (!partition.isReady || !partition.activeIdentity.isGuest) {
    final pending = lastPending;
    if (pending != null) throw pending;
    throw AccountDeletionException(
      partition.errorCode ?? AppErrorCode.localAccountDeletionCutoverFailed,
    );
  }
  return const LocalDataIdentity.guest();
}

Directory localDataAccountBackupTemporaryDirectory(
  LocalDataIdentity identity,
  Directory temporaryRoot,
) {
  if (!identity.isAuthenticated) {
    throw StateError('Account backup temp root requires authentication');
  }
  return Directory(
    p.join(temporaryRoot.path, 'unboundchat_backup', identity.namespace),
  );
}

Directory localDataAccountCustomBackupDirectory(
  LocalDataIdentity identity,
  String customRoot,
) {
  if (!identity.isAuthenticated) {
    throw StateError('Custom account backup root requires authentication');
  }
  final trimmedRoot = customRoot.trim();
  if (trimmedRoot.isEmpty || !p.isAbsolute(trimmedRoot)) {
    throw StateError('Custom account backup root must be absolute');
  }
  final normalizedRoot = p.normalize(trimmedRoot);
  final accountDirectory = p.normalize(
    p.join(normalizedRoot, 'UnboundChat', 'accounts', identity.namespace),
  );
  if (!p.isWithin(normalizedRoot, accountDirectory)) {
    throw StateError('Custom account backup directory escaped its root');
  }
  return Directory(accountDirectory);
}

/// Removes every account-owned directory, including orphaned backup
/// preflight/install roots outside the normal application-data tree.
Future<void> eraseLocalDataAccountDirectories(
  LocalDataIdentity identity, {
  List<Directory>? ownedDirectories,
}) async {
  if (!identity.isAuthenticated) {
    throw StateError('Account directory erasure requires authentication');
  }
  if (ownedDirectories == null) {
    await eraseByocAccountJournal(identity);
    await HermesMediaVault.erasePartition(identity);
  }
  final directories =
      ownedDirectories ??
      [
        await AppDirectories.getAttachmentsDirectory(identity: identity),
        await AppDirectories.getBackupsDirectory(identity: identity),
        await AppDirectories.getAgentWorkspacesDirectory(identity: identity),
        (await WorkspaceStoragePaths.forIdentity(identity)).root,
        await AppDirectories.getProjectVaultsDirectory(identity: identity),
        await AppDirectories.getCacheDirectory(identity: identity),
        localDataAccountBackupTemporaryDirectory(
          identity,
          await getTemporaryDirectory(),
        ),
      ];
  for (final directory in directories) {
    if (await directory.exists()) {
      await directory.delete(recursive: true);
    }
    if (await directory.exists()) {
      throw const FileSystemException('Account directory erasure failed');
    }
  }
}

/// Removes every known and future account preference stored under the P135
/// namespace, plus the pre-cutover P135 key schemes already shipped.
Future<void> eraseLocalDataAccountPreferences(
  LocalDataIdentity identity, {
  SharedPreferences? preferences,
}) async {
  if (!identity.isAuthenticated) {
    throw StateError('Account preference erasure requires authentication');
  }
  final store = preferences ?? await SharedPreferences.getInstance();
  final namespace = identity.namespace!;
  final accountPrefix = 'local_data_account_v1.$namespace.';
  final confirmationKey = localDataSyncConfirmationPreferenceKey(identity);
  final departureKey =
      '${SubscriptionSyncService.departurePendingPrefix}${identity.userId}';
  final keys = store
      .getKeys()
      .where((key) {
        return key.startsWith(accountPrefix) ||
            key == confirmationKey ||
            key == departureKey ||
            key == 'api_keys_last_pushed_hash.$namespace' ||
            key == 'api_key_sync_last_pushed_hash.$namespace' ||
            key == 'api_key_sync_last_pushed_hash_$namespace' ||
            key.startsWith('settings_last_pushed_hash_$namespace.') ||
            key == 'legacy_guest_workspace_choice_v1.$namespace';
      })
      .toList(growable: false);
  for (final key in keys) {
    final removed = await store.remove(key);
    if (!removed && store.containsKey(key)) {
      throw StateError('Account preference erasure failed');
    }
  }
  if (store.getKeys().any(keys.contains)) {
    throw StateError('Account preference erasure verification failed');
  }
}

/// Removes live and archived files for the exact account database, its
/// receipts and empty generations. Guest and other account files remain.
Future<void> eraseLocalDataAccountDatabaseArtifacts(
  LocalDataIdentity identity, {
  Future<File> Function(LocalDataIdentity identity)? databaseFileResolver,
  Future<void> Function(LocalDataIdentity identity)? encryptionKeyEraser,
}) async {
  if (!identity.isAuthenticated) {
    throw StateError('Account database erasure requires authentication');
  }
  final databaseFile = databaseFileResolver != null
      ? await databaseFileResolver(identity)
      : await AppDatabase.getDatabaseFile(identity: identity);
  final baseName = p.basename(databaseFile.path);
  if (!baseName.contains(identity.namespace!)) {
    throw StateError('Account database basename is not identity-bound');
  }
  final legacyGuestSnapshotPrefix =
      'chatapp.legacy-guest.${identity.namespace}.snapshot.sqlite';
  bool belongsToAccount(String name) {
    return name == baseName ||
        name.startsWith('$baseName-') ||
        name.startsWith('$baseName.') ||
        name == legacyGuestSnapshotPrefix ||
        name.startsWith('$legacyGuestSnapshotPrefix.');
  }

  final directory = databaseFile.parent;
  if (!await directory.exists()) {
    await (encryptionKeyEraser ?? AppDatabase.deleteEncryptionKey)(identity);
    return;
  }
  bool isAccountFile(FileSystemEntity entry) =>
      (entry is File || entry is Link) &&
      belongsToAccount(p.basename(entry.path));

  // A readable receipt identifies its own database, even in a mixed folder.
  // Only an unreadable one needs evidence from the adjacent database files.
  Future<bool> belongs(File entry, {required bool hasAccountFile}) async {
    try {
      final receipt = jsonDecode(await entry.readAsString());
      if (receipt is Map && receipt['database'] is String) {
        return receipt['database'] == baseName;
      }
      throw const FormatException('Missing receipt database');
    } on Exception {
      AppLogger.instance.event(
        LogEvents.storagePrivateReadDegraded,
        fields: {
          'source': LogValue.token('set_aside_receipt'),
          'reason': LogValue.token('invalid_receipt'),
        },
      );
      return hasAccountFile;
    }
  }

  // Always list again during verification. A still inaccessible directory
  // cannot block Guest after remote deletion. Log each refusal once.
  final reported = <String>{};
  Future<List<FileSystemEntity>?> scan(Directory folder) async {
    try {
      return await folder.list(followLinks: false).toList();
    } on FileSystemException {
      if (!reported.add(folder.path)) return null;
      AppLogger.instance.event(
        LogEvents.storagePrivateReadDegraded,
        fields: {
          'source': LogValue.token('set_aside_directory'),
          'reason': LogValue.token('list_failed'),
        },
      );
      return null;
    }
  }

  Future<List<FileSystemEntity>> artifacts({bool includeEmpty = false}) async {
    final live = await directory.list(followLinks: false).toList();
    final result = live.where(isAccountFile).toList();
    final archives = live
        .whereType<Directory>()
        .where((folder) => p.basename(folder.path) == 'set-aside')
        .firstOrNull;
    if (archives == null) return result;
    final generations = await scan(archives);
    if (generations == null) return result;
    for (final generation in generations.whereType<Directory>()) {
      final contents = await scan(generation);
      if (contents == null) continue;
      final owned = contents.where(isAccountFile).toList();
      for (final entry in contents.whereType<File>()) {
        if (p.basename(entry.path) == 'receipt.json' &&
            await belongs(entry, hasAccountFile: owned.isNotEmpty)) {
          // Keep the ownership evidence until the receipt is gone.
          owned.insert(0, entry);
        }
      }
      result.addAll(owned);
      if (includeEmpty && owned.length == contents.length) {
        result.add(generation);
      }
    }
    return result;
  }

  for (final entry in await artifacts(includeEmpty: true)) {
    if (entry is! Directory) {
      await entry.delete();
      continue;
    }
    try {
      await entry.delete();
    } on FileSystemException {
      AppLogger.instance.event(
        LogEvents.storageFileJournalDegraded,
        fields: {
          'source': LogValue.token('set_aside_directory'),
          'reason': LogValue.token('delete_failed'),
        },
      );
    }
  }
  if ((await artifacts()).isNotEmpty) {
    throw const FileSystemException('Account database erasure failed');
  }
  await (encryptionKeyEraser ?? AppDatabase.deleteEncryptionKey)(identity);
}
