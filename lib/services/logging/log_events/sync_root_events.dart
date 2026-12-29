// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const syncUnlockEntitlementObserved = LogEvent(
  LogSubsystem.sync,
  'unlock_entitlement',
  LogOutcome.observed,
  category: LogCategory.sync,
);

const syncKeyDerivationTrace = LogEvent(
  LogSubsystem.sync,
  'key_derivation',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncKeyDerivationOk = LogEvent(
  LogSubsystem.sync,
  'key_derivation',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncKeyDerivationDegraded = LogEvent(
  LogSubsystem.sync,
  'key_derivation',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncCryptoTransformTrace = LogEvent(
  LogSubsystem.sync,
  'crypto_transform',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncCryptoTransformOk = LogEvent(
  LogSubsystem.sync,
  'crypto_transform',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncCryptoTransformDegraded = LogEvent(
  LogSubsystem.sync,
  'crypto_transform',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncConnectivityTrace = LogEvent(
  LogSubsystem.sync,
  'connectivity',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncConnectivityObserved = LogEvent(
  LogSubsystem.sync,
  'connectivity',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncConnectivityDegraded = LogEvent(
  LogSubsystem.sync,
  'connectivity',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncConflictLoadFailed = LogEvent(
  LogSubsystem.sync,
  'conflict_load',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncConflictResolveOk = LogEvent(
  LogSubsystem.sync,
  'conflict_resolve',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncEngineActivityTrace = LogEvent(
  LogSubsystem.sync,
  'engine_activity',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncSyncSettingFailed = LogEvent(
  LogSubsystem.sync,
  'sync_setting',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncEncryptionKeyStarted = LogEvent(
  LogSubsystem.sync,
  'encryption_key',
  LogOutcome.started,
  category: LogCategory.sync,
);
const syncEncryptionKeyTrace = LogEvent(
  LogSubsystem.sync,
  'encryption_key',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncEncryptionKeyOk = LogEvent(
  LogSubsystem.sync,
  'encryption_key',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncEncryptionKeyDegraded = LogEvent(
  LogSubsystem.sync,
  'encryption_key',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncEncryptionKeyFailed = LogEvent(
  LogSubsystem.sync,
  'encryption_key',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncBlobStoreDegraded = LogEvent(
  LogSubsystem.sync,
  'blob_store',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncQueueItemTrace = LogEvent(
  LogSubsystem.sync,
  'queue_item',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncQueueItemDegraded = LogEvent(
  LogSubsystem.sync,
  'queue_item',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncQueueDeadLetterDegraded = LogEvent(
  LogSubsystem.sync,
  'queue_dead_letter',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncQueueAccessTrace = LogEvent(
  LogSubsystem.sync,
  'queue_access',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncQueueAccessFailed = LogEvent(
  LogSubsystem.sync,
  'queue_access',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncQueueMaintenanceObserved = LogEvent(
  LogSubsystem.sync,
  'queue_maintenance',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncQueueMaintenanceFailed = LogEvent(
  LogSubsystem.sync,
  'queue_maintenance',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncQueuePopulationStarted = LogEvent(
  LogSubsystem.sync,
  'queue_population',
  LogOutcome.started,
  category: LogCategory.sync,
);
const syncQueuePopulationProgress = LogEvent(
  LogSubsystem.sync,
  'queue_population',
  LogOutcome.progress,
  category: LogCategory.sync,
);
const syncQueuePopulationOk = LogEvent(
  LogSubsystem.sync,
  'queue_population',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncQueuePopulationFailed = LogEvent(
  LogSubsystem.sync,
  'queue_population',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncSchedulerLifecycleOk = LogEvent(
  LogSubsystem.sync,
  'scheduler_lifecycle',
  LogOutcome.ok,
  category: LogCategory.general,
);
const syncSchedulerLifecycleFailed = LogEvent(
  LogSubsystem.sync,
  'scheduler_lifecycle',
  LogOutcome.failed,
  category: LogCategory.general,
);
const syncSchedulerLifecycleDegraded = LogEvent(
  LogSubsystem.sync,
  'scheduler_lifecycle',
  LogOutcome.degraded,
  category: LogCategory.general,
);

const syncHermesMediaModeObserved = LogEvent(
  LogSubsystem.sync,
  'hermes_media_mode',
  LogOutcome.observed,
  category: LogCategory.sync,
);

const syncHermesOutboxStarted = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox',
  LogOutcome.started,
  category: LogCategory.sync,
);

const syncHermesOutboxOk = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox',
  LogOutcome.ok,
  category: LogCategory.sync,
);

const syncHermesOutboxFailed = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox',
  LogOutcome.failed,
  category: LogCategory.sync,
);

const syncHermesOutboxDegraded = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox',
  LogOutcome.degraded,
  category: LogCategory.sync,
);

const syncHermesOutboxTimedOut = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);

const syncHermesOutboxCancelled = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox',
  LogOutcome.cancelled,
  category: LogCategory.sync,
);

const syncHermesSessionDegraded = LogEvent(
  LogSubsystem.sync,
  'hermes_session',
  LogOutcome.degraded,
  category: LogCategory.sync,
);

const syncHermesSessionTimedOut = LogEvent(
  LogSubsystem.sync,
  'hermes_session',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);

const syncHermesSessionFailed = LogEvent(
  LogSubsystem.sync,
  'hermes_session',
  LogOutcome.failed,
  category: LogCategory.sync,
);

const syncAuthObservationDegraded = LogEvent(
  LogSubsystem.sync,
  'auth_observation',
  LogOutcome.degraded,
  category: LogCategory.sync,
);

const syncAuthObservationTimedOut = LogEvent(
  LogSubsystem.sync,
  'auth_observation',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);

const syncKeyMutationDegraded = LogEvent(
  LogSubsystem.sync,
  'key_mutation',
  LogOutcome.degraded,
  category: LogCategory.sync,
);

const syncKeyMutationTimedOut = LogEvent(
  LogSubsystem.sync,
  'key_mutation',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);

const syncRealtimeObservationDegraded = LogEvent(
  LogSubsystem.sync,
  'realtime_observation',
  LogOutcome.degraded,
  category: LogCategory.sync,
);

const syncRealtimeObservationTimedOut = LogEvent(
  LogSubsystem.sync,
  'realtime_observation',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);

/// A departed account's pending device-key erase: run, failed, or dropped
/// because that account signed in again on this device.
const syncDepartedErasureOk = LogEvent(
  LogSubsystem.sync,
  'departed_erasure',
  LogOutcome.ok,
  category: LogCategory.sync,
);

const syncDepartedErasureFailed = LogEvent(
  LogSubsystem.sync,
  'departed_erasure',
  LogOutcome.failed,
  category: LogCategory.sync,
);

const syncDepartedErasureCancelled = LogEvent(
  LogSubsystem.sync,
  'departed_erasure',
  LogOutcome.cancelled,
  category: LogCategory.sync,
);

const syncRootEvents = <LogEvent>[
  syncUnlockEntitlementObserved,
  syncDepartedErasureOk,
  syncDepartedErasureFailed,
  syncDepartedErasureCancelled,
  syncHermesMediaModeObserved,
  syncHermesOutboxStarted,
  syncHermesOutboxOk,
  syncHermesOutboxFailed,
  syncHermesOutboxDegraded,
  syncHermesOutboxTimedOut,
  syncHermesOutboxCancelled,

  syncRealtimeObservationTimedOut,
  syncRealtimeObservationDegraded,
  syncKeyMutationTimedOut,
  syncKeyMutationDegraded,
  syncAuthObservationTimedOut,
  syncAuthObservationDegraded,
  syncHermesSessionTimedOut,
  syncHermesSessionDegraded,
  syncHermesSessionFailed,
  syncKeyDerivationTrace,
  syncKeyDerivationOk,
  syncKeyDerivationDegraded,
  syncCryptoTransformTrace,
  syncCryptoTransformOk,
  syncCryptoTransformDegraded,
  syncConnectivityTrace,
  syncConnectivityObserved,
  syncConnectivityDegraded,
  syncConflictLoadFailed,
  syncConflictResolveOk,
  syncEngineActivityTrace,
  syncSyncSettingFailed,
  syncEncryptionKeyStarted,
  syncEncryptionKeyTrace,
  syncEncryptionKeyOk,
  syncEncryptionKeyDegraded,
  syncEncryptionKeyFailed,
  syncBlobStoreDegraded,
  syncQueueItemTrace,
  syncQueueItemDegraded,
  syncQueueDeadLetterDegraded,
  syncQueueAccessTrace,
  syncQueueAccessFailed,
  syncQueueMaintenanceObserved,
  syncQueueMaintenanceFailed,
  syncQueuePopulationStarted,
  syncQueuePopulationProgress,
  syncQueuePopulationOk,
  syncQueuePopulationFailed,
  syncSchedulerLifecycleOk,
  syncSchedulerLifecycleFailed,
  syncSchedulerLifecycleDegraded,
];
