// SPDX-License-Identifier: MIT
import 'sync_scheduler_consent.dart';
import '../../core/network/http_client_factory.dart';
import '../../core/config/backend_build_profile.dart';

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
import 'package:unbound_platform/unbound_platform.dart';

import '../../core/config/supabase_providers.dart';
import '../../shared/providers/connectivity_provider.dart';
import '../../core/database/database_provider.dart';
import '../../core/local_data/departed_account_erasure.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../features/chat/data/providers/web_search_settings_provider.dart';
import '../../features/models/data/providers/model_settings_provider.dart';
import '../../features/settings/data/repositories/system_prompt_repository.dart';
import '../../features/tasks/data/tasks_providers.dart';
import '../../features/tasks/data/tasks_repository.dart';
import '../analytics/sentry_service.dart';
import '../analytics/analytics_providers.dart';
import '../deep_link/deep_link_service.dart';
import '../e2e/device_key_store.dart';
import '../agent/runtime/migration/runtime_v2_migration_providers.dart';
import '../battery/battery_service.dart';
import '../helpers/helper_model_notifier.dart';
import '../hermes/hermes_android_fcm.dart' show HermesPreviewDeparture;
import '../hermes/hermes_preview_registration.dart';
import '../hermes/hermes_preview_veto.dart' show hermesPreviewVetoProvider;
import '../hermes/hermes_relay_providers.dart'
    show
        hermesAdmittedPreviewOwnerProvider,
        hermesAndroidFcmBridgeProvider,
        hermesPreviewRegistrationProvider,
        hermesRelayBaseUriProvider;
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_event.dart' show LogOutcome;
import '../logging/log_fields.dart';
import 'sync_auth_failure.dart';
import '../logging/failure_diagnostics.dart';
import '../retention/chat_retention_provider.dart';
import '../subscription/subscription_providers.dart';
import '../storage/secure_storage_provider.dart';
import '../storage/secure_storage_service.dart'
    show supportsSyncIdentityComparisonReads;
import 'auth_departure_coordinator.dart';
import 'auth/account_deletion_partition_binding.dart';
import 'auth/sync_stopped_account_flag.dart';
import 'bounded_postgrest.dart';
import 'attachment_sync_service.dart';
import 'presigned_s3_blob_store.dart';
import 'remote_blob_store.dart';
import 'settings_sync_service.dart';
import 'sync_auth_service.dart';
import 'sync_conflict_handler.dart';
import 'sync_encryption_service.dart';
import 'sync_health_monitor.dart';
import 'sync_identity_guard.dart';
import 'sync_queue_manager.dart';
import 'sync_service.dart';
import 'sync_unlock_state.dart';
import 'runtime_v2_sync_service.dart';
import 'sync_pipeline/cursor_manager.dart';
import 'sync_pipeline/settings_sync_outcome.dart';
import 'supabase_storage_blob_store.dart';

export 'sync_encryption_service.dart' show clearGuestSyncKey;
export 'auth/sync_stopped_account_flag.dart'
    show SyncStoppedAccountFlag, syncStoppedAccountFlagProvider;

// Re-export the settings sync providers
export 'settings_sync_service.dart'
    show
        settingsSyncServiceProvider,
        settingsSyncOrchestratorProvider,
        debouncedSettingsPushProvider,
        SettingsSyncResult;
export 'sync_types.dart'
    show SyncBlockReason, SyncPresentationReadiness, SyncReasonException;

/// App-wide seam for work that must finish before deliberate auth departure.
final authDepartureCoordinatorProvider = Provider<AuthDepartureCoordinator>((
  ref,
) {
  return AuthDepartureCoordinator();
});

/// Provider for SyncEncryptionService
/// This is a singleton that persists across the app lifecycle
/// Automatically attempts to restore encryption key from secure storage on creation
final syncEncryptionProvider =
    NotifierProvider<SyncEncryptionService, SyncEncryptionState>(() {
      AppLogger.instance.event(
        LogEvents.syncEncryptionKeyTrace,
        fields: {'step': LogValue.token('service_created')},
      );
      return SyncEncryptionService(autoRestore: true);
    });

/// Centralized proof that the active physical partition belongs to the
/// currently authenticated Supabase user.
final syncIdentityGuardProvider = Provider<SyncIdentityGuard>((ref) {
  return SyncIdentityGuard.forPartition(
    ref,
    currentSupabaseUserId: () => backendClient().auth.currentUser?.id,
  );
});

/// The partition cutover that sign-in, sign-out and an account switch run
/// through [syncAuthProvider]. The serialized switch only quiesces and
/// releases the departing identity, including SDK follower cutovers; it never
/// erases its device keys. It must end ready on exactly [userId] (Guest for
/// null).
Future<bool> activateAuthLocalDataIdentity(
  T Function<T>(ProviderListenable<T> provider) read,
  String? userId, {
  required bool Function() isCurrent,
}) async {
  final target = userId == null
      ? const LocalDataIdentity.guest()
      : LocalDataIdentity.authenticated(userId);
  if (!isCurrent()) return false;
  final controller = read(localDataPartitionControllerProvider.notifier);
  final partition = await controller.switchTo(target, isCurrent: isCurrent);
  if (userId == null) {
    DepartedSyncCleanup.confirm(controller, partition, isCurrent);
  }
  return partition.isReady && partition.activeIdentity == target;
}

// This owner deliberately watches no account-scoped providers. The SDK's
// signedOut follower can retire syncAuthProvider before /logout settles, so
// its continuation must read through an owner outside the rebuilt graph.
final _authLocalDataIdentityActivationProvider =
    Provider<LocalDataIdentityActivation>((ref) {
      return (userId, {required isCurrent}) =>
          activateAuthLocalDataIdentity(ref.read, userId, isCurrent: isCurrent);
    });

/// Holds an explicit departure's erasure from the moment its session is gone
/// until the partition is ready on another identity; then it runs. Like the
/// activation owner above, it watches no account-scoped provider: the Guest
/// switch rebuilds syncAuthProvider, and Retry reaches the new facade. It
/// listens to the partition only once an erasure is pending, so it never
/// builds the partition controller before startup selects its identity.
final departedAccountErasureLedgerProvider =
    Provider<DepartedAccountErasureLedger>((ref) {
      var sourceCurrent = true;
      ref.onDispose(() => sourceCurrent = false);
      DepartedAccountPartitionView view() {
        final state = ref.read(localDataPartitionControllerProvider);
        final notifier = ref.read(
          localDataPartitionControllerProvider.notifier,
        );
        return (
          isReady: state.isReady,
          activeIdentity: state.activeIdentity,
          state: state,
          notifier: notifier,
          finishedIdentityTransitions: notifier.finishedIdentityTransitions,
        );
      }

      return DepartedAccountErasureLedger(
        erase: DeviceKeyStore.eraseDepartedAccount,
        partition: DepartedAccountPartitionSource(
          read: view,
          isCurrent: () => sourceCurrent,
          listen: (onChange) {
            ref.listen<LocalDataPartitionState>(
              localDataPartitionControllerProvider,
              (_, _) => onChange(view()),
            );
          },
          observe: (change, error) => ref.container
              .listen<LocalDataPartitionState>(
                localDataPartitionControllerProvider,
                (_, published) => change(published),
                // log-hygiene: ignore The cleanup terminal reports the observation error
                onError: (failure, _) => error(failure),
              )
              .close,
        ),
      );
    });

final class _ResumePreviewDeparture implements AuthDepartureResumeHandle {
  const _ResumePreviewDeparture(this.resumePush, this.resumePreview);

  final AuthDepartureResumeHandle? resumePush;
  final void Function() resumePreview;

  @override
  Future<void> resume() async {
    await resumePush?.resume();
    resumePreview();
  }
}

// Watch the registration's three build inputs as well as the published owner
// and partition. Riverpod reports disposal at invalidation, before a rebuild.
final _previewReleaseInputs = {
  syncAuthProvider,
  hermesPreviewRegistrationProvider,
  hermesAndroidFcmBridgeProvider,
  hermesPreviewVetoProvider,
  hermesRelayBaseUriProvider,
  hermesAdmittedPreviewOwnerProvider,
  localDataPartitionControllerProvider,
  localDataPartitionAccessProvider,
  localDataWorkAdmissionBarrierProvider,
};

final _previewReleaseObserver = _PreviewReleaseObserver();

final class _PreviewReleaseObserver extends ProviderObserver {
  final _epochs = Expando<int>();

  int epoch(ProviderContainer container) => _epochs[container] ?? 0;

  int observe(ProviderContainer container) {
    if (!container.observers.contains(this)) container.observers.add(this);
    return epoch(container);
  }

  void _advance(ProviderObserverContext context) {
    if (_previewReleaseInputs.contains(context.provider)) {
      _epochs[context.container] = epoch(context.container) + 1;
    }
  }

  @override
  void didDisposeProvider(ProviderObserverContext context) => _advance(context);

  @override
  void didUpdateProvider(
    ProviderObserverContext context,
    Object? previous,
    Object? next,
  ) => _advance(context);
}

void _attributePreviewRelease(
  Ref ref,
  AuthDepartureLease lease,
  HermesPreviewRegistration? previews,
  String? account,
  Object group,
) {
  if (previews == null) {
    lease.attributePreviewRelease(() => null);
    return;
  }
  final owner = ref.read(hermesAdmittedPreviewOwnerProvider);
  final state = ref.read(localDataPartitionControllerProvider);
  final access = ref.read(localDataPartitionAccessProvider);
  final barrier = ref.read(localDataWorkAdmissionBarrierProvider);
  final veto = ref.read(hermesPreviewVetoProvider)!;
  final generation = barrier.graphGeneration;
  final cutover = veto.cutoverSequence;
  final epochs = {
    for (final entry in ref.container.allProviders())
      if (_previewReleaseInputs.contains(entry.provider))
        entry.container: _previewReleaseObserver.observe(entry.container),
  };
  lease.attributePreviewRelease(
    () =>
        epochs.isNotEmpty &&
        epochs.entries.every(
          (entry) => _previewReleaseObserver.epoch(entry.key) == entry.value,
        ) &&
        owner != null &&
        state.isReady &&
        state.activeIdentity.userId == account &&
        access == LocalDataPartitionAccess.ready &&
        veto.cutoverSequence == cutover &&
        barrier.isCurrentGeneration(state.activeIdentity, generation) &&
        previews.rearmDeparture(account!, group, (
          state.activeIdentity,
          generation,
          cutover,
        ), owner),
  );
}

/// Optional Google auth dependencies for exercising the real provider graph.
final syncGoogleSignInPortProvider = Provider<GoogleSignInPort?>((_) => null);

/// Provider for SyncAuthService
/// Note: This is a singleton-like provider that maintains auth state across the app
final syncAuthProvider = Provider<SyncAuthService>((ref) {
  final authDeparture = ref.watch(authDepartureCoordinatorProvider);
  final service = SyncAuthService(
    onWipedAccountSignOut: ref
        .read(syncStoppedAccountFlagProvider.notifier)
        .recordWipedAccountSignOut,
    googleSignInPort: ref.watch(syncGoogleSignInPortProvider),
    departedAccountErasure: ref.watch(departedAccountErasureLedgerProvider),
    secureStorage: ref.watch(secureStorageProvider),
    isOffline: () => ref.read(networkStatusProvider) == NetworkStatus.offline,
    ownedAuthCallbacks: ref.watch(deepLinkServiceProvider).ownedAuthCallbacks,
    authCallbackStorage: ref.read(analyticsServiceProvider).authStorage,
    authCallbackClock: ref
        .read(analyticsServiceProvider)
        .authStorage
        ?.authCallbackNow,
    prepareAuthDeparture: (lease) async {
      try {
        final account = ref.read(supabaseClientProvider).auth.currentUser?.id;
        final previews = account == null
            ? null
            : ref.read(hermesPreviewRegistrationProvider);
        if (lease?.previewGroup case final group?) {
          try {
            _attributePreviewRelease(ref, lease!, previews, account, group);
          } finally {
            previews?.depart(account!, group: group);
          }
        } else {
          previews?.depart(account!);
        }
      } on Object catch (error) {
        AppLogger.instance.event(
          LogEvents.apiHermesPreviewDegraded,
          fields: {
            'reason': LogValue.token('departure_close_failed'),
            'errorRuntimeType': LogValue.errorType(error),
          },
        );
      }
      await authDeparture.prepare(lease);
    },
    prepareReversibleAuthDeparture: () async {
      HermesPreviewDeparture? previewDeparture;
      try {
        final account = ref.read(supabaseClientProvider).auth.currentUser?.id;
        final previews = account == null
            ? null
            : ref.read(hermesPreviewRegistrationProvider);
        previewDeparture = previews?.depart(account!);
      } on Object catch (error) {
        AppLogger.instance.event(
          LogEvents.apiHermesPreviewDegraded,
          fields: {
            'reason': LogValue.token('departure_close_failed'),
            'errorRuntimeType': LogValue.errorType(error),
          },
        );
      }
      final push = authDeparture.prepareReversible();
      final close = previewDeparture;
      final pushResume = await push;
      if (close == null) return pushResume;
      return _ResumePreviewDeparture(pushResume, () {
        close.rearm();
        if (ref.mounted) {
          ref.read(hermesPreviewRegistrationProvider)?.reconcile?.call();
        }
      });
    },
    accountReplacementCoordinator: authDeparture,
    ownershipGuard: ref.watch(syncIdentityGuardProvider),
    activateLocalDataIdentityWithAuthority: ref.watch(
      _authLocalDataIdentityActivationProvider,
    ),
    onAccountDeletionPending: (identity, pending) {
      ref
          .read(localDataPartitionControllerProvider.notifier)
          .observeAccountDeletionPending(identity, pending);
    },
    accountDeletionOwnerIsCurrent: (identity) =>
        ref.mounted && ref.read(localDataIdentityProvider) == identity,
    deleteLocalAccountAndActivateGuest: bindAccountDeletionPartition(ref),
    accountErasureIntents: ref.read(
      localDataAccountErasureIntentPersistenceProvider,
    ),
    blobStore: ref.watch(remoteBlobStoreProvider),
    legacyBlobStore: ref.watch(legacyAttachmentBlobStoreProvider),
  );
  ref.onDispose(() => service.dispose());
  service.startDeviceSessionMonitoring();
  return service;
});

/// Global errors use the same session-fenced departure owner as token refresh.
Future<void> recoverUnrecoverableAuthSession(
  ProviderContainer container,
) async {
  final auth = container.read(syncAuthProvider);
  // Capture before joining an account-replacement lease or partition teardown.
  final session = container.read(supabaseClientProvider).auth.currentSession;
  await auth.handleRevokedSession(
    departingUserId: session?.user.id,
    departingAccessToken: session?.accessToken,
  );
}

/// Primary remote blob store for encrypted sync attachments.
final remoteBlobStoreProvider = Provider<RemoteBlobStore>((ref) {
  return PresignedS3BlobStore(
    httpClientFactory: ref.watch(httpClientFactoryProvider),
    supabase: backendClient(),
  );
});

/// Legacy Supabase Storage blob store used as a read/delete fallback while
/// existing attachments are migrated to S3-compatible object storage.
final legacyAttachmentBlobStoreProvider = Provider<RemoteBlobStore>((ref) {
  return BoundedRemoteBlobStore(SupabaseStorageBlobStore(backendClient()));
});

/// Provider for SyncQueueManager
final syncQueueManagerProvider = Provider<SyncQueueManager>((ref) {
  final db = ref.watch(databaseProvider);
  return SyncQueueManager(db);
});

/// Shared by the service and scheduler for the active local-data identity.
/// Recreating a service keeps its breaker; changing accounts resets it.
final syncConflictCircuitBreakerProvider = Provider<SyncConflictCircuitBreaker>(
  (ref) {
    ref.watch(localDataIdentityProvider);
    return SyncConflictCircuitBreaker();
  },
);

/// Provider for SyncService
/// NOTE: Uses ref.read() instead of ref.watch() for attachmentSyncEnabledProvider
/// to prevent service recreation when toggle changes. The setting is updated
/// directly on the service instance via setAttachmentSyncEnabled().
final syncServiceProvider = Provider<SyncService>((ref) {
  final db = ref.watch(databaseProvider);
  // Key readiness is live state; it must not replace the engine or its lock.
  final encryption = ref.watch(syncEncryptionProvider.notifier);
  final auth = ref.watch(syncAuthProvider);
  final queueManager = ref.watch(syncQueueManagerProvider);
  final attachmentSyncService = ref.watch(attachmentSyncServiceProvider);
  final batteryService = ref.watch(batteryServiceProvider);
  final healthMonitor = ref.watch(syncHealthMonitorProvider);
  final sentry = ref.watch(sentryServiceProvider);
  final taskRepository = ref.watch(tasksRepositoryProvider);
  if (taskRepository is! TaskReminderReconciler) {
    throw StateError(
      'Active task repository cannot reconcile device reminders',
    );
  }
  final partitionGuard = ref.watch(syncIdentityGuardProvider);
  final authDeparture = ref.watch(authDepartureCoordinatorProvider);
  final admission = ref.watch(localDataWorkAdmissionBarrierProvider);
  var retired = false;
  final ownerGuard = SyncIdentityGuard(
    identity: partitionGuard.identity,
    currentSupabaseUserId: partitionGuard.requirePartitionOwner,
    syncConfirmationRequired: partitionGuard.syncConfirmationRequired,
    partitionStatus: () => retired
        ? LocalDataPartitionStatus.switching
        : LocalDataPartitionStatus.ready,
  );
  final runtimeV2Sync = RuntimeV2SyncService(
    httpClientFactory: ref.watch(httpClientFactoryProvider),
    db: db,
    encryption: encryption,
    supabase: backendClient(),
    ownershipGuard: ownerGuard,
    cursors: CursorManager(db),
    storedResetGeneration: auth.getStoredResetGeneration,
    workspaceAdmission: admission,
    reconcileTaskReminders:
        (taskRepository as TaskReminderReconciler).reconcileTaskReminders,
  );

  final service = SyncService(
    db: db,
    consentStorage: ref.watch(secureStorageProvider),
    encryption: encryption,
    auth: auth,
    queueManager: queueManager,
    attachmentSyncService: attachmentSyncService,
    attachmentOwnerCanTransfer: () =>
        !retired &&
        !authDeparture.isAuthTransitionPending &&
        admission.isCurrentGeneration(
          ownerGuard.identity,
          admission.graphGeneration,
        ) &&
        ownerGuard.permitsSync,
    registerAttachmentStop: admission.addCloseHook,
    batteryService: batteryService,
    healthMonitor: healthMonitor,
    sentry: sentry,
    ownershipGuard: ownerGuard,
    syncWriteAccess: () => ref.read(syncAccessDecisionProvider),
    reconciliationPending: () => ref.read(syncReconciliationPendingProvider),
    conflictBreaker: ref.watch(syncConflictCircuitBreakerProvider),
    runtimeV2Sync: runtimeV2Sync,
  );

  // Don't seed attachment sync from the provider default here — the provider
  // hasn't been hydrated from secure storage yet, so it's just `false`.
  // SyncScheduler.initialize() loads the real value and calls
  // service.setAttachmentSyncEnabled() with it.

  // Set up post-sync callback for settings sync
  // This syncs API keys, model settings, web search settings, etc.
  service.setOnSyncComplete(() async {
    try {
      final orchestrator = ref.read(settingsSyncOrchestratorProvider);
      await syncSettingsForCycle(
        orchestrator,
        allowWrites: ref.read(syncAccessProvider),
      );
    } finally {
      // Folders, legacy memories and an edited Assistant prompt from an older
      // client still need to reach the runtime v2 stores. Not awaited: the
      // pass must not hold the sync lock, and it never throws.
      unawaited(ref.read(runtimeV2PostSyncReconcileProvider)());
    }
  });

  final detachAttachmentStop = authDeparture.registerAttachmentStop(
    service.stopAttachmentTransfers,
  );
  ref.onDispose(() {
    retired = true;
    // Close admission synchronously, then join the old engine before closing
    // its status streams. Partition cutover also awaits this same quiescence.
    service.setOnSyncComplete(null);
    unawaited(
      service.retirePartitionOwner().whenComplete(detachAttachmentStop),
    );
  });
  return service;
});

/// Shared full/realtime settings phase, including the pull-only access mode.
Future<void> syncSettingsForCycle(
  SettingsSyncOrchestrator orchestrator, {
  required bool allowWrites,
}) async {
  final result = await (allowWrites
      ? orchestrator.syncAllSettings()
      : orchestrator.pullAllSettings());
  if (!result.success) throw SettingsSyncIncomplete(result);
}

/// Stream provider for sync auth state
final syncAuthStateProvider = StreamProvider<SyncAuthState>((ref) {
  if (!BackendBuildProfile.selected.isConfigured) {
    return Stream.value(SyncAuthState.unauthenticated);
  }
  final authService = ref.watch(syncAuthProvider);
  // Subscribe before reading the snapshot so a transition during initial
  // delivery cannot fall into a gap between snapshot and stream subscription.
  return Stream<SyncAuthState>.multi((controller) {
    final subscription = authService.authStateStream.listen(
      controller.addSync,
      onError: (Object error, StackTrace stackTrace) {
        final diagnosis = syncAuthenticationFailure(error);
        AppLogger.instance.event(
          diagnosis.authenticationEvent,
          fields: {
            ...diagnosis.fields,
            'stage': LogValue.token('auth_snapshot'),
          },
        );
        controller.addErrorSync(error, stackTrace);
      },
      onDone: controller.closeSync,
    );
    controller.addSync(authService.currentState);
    controller.onCancel = subscription.cancel;
  });
});

/// Stream provider for sync status
/// Emits current status immediately, then listens for updates
/// (Fixes: broadcast streams don't replay past events to new subscribers)
final syncStatusProvider = StreamProvider<SyncStatus>((ref) {
  // Status surfaces also build when cloud sync has not been configured.
  if (!ref.watch(supabaseReadyProvider)) {
    return Stream.value(SyncStatus(state: SyncState.disabled));
  }
  final syncService = ref.watch(syncServiceProvider);

  // Create a stream that emits current status first, then forwards updates
  Stream<SyncStatus> statusWithInitial() async* {
    yield syncService.currentStatus; // Emit current status immediately
    await for (final status in syncService.statusStream) {
      yield status;
    }
  }

  return statusWithInitial();
});

/// One live snapshot for the home footer, Settings and Cloud Sync. Older
/// producers can still report offline for pending work; the reason wins.
final syncPresentationStatusProvider = Provider<AsyncValue<SyncStatus>>(
  (ref) {
    if (!BackendBuildProfile.selected.isConfigured) {
      return AsyncData(
        SyncStatus(
          state: SyncState.disabled,
          presentationReadiness: SyncPresentationReadiness.notConfigured,
        ),
      );
    }
    final status = ref.watch(syncStatusProvider);
    final network = ref.watch(networkStatusProvider);
    SyncUnlockState unlock;
    try {
      unlock = ref.watch(syncUnlockStateProvider);
    } catch (error, stackTrace) {
      final diagnostic = FailureDiagnostic.cloudAccount(error);
      AppLogger.instance.event(
        diagnostic.cloudAccountEvent,
        fields: {
          'operation': LogValue.token('presentation_readiness'),
          ...diagnostic.fields,
        },
        error: diagnostic,
        stackTrace: stackTrace,
      );
      unlock = const SyncUnlockState.unverified();
    }
    final busy = ref.watch(isSyncInProgressProvider);
    final pending = ref.watch(pendingSyncCountProvider).value;
    int presentedPending(SyncStatus value) {
      if (pending != null) {
        return pending +
            value.remainingWork.reminderRetries +
            value.remainingWork.deferredDependencies;
      }
      // Legacy aggregate counts can include housekeeping. Until the live
      // queue loads, its typed client obligations are the safe fallback.
      return value.remainingWork.serverCleanup > 0
          ? value.remainingWork.pending
          : value.pendingChanges;
    }

    final readiness = switch (unlock.status) {
      SyncUnlockStatus.ready => SyncPresentationReadiness.ready,
      SyncUnlockStatus.unlockRequired => SyncPresentationReadiness.locked,
      SyncUnlockStatus.setupRequired =>
        SyncPresentationReadiness.encryptionSetupRequired,
      SyncUnlockStatus.notApplicable =>
        unlock.notApplicableReason ==
                SyncUnlockNotApplicableReason.notAuthenticated
            ? SyncPresentationReadiness.notConfigured
            : SyncPresentationReadiness.ready,
      _ => SyncPresentationReadiness.configuring,
    };
    final disabled =
        unlock.status == SyncUnlockStatus.notApplicable ||
        unlock.isUnlockRequired ||
        unlock.isSetupRequired;
    // A cold offline start has no remote proof yet. Show the known network
    // state, without promoting the unknown proof to sync admission.
    final snapshot = status.value ?? SyncStatus(state: SyncState.idle);
    if (disabled) {
      return AsyncData(
        snapshot.copyWith(
          state: SyncState.disabled,
          presentationReadiness: readiness,
          pendingChanges: presentedPending(snapshot),
        ),
      );
    }
    if (network == NetworkStatus.offline) {
      return AsyncData(
        snapshot.copyWith(
          state: SyncState.offline,
          reason: SyncStatusReason.networkErrorWillRetry,
          presentationReadiness: readiness,
          pendingChanges: presentedPending(snapshot),
        ),
      );
    }
    if (readiness != SyncPresentationReadiness.ready) {
      return AsyncData(
        snapshot.copyWith(
          state: SyncState.disabled,
          presentationReadiness: readiness,
          pendingChanges: presentedPending(snapshot),
        ),
      );
    }
    return status.whenData((value) {
      final waiting =
          value.reason == SyncStatusReason.pendingRetry ||
          value.reason == SyncStatusReason.pendingDependencies ||
          value.reason == SyncStatusReason.recoveringUncertainUpload ||
          value.reason == SyncStatusReason.recoveringPreviousUploads ||
          value.reason == SyncStatusReason.aadUpgradePreparing ||
          value.reason == SyncStatusReason.encryptionUpgradePreparing;
      return value.copyWith(
        state: busy
            ? SyncState.syncing
            : waiting && value.state == SyncState.offline
            ? SyncState.idle
            : value.state,
        pendingChanges: presentedPending(value),
      );
    });
  },
  // Keep the projection in the same scope as its live inputs. Otherwise a
  // nested status override can leave this snapshot reading the parent status.
  dependencies: [
    syncStatusProvider,
    isSyncInProgressProvider,
    pendingSyncCountProvider,
    networkStatusProvider,
    syncUnlockStateProvider,
  ],
);

/// Stream provider for authoritative sync-engine lock activity.
/// Emits the current lock state immediately, then listens for transitions.
final syncEngineActivityProvider = StreamProvider<bool>((ref) {
  if (!ref.watch(supabaseReadyProvider)) return Stream.value(false);
  final syncService = ref.watch(syncServiceProvider);

  Stream<bool> activityWithInitial() async* {
    yield syncService.isSyncing;
    await for (final isSyncing in syncService.syncActivityStream) {
      yield isSyncing;
    }
  }

  return activityWithInitial();
});

/// Database changes refresh the queue count even between sync cycles. The
/// revision also notices edits coalesced into an existing queue row.
final syncLocalChangeProvider =
    StreamProvider<({int revision, bool dataChanged})>((ref) async* {
      final db = ref.watch(databaseProvider);
      var revision = 0;
      const dataTables = {
        'projects',
        'agent_skills',
        'agent_skill_files',
        'tasks',
        'workspace_files',
        'conversations',
        'messages',
        'folders',
        'personas',
        'agent_runs',
        'agent_memories',
        'cost_events',
        'tool_data',
      };
      await for (final updates in db.tableUpdates()) {
        final dataChanged = updates.any(
          (update) => dataTables.contains(update.table),
        );
        if (dataChanged ||
            updates.any((update) => update.table == 'sync_queue')) {
          yield (revision: ++revision, dataChanged: dataChanged);
        }
      }
    });

/// Provider for pending sync count
final pendingSyncCountProvider = FutureProvider<int>((ref) async {
  if (!BackendBuildProfile.selected.isConfigured) return 0;
  ref.watch(syncLocalChangeProvider);
  final queueManager = ref.watch(syncQueueManagerProvider);
  return queueManager.getPendingCount();
});

/// Provider to check if sync is enabled
final syncEnabledProvider = FutureProvider<bool>((ref) async {
  if (!BackendBuildProfile.selected.isConfigured) return false;
  final authService = ref.watch(syncAuthProvider);
  // Re-read the per-account flag when login/logout changes the active secure
  // storage namespace instead of retaining a value from the prior identity.
  ref.watch(syncAuthStateProvider);
  return authService.isSyncEnabled();
});

/// Sync now preserves legacy admission for a missing flag, unlike periodic sync.
final deviceSyncAdmissionProvider = FutureProvider<bool>((ref) async {
  // Reuse the existing invalidation signal, but do not collapse absence to off.
  ref.watch(syncEnabledProvider);
  return !await isDeviceSyncDisabledForRef(ref, 'manual');
});

/// Provider to check if user is authenticated for sync
/// This provider reacts to auth state changes (including session restoration on app startup)
final isSyncAuthenticatedProvider = Provider<bool>((ref) {
  if (!BackendBuildProfile.selected.isConfigured) return false;
  final authService = ref.watch(syncAuthProvider);

  // Watch the auth state stream to react to session changes
  // This is important for app restart when Supabase restores the session
  ref.watch(syncAuthStateProvider);

  // Check current user directly (most accurate after state change)
  return authService.isAuthenticated;
});

/// Provider for current sync user email
/// Reacts to auth state changes to update email display
final syncUserEmailProvider = Provider<String?>((ref) {
  if (!BackendBuildProfile.selected.isConfigured) return null;
  final authService = ref.watch(syncAuthProvider);

  // Watch auth state to react to session changes
  ref.watch(syncAuthStateProvider);

  return authService.userEmail;
});

/// Whether the current sync session is backed by a recovery-phrase account.
final isAnonymousSyncAccountProvider = Provider<bool>((ref) {
  if (!BackendBuildProfile.selected.isConfigured) return false;
  try {
    final authService = ref.watch(syncAuthProvider);
    ref.watch(syncAuthStateProvider);
    return authService.isAnonymousAccount;
  } on Object catch (error) {
    // Fail closed: an unreadable auth service must not put the settings screen
    // into a provider error state, but the reason has to stay visible.
    AppLogger.instance.event(
      LogEvents.syncEngineActivityDegraded,
      fields: {'step': LogValue.token('anonymous_account_defaulted')},
      error: error,
      localErrorDetail: true,
    );
    return false;
  }
});

/// Provider to check if encryption is initialized
/// Reacts to immutable encryption state updates.
final isSyncEncryptionReadyProvider = Provider<bool>((ref) {
  final isReady = ref.watch(
    syncEncryptionProvider.select((state) => state.isInitialized),
  );
  AppLogger.instance.event(
    LogEvents.syncEngineActivityTrace,
    fields: {
      'check': LogValue.token('encryption_ready'),
      'ready': LogValue.flag(isReady),
    },
  );
  return isReady;
});

/// Whether an authenticated account has a locally staged encryption identity
/// that has not yet been committed to its server profile.
///
/// Errors remain visible as [AsyncError] so readiness consumers can fail
/// closed instead of mistaking an unreadable pending identity for no pending
/// identity.
final hasPendingSyncEncryptionIdentityProvider = FutureProvider<bool>((
  ref,
) async {
  if (!BackendBuildProfile.selected.isConfigured) return false;
  final authService = ref.watch(syncAuthProvider);
  ref.watch(syncAuthStateProvider);
  if (!authService.isAuthenticated) return false;
  return await authService.getPendingEncryptionIdentity() != null;
});

/// Refreshes the current binding after a Settings discard may have mutated it.
void refreshSettingsDiscardState(
  Ref ref,
  bool? completed,
  bool Function()? isBound,
) {
  if (completed == null || isBound?.call() != true) return;
  final storage = ref.read(secureStorageProvider);
  settleSettingsKeyDiscard(
    ref.read(syncEncryptionProvider.notifier),
    storage,
    completed: completed,
  );
  // The screen opens the prompt explicitly on success.
  ref.read(passphrasePromptShownProvider.notifier).state = true;
  // A compatibility failure must not add another potentially mutating read.
  if (completed || supportsSyncIdentityComparisonReads(storage)) {
    ref.invalidate(hasPendingSyncEncryptionIdentityProvider);
  }
  ref.invalidate(isSyncEncryptionReadyProvider);
  ref.invalidate(isSyncReadyProvider);
}

/// The fence survives route disposal, but never crosses an account boundary.
final syncReconciliationPendingProvider =
    NotifierProvider<SyncReconciliationPending, bool>(
      SyncReconciliationPending.new,
    );

/// Holds the active account's reconciliation fence across route disposal.
class SyncReconciliationPending extends Notifier<bool> {
  @override
  bool build() {
    ref.watch(localDataIdentityProvider);
    _recordPending(false);
    return false;
  }

  void setPending(bool pending) {
    state = pending;
    _recordPending(pending);
  }

  void _recordPending(bool pending) {
    AppLogger.instance.event(
      LogEvents.syncEngineActivityObserved,
      fields: {
        'state': LogValue.token('initial_reconciliation'),
        'enabled': LogValue.flag(pending),
      },
    );
  }
}

/// Provider to check if sync is fully ready (auth + encryption)
final isSyncReadyProvider = Provider<bool>((ref) {
  final isAuth = ref.watch(isSyncAuthenticatedProvider);
  final isEncrypted = ref.watch(isSyncEncryptionReadyProvider);
  final pendingIdentity = ref.watch(hasPendingSyncEncryptionIdentityProvider);
  final hasNoPendingIdentity =
      pendingIdentity.hasValue && pendingIdentity.value == false;
  final reconciliationPending = ref.watch(syncReconciliationPendingProvider);
  final isReady =
      isAuth && isEncrypted && hasNoPendingIdentity && !reconciliationPending;
  AppLogger.instance.event(
    LogEvents.syncEngineActivityTrace,
    fields: {
      'check': LogValue.token('sync_ready'),
      'ready': LogValue.flag(isReady),
      'authenticated': LogValue.flag(isAuth),
      'encrypted': LogValue.flag(isEncrypted),
      'pendingLoaded': LogValue.flag(pendingIdentity.hasValue),
      'pendingIdentity': LogValue.flag(pendingIdentity.value ?? false),
    },
  );
  return isReady;
});

class _SyncSaltRetryBudget {
  int attempts = 0;
}

// The budget survives a retry, but a new account or network state starts fresh.
final _syncSaltRetryBudgetProvider = Provider<_SyncSaltRetryBudget>((ref) {
  ref.watch(localDataIdentityProvider);
  final auth = ref.watch(syncAuthProvider);
  ref.watch(networkStatusProvider);
  ref.watch(
    // Snapshot delivery and encryption readiness do not change the account.
    // Only an authentication transition should restart a stopped salt probe.
    syncAuthStateProvider.select((_) => auth.isAuthenticated),
  );
  ref.watch(syncAccessDecisionProvider);
  return _SyncSaltRetryBudget();
});

/// Provider to check if user has existing encryption salt on server
/// This determines whether to show "Enter passphrase" vs "Create passphrase" dialog
/// Returns: true = salt exists (enter existing), false = no salt (create new), null = checking
final hasSyncSaltProvider = FutureProvider<bool>((ref) async {
  if (!BackendBuildProfile.selected.isConfigured) return false;
  final network = ref.watch(networkStatusProvider);
  final authService = ref.watch(syncAuthProvider);
  final budget = ref.watch(_syncSaltRetryBudgetProvider);
  final access = ref.watch(syncAccessDecisionProvider);
  Timer? retryTimer;
  var automaticRetry = false;
  ref.onDispose(() {
    retryTimer?.cancel();
    if (!automaticRetry) budget.attempts = 0;
  });

  void scheduleRetry(Object error) {
    if (access == EntitlementDecision.denied) return;
    final delay = syncProbeRetry(budget.attempts, error);
    if (delay == null || !ref.mounted) return;
    retryTimer = Timer(delay, () {
      if (!ref.mounted) return;
      budget.attempts++;
      automaticRetry = true;
      ref.invalidateSelf();
    });
  }

  if (!authService.isAuthenticated) {
    AppLogger.instance.event(
      LogEvents.syncEncryptionIdentityTrace,
      fields: {'step': LogValue.token('salt_check_unauthenticated')},
    );
    return false;
  }

  if (network == NetworkStatus.offline) {
    // Loading means unknown. A network change rebuilds this shared probe.
    return Completer<bool>().future;
  }
  try {
    final salt = await authService.getStoredSalt();
    if (ref.mounted) budget.attempts = 0;
    final hasSalt = salt != null;
    AppLogger.instance.event(
      LogEvents.syncEncryptionIdentityOk,
      fields: {
        'step': LogValue.token('salt_check'),
        'hasSalt': LogValue.flag(hasSalt),
      },
    );
    return hasSalt;
  } on BoundedRemoteTimeout catch (error) {
    scheduleRetry(error);
    rethrow;
  } catch (e) {
    AppLogger.instance.event(
      // The partition is switching or errored: a deferred probe, not a
      // failed remote read. A bootstrap retry-window skip made no remote call
      // either. The retry and the published error stay the same.
      e is SyncOwnershipException &&
              e.failure == SyncOwnershipFailure.partitionNotReady
          ? LogEvents.syncEncryptionIdentityDegraded
          : e is FailureDiagnostic && e.outcome == LogOutcome.blocked
          ? LogEvents.syncEncryptionIdentityBlocked
          : LogEvents.syncEncryptionIdentityFailed,
      fields: {
        'step': LogValue.token('salt_check'),
        'errorCode': LogValue.errorCode(stableDiagnosticErrorCode(e, 'sync')),
      },
      error: e,
    );
    scheduleRetry(e);
    rethrow;
  }
  // Riverpod's automatic backoff retains AsyncLoading after a failed probe.
  // Publish AsyncError during the wait so Error/Retry stay visible; only a
  // live probe should hide the retained error and any setup controls.
}, retry: (_, _) => null);

/// Explicit user/lifecycle recovery refreshes both halves of identity proof.
void refreshSyncIdentityProbes(Ref ref) {
  ref.invalidate(hasSyncSaltProvider);
  ref.invalidate(syncCloudAccountStateProvider);
}

/// Slow and finite retries: connectivity changes can still restart the probe.
Duration? syncProbeRetry(int retryCount, Object error) {
  // Bootstrap false (bootstrap_refused / bootstrap_retry_backoff) is
  // ambiguous, and 55P03 / remote_database_busy is temporary admission
  // contention. Only an explicit access refusal is stable for this account.
  if (error is SyncEncryptionIdentityDenied &&
      const {'entitlement', 'client_upgrade'}.contains(error.denialReason)) {
    return null;
  }
  if (error is SyncReasonException &&
      const {
        SyncStatusReason.serverWriteDenied,
        SyncStatusReason.subscriptionRequired,
      }.contains(error.reason)) {
    return null;
  }
  if (retryCount >= 4) return null;
  return Duration(seconds: 30 * (1 << retryCount));
}

/// Provider for queue statistics
final syncQueueStatsProvider = FutureProvider<SyncQueueStats>((ref) async {
  final queueManager = ref.watch(syncQueueManagerProvider);
  return queueManager.getStats();
});

/// Global sync lock to prevent multiple syncs from running in parallel
/// This is kept separate from SyncService to survive service recreation
/// CRITICAL: This lock survives when SyncService is recreated (e.g., when
/// attachmentSyncEnabledProvider changes and invalidates syncServiceProvider)
final globalSyncLockProvider = NotifierProvider<GlobalSyncLockNotifier, bool>(
  GlobalSyncLockNotifier.new,
);

/// Mutable state with the existing identity-based notification contract.
class GlobalSyncLockNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  bool get state => super.state;

  @override
  set state(bool value) => super.state = value;

  @override
  bool updateShouldNotify(bool previous, bool next) =>
      !identical(previous, next);
}

final passphrasePromptReservationProvider =
    Provider<PassphrasePromptReservation>((_) => PassphrasePromptReservation());

/// An in-flight prompt does not notify builds or consume the shown latch.
final class PassphrasePromptReservation {
  Object? owner;
  final _releaseCallbacks = <void Function()>{};

  void Function() onRelease(void Function() callback) {
    _releaseCallbacks.add(callback);
    return () => _releaseCallbacks.remove(callback);
  }

  void release(Object token) {
    if (!identical(owner, token)) return;
    owner = null;
    // Disposal may release during a frame. Wake contenders after it unwinds.
    for (final callback in _releaseCallbacks) {
      scheduleMicrotask(callback);
    }
    _releaseCallbacks.clear();
  }
}

/// Tracks if passphrase dialog was shown this session
/// This survives widget recreation (navigation away and back)
/// Resets when app restarts (which is correct - user needs to re-enter passphrase)
final passphrasePromptShownProvider =
    NotifierProvider<PassphrasePromptShownNotifier, bool>(
      PassphrasePromptShownNotifier.new,
    );

/// Mutable state with the existing identity-based notification contract.
class PassphrasePromptShownNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  bool get state => super.state;

  @override
  set state(bool value) => super.state = value;

  @override
  bool updateShouldNotify(bool previous, bool next) =>
      !identical(previous, next);
}

/// Check if a sync is currently in progress (globally)
final isSyncInProgressProvider = Provider<bool>((ref) {
  final engineActivity = ref
      .watch(syncEngineActivityProvider)
      .when(
        data: (isSyncing) => isSyncing,
        loading: () => false,
        error: (error, st) {
          AppLogger.instance.event(
            LogEvents.syncEngineActivityDegraded,
            error: error,
            stackTrace: st,
          );
          return false;
        },
      );
  return ref.watch(globalSyncLockProvider) || engineActivity;
});

/// Provider for attachment sync enabled setting (per-device)
/// Defaults to false, should be initialized from storage on app startup
final attachmentSyncEnabledProvider =
    NotifierProvider<AttachmentSyncEnabledNotifier, bool>(
      AttachmentSyncEnabledNotifier.new,
    );

/// Mutable state with the existing identity-based notification contract.
class AttachmentSyncEnabledNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  bool get state => super.state;

  @override
  set state(bool value) => super.state = value;

  @override
  bool updateShouldNotify(bool previous, bool next) =>
      !identical(previous, next);
}

/// Future provider to load attachment sync setting from storage
final loadAttachmentSyncSettingProvider = FutureProvider<bool>((ref) async {
  if (!BackendBuildProfile.selected.isConfigured) return false;
  final authService = ref.watch(syncAuthProvider);
  try {
    final value = await authService.getAttachmentSyncEnabled();
    AppLogger.instance.event(
      LogEvents.syncAttachmentSettingTrace,
      fields: {
        'step': LogValue.token('loaded'),
        'enabled': LogValue.flag(value),
      },
    );
    return value;
  } catch (e) {
    AppLogger.instance.event(
      LogEvents.syncSyncSettingFailed,
      fields: {'setting': LogValue.token('attachment_sync')},
      error: e,
      localErrorDetail: true,
    );
    return false;
  }
});

/// Provider for SyncConflictHandler
final syncConflictHandlerProvider = Provider<SyncConflictHandler>((ref) {
  final db = ref.watch(databaseProvider);
  return SyncConflictHandler(db, ref.watch(syncQueueManagerProvider));
});

/// Provider for conflict count
final conflictCountProvider = FutureProvider<int>((ref) async {
  try {
    final handler = ref.watch(syncConflictHandlerProvider);
    return await handler.getConflictCount();
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.syncConflictCountLoadFailed,
      error: error,
      stackTrace: stackTrace,
    );
    rethrow;
  }
});

/// Provider for AttachmentSyncService
final attachmentSyncServiceProvider = Provider<AttachmentSyncService>((ref) {
  final db = ref.watch(databaseProvider);
  // Key readiness is live state; it must not replace the engine or its lock.
  final encryption = ref.watch(syncEncryptionProvider.notifier);
  final auth = ref.watch(syncAuthProvider);

  return AttachmentSyncService(
    httpClientFactory: ref.watch(httpClientFactoryProvider),
    db: db,
    encryption: encryption,
    auth: auth,
    blobStore: ref.watch(remoteBlobStoreProvider),
    legacyBlobStore: ref.watch(legacyAttachmentBlobStoreProvider),
    ownershipGuard: ref.watch(syncIdentityGuardProvider),
    canUpload: () => ref.read(syncAccessProvider),
  );
});

/// Provider to set up helper model settings sync callback.
/// This must be watched somewhere (e.g., sync scheduler initialization) to activate.
/// When helper model settings change, this triggers a debounced push to cloud.
final titleGenSyncCallbackProvider = Provider<void>((ref) {
  final helperNotifier = ref.read(helperModelSettingsProvider.notifier);

  // Set up callback to queue debounced push when changed
  helperNotifier.onSettingsChanged = () {
    final isSyncReady = ref.read(isSyncReadyProvider);
    if (!isSyncReady) {
      AppLogger.instance.event(
        LogEvents.syncSyncSettingTrace,
        fields: {
          'setting': LogValue.token('title_gen_settings'),
          'step': LogValue.token('sync_not_ready'),
        },
      );
      return;
    }
    if (!ref.read(syncAccessProvider)) {
      AppLogger.instance.event(
        LogEvents.syncSyncSettingTrace,
        fields: {
          'setting': LogValue.token('title_gen_settings'),
          'step': LogValue.token('write_locked'),
        },
      );
      return;
    }

    AppLogger.instance.event(
      LogEvents.syncSyncSettingObserved,
      fields: {
        'setting': LogValue.token('title_gen_settings'),
        'step': LogValue.token('push_queued'),
      },
    );

    // Queue the push via debounced service
    ref.read(debouncedSettingsPushProvider).queuePush('title_gen_settings');
  };

  return;
});

/// Provider to set up model settings sync callback.
/// When model settings change, this triggers a debounced push to cloud.
final modelSettingsSyncCallbackProvider = Provider<void>((ref) {
  final modelNotifier = ref.read(modelSettingsProvider.notifier);

  modelNotifier.onSettingsChanged = () {
    final isSyncReady = ref.read(isSyncReadyProvider);
    if (!isSyncReady) {
      AppLogger.instance.event(
        LogEvents.syncSyncSettingTrace,
        fields: {
          'setting': LogValue.token('model_settings'),
          'step': LogValue.token('sync_not_ready'),
        },
      );
      return;
    }
    if (!ref.read(syncAccessProvider)) {
      AppLogger.instance.event(
        LogEvents.syncSyncSettingTrace,
        fields: {
          'setting': LogValue.token('model_settings'),
          'step': LogValue.token('write_locked'),
        },
      );
      return;
    }

    AppLogger.instance.event(
      LogEvents.syncSyncSettingObserved,
      fields: {
        'setting': LogValue.token('model_settings'),
        'step': LogValue.token('push_queued'),
      },
    );

    ref.read(debouncedSettingsPushProvider).queuePush('model_settings');
  };

  return;
});

/// Provider to set up web search settings sync callback.
/// When web search settings change, this triggers a debounced push to cloud.
final webSearchSettingsSyncCallbackProvider = Provider<void>((ref) {
  final webSearchNotifier = ref.read(webSearchSettingsProvider.notifier);

  webSearchNotifier.onSettingsChanged = () {
    final isSyncReady = ref.read(isSyncReadyProvider);
    if (!isSyncReady) {
      AppLogger.instance.event(
        LogEvents.syncSyncSettingTrace,
        fields: {
          'setting': LogValue.token('web_search_settings'),
          'step': LogValue.token('sync_not_ready'),
        },
      );
      return;
    }
    if (!ref.read(syncAccessProvider)) {
      AppLogger.instance.event(
        LogEvents.syncSyncSettingTrace,
        fields: {
          'setting': LogValue.token('web_search_settings'),
          'step': LogValue.token('write_locked'),
        },
      );
      return;
    }

    AppLogger.instance.event(
      LogEvents.syncSyncSettingObserved,
      fields: {
        'setting': LogValue.token('web_search_settings'),
        'step': LogValue.token('push_queued'),
      },
    );

    ref.read(debouncedSettingsPushProvider).queuePush('web_search_settings');
  };

  return;
});

/// Provider to set up system prompts sync callback.
/// When custom system prompts change, this triggers a debounced push to cloud.
final systemPromptsSyncCallbackProvider = Provider<void>((ref) {
  final promptsRepo = ref.read(systemPromptRepositoryProvider);

  promptsRepo.onPromptsChanged = () {
    final isSyncReady = ref.read(isSyncReadyProvider);
    if (!isSyncReady) {
      AppLogger.instance.event(
        LogEvents.syncSyncSettingTrace,
        fields: {
          'setting': LogValue.token('system_prompts'),
          'step': LogValue.token('sync_not_ready'),
        },
      );
      return;
    }
    if (!ref.read(syncAccessProvider)) {
      AppLogger.instance.event(
        LogEvents.syncSyncSettingTrace,
        fields: {
          'setting': LogValue.token('system_prompts'),
          'step': LogValue.token('write_locked'),
        },
      );
      return;
    }

    AppLogger.instance.event(
      LogEvents.syncSyncSettingObserved,
      fields: {
        'setting': LogValue.token('system_prompts'),
        'step': LogValue.token('push_queued'),
      },
    );

    ref.read(debouncedSettingsPushProvider).queuePush('system_prompts');
  };

  return;
});

/// Provider to set up chat retention settings sync callback.
/// When retention settings change, this triggers a debounced push to cloud.
final chatRetentionSyncCallbackProvider = Provider<void>((ref) {
  final retentionNotifier = ref.read(chatRetentionSettingsProvider.notifier);

  retentionNotifier.onSettingsChanged = () {
    final isSyncReady = ref.read(isSyncReadyProvider);
    if (!isSyncReady) {
      AppLogger.instance.event(
        LogEvents.syncSyncSettingTrace,
        fields: {
          'setting': LogValue.token('chat_retention_settings'),
          'step': LogValue.token('sync_not_ready'),
        },
      );
      return;
    }
    if (!ref.read(syncAccessProvider)) {
      AppLogger.instance.event(
        LogEvents.syncSyncSettingTrace,
        fields: {
          'setting': LogValue.token('chat_retention_settings'),
          'step': LogValue.token('write_locked'),
        },
      );
      return;
    }

    AppLogger.instance.event(
      LogEvents.syncSyncSettingObserved,
      fields: {
        'setting': LogValue.token('chat_retention_settings'),
        'step': LogValue.token('push_queued'),
      },
    );

    ref
        .read(debouncedSettingsPushProvider)
        .queuePush('chat_retention_settings');
  };

  return;
});
