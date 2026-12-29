// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

/// A native owner remains blocked after an unknown detach-close outcome.
const storageEngineLockDetachDegraded = LogEvent(
  LogSubsystem.storage,
  'engine_lock_detach',
  LogOutcome.degraded,
  category: LogCategory.storage,
);

/// A failed file lock's two errno readings differed: the first may have been
/// overwritten between flock and its reading. Errno numbers, platform and
/// runtime only.
const storageOwnedFileLockErrnoDegraded = LogEvent(
  LogSubsystem.storage,
  'owned_file_lock_errno',
  LogOutcome.degraded,
  category: LogCategory.storage,
);

const storageWorkspacePublicationDetachDegraded = LogEvent(
  LogSubsystem.storage,
  'workspace_publication_detach',
  LogOutcome.degraded,
  category: LogCategory.storage,
);

/// Malformed portable message metadata remains unchanged and grants no authority.
const storagePortableMetadataDecodeDegraded = LogEvent(
  LogSubsystem.storage,
  'portable_metadata_decode',
  LogOutcome.degraded,
  category: LogCategory.storage,
);

const storageHermesMediaDegraded = LogEvent(
  LogSubsystem.storage,
  'hermes_media',
  LogOutcome.degraded,
  category: LogCategory.storage,
);
const storageHermesMediaCancelObserved = LogEvent(
  LogSubsystem.storage,
  'hermes_media_cancel',
  LogOutcome.observed,
  category: LogCategory.storage,
);
const storageSchemaMigrationStarted = LogEvent(
  LogSubsystem.storage,
  'schema_migration',
  LogOutcome.started,
  category: LogCategory.storage,
);
const storageSchemaMigrationProgress = LogEvent(
  LogSubsystem.storage,
  'schema_migration',
  LogOutcome.progress,
  category: LogCategory.storage,
);
const storageSchemaMigrationOk = LogEvent(
  LogSubsystem.storage,
  'schema_migration',
  LogOutcome.ok,
  category: LogCategory.storage,
);
const storageSchemaMigrationStepFailed = LogEvent(
  LogSubsystem.storage,
  'schema_migration_step',
  LogOutcome.failed,
  category: LogCategory.storage,
);
const storageSchemaRepairDegraded = LogEvent(
  LogSubsystem.storage,
  'schema_repair',
  LogOutcome.degraded,
  category: LogCategory.storage,
);
const storageRestoreCandidateValidationFailed = LogEvent(
  LogSubsystem.storage,
  'restore_candidate_validation',
  LogOutcome.failed,
  category: LogCategory.storage,
);
const storageThemeSettingsMigrationOk = LogEvent(
  LogSubsystem.storage,
  'theme_settings_migration',
  LogOutcome.ok,
  category: LogCategory.general,
);
const storageAgentRunBackfillOk = LogEvent(
  LogSubsystem.storage,
  'agent_run_backfill',
  LogOutcome.ok,
  category: LogCategory.general,
);
const storageDatabaseCloseDegraded = LogEvent(
  LogSubsystem.storage,
  'database_close',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const storageLocalDataPartitionOk = LogEvent(
  LogSubsystem.storage,
  'local_data_partition',
  LogOutcome.ok,
  category: LogCategory.general,
);

/// An identity switch passed its early exits and began its awaited steps.
const storageLocalDataPartitionSwitchStarted = LogEvent(
  LogSubsystem.storage,
  'local_data_partition_switch',
  LogOutcome.started,
  category: LogCategory.general,
);

/// One step of an identity switch finished; `elapsedMs` counts from the start.
const storageLocalDataPartitionSwitchProgress = LogEvent(
  LogSubsystem.storage,
  'local_data_partition_switch',
  LogOutcome.progress,
  category: LogCategory.general,
);
const storageLocalDataPartitionSwitchFailed = LogEvent(
  LogSubsystem.storage,
  'local_data_partition_switch',
  LogOutcome.failed,
  category: LogCategory.general,
);
const storageAccountDeletionCutoverStarted = LogEvent(
  LogSubsystem.storage,
  'account_deletion_cutover',
  LogOutcome.started,
  category: LogCategory.general,
);
const storageAccountDeletionCutoverProgress = LogEvent(
  LogSubsystem.storage,
  'account_deletion_cutover',
  LogOutcome.progress,
  category: LogCategory.general,
);
const storageAccountDeletionCutoverOk = LogEvent(
  LogSubsystem.storage,
  'account_deletion_cutover',
  LogOutcome.ok,
  category: LogCategory.general,
);
const storageAccountDeletionCutoverFailed = LogEvent(
  LogSubsystem.storage,
  'account_deletion_cutover',
  LogOutcome.failed,
  category: LogCategory.general,
);
const storageDatabaseReplacementStageDegraded = LogEvent(
  LogSubsystem.storage,
  'database_replacement_stage',
  LogOutcome.degraded,
  category: LogCategory.storage,
);
const storageDatabaseReplacementDegraded = LogEvent(
  LogSubsystem.storage,
  'database_replacement',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const storageDatabaseReplacementFailed = LogEvent(
  LogSubsystem.storage,
  'database_replacement',
  LogOutcome.failed,
  category: LogCategory.general,
);
const storageSecureStorageRetryTrace = LogEvent(
  LogSubsystem.storage,
  'secure_storage_retry',
  LogOutcome.trace,
  category: LogCategory.storage,
);
const storageSecureStorageKeyCheckDegraded = LogEvent(
  LogSubsystem.storage,
  'secure_storage_key_check',
  LogOutcome.degraded,
  category: LogCategory.storage,
);
const storageBackupKeyCleanupDegraded = LogEvent(
  LogSubsystem.storage,
  'backup_key_cleanup',
  LogOutcome.degraded,
  category: LogCategory.storage,
);
const storageChatRetentionTrace = LogEvent(
  LogSubsystem.storage,
  'chat_retention',
  LogOutcome.trace,
  category: LogCategory.storage,
);
const storageChatRetentionStarted = LogEvent(
  LogSubsystem.storage,
  'chat_retention',
  LogOutcome.started,
  category: LogCategory.storage,
);
const storageChatRetentionOk = LogEvent(
  LogSubsystem.storage,
  'chat_retention',
  LogOutcome.ok,
  category: LogCategory.storage,
);
const storageChatRetentionFailed = LogEvent(
  LogSubsystem.storage,
  'chat_retention',
  LogOutcome.failed,
  category: LogCategory.storage,
);
const storageChatRetentionCountFailed = LogEvent(
  LogSubsystem.storage,
  'chat_retention_count',
  LogOutcome.failed,
  category: LogCategory.storage,
);
const storageDocxExtractionTrace = LogEvent(
  LogSubsystem.storage,
  'docx_extraction',
  LogOutcome.trace,
  category: LogCategory.storage,
);
const storageDocxExtractionDegraded = LogEvent(
  LogSubsystem.storage,
  'docx_extraction',
  LogOutcome.degraded,
  category: LogCategory.storage,
);
const storageDocxExtractionFailed = LogEvent(
  LogSubsystem.storage,
  'docx_extraction',
  LogOutcome.failed,
  category: LogCategory.storage,
);
const storageFilePickerTrace = LogEvent(
  LogSubsystem.storage,
  'file_picker',
  LogOutcome.trace,
  category: LogCategory.storage,
);
const storageFilePickerDegraded = LogEvent(
  LogSubsystem.storage,
  'file_picker',
  LogOutcome.degraded,
  category: LogCategory.storage,
);
const storageFileValidationBlocked = LogEvent(
  LogSubsystem.storage,
  'file_validation',
  LogOutcome.blocked,
  category: LogCategory.storage,
);
const storageImageCompressionTrace = LogEvent(
  LogSubsystem.storage,
  'image_compression',
  LogOutcome.trace,
  category: LogCategory.storage,
);
const storageImageCompressionStarted = LogEvent(
  LogSubsystem.storage,
  'image_compression',
  LogOutcome.started,
  category: LogCategory.storage,
);
const storageImageCompressionOk = LogEvent(
  LogSubsystem.storage,
  'image_compression',
  LogOutcome.ok,
  category: LogCategory.storage,
);
const storageImageCompressionDegraded = LogEvent(
  LogSubsystem.storage,
  'image_compression',
  LogOutcome.degraded,
  category: LogCategory.storage,
);
const storageImageCompressionFailed = LogEvent(
  LogSubsystem.storage,
  'image_compression',
  LogOutcome.failed,
  category: LogCategory.storage,
);
const storageImageGalleryCleanupDegraded = LogEvent(
  LogSubsystem.storage,
  'image_gallery_cleanup',
  LogOutcome.degraded,
  category: LogCategory.storage,
);
const storageLegacyGuestJournalDegraded = LogEvent(
  LogSubsystem.storage,
  'legacy_guest_journal',
  LogOutcome.degraded,
  category: LogCategory.backup,
);
const storageLegacyGuestImportOk = LogEvent(
  LogSubsystem.storage,
  'legacy_guest_import',
  LogOutcome.ok,
  category: LogCategory.storage,
);
const storageLegacyGuestImportMarkerDegraded = LogEvent(
  LogSubsystem.storage,
  'legacy_guest_import_marker',
  LogOutcome.degraded,
  category: LogCategory.storage,
);
const storageLegacyGuestSyncFailed = LogEvent(
  LogSubsystem.storage,
  'legacy_guest_sync',
  LogOutcome.failed,
  category: LogCategory.storage,
);
const storageLegacyGuestSyncOk = LogEvent(
  LogSubsystem.storage,
  'legacy_guest_sync',
  LogOutcome.ok,
  category: LogCategory.storage,
);
const storageLegacyGuestCheckpointDegraded = LogEvent(
  LogSubsystem.storage,
  'legacy_guest_checkpoint',
  LogOutcome.degraded,
  category: LogCategory.storage,
);
const storageLegacyGuestAssetCleanupDegraded = LogEvent(
  LogSubsystem.storage,
  'legacy_guest_asset_cleanup',
  LogOutcome.degraded,
  category: LogCategory.storage,
);
const storageDatabaseStartupOk = LogEvent(
  LogSubsystem.storage,
  'database_startup',
  LogOutcome.ok,
  category: LogCategory.general,
);
const storageDatabaseInfoObserved = LogEvent(
  LogSubsystem.storage,
  'database_info',
  LogOutcome.observed,
  category: LogCategory.storage,
);
const storageDatabaseInfoTrace = LogEvent(
  LogSubsystem.storage,
  'database_info',
  LogOutcome.trace,
  category: LogCategory.storage,
);
const storageLocalDataClientObserved = LogEvent(
  LogSubsystem.storage,
  'local_data_client',
  LogOutcome.observed,
  category: LogCategory.general,
);
const storageStartupRetentionOk = LogEvent(
  LogSubsystem.storage,
  'startup_retention',
  LogOutcome.ok,
  category: LogCategory.general,
);
const storageStartupRetentionFailed = LogEvent(
  LogSubsystem.storage,
  'startup_retention',
  LogOutcome.failed,
  category: LogCategory.general,
);
const storageDiagnosticLogsClearOk = LogEvent(
  LogSubsystem.storage,
  'diagnostic_logs_clear',
  LogOutcome.ok,
  category: LogCategory.general,
);

/// Persisted backup key material could not be decoded.
const storageBackupKeyMaterialDecodeDegraded = LogEvent(
  LogSubsystem.storage,
  'backup_key_material_decode',
  LogOutcome.degraded,
  category: LogCategory.storage,
);

/// A persisted backup verifier record could not be decoded.
const storageBackupVerifierDecodeDegraded = LogEvent(
  LogSubsystem.storage,
  'backup_verifier_decode',
  LogOutcome.degraded,
  category: LogCategory.storage,
);

/// A temporary exported share file could not be removed after its retention
/// interval.
const storageExportTempCleanupDegraded = LogEvent(
  LogSubsystem.storage,
  'export_temp_cleanup',
  LogOutcome.degraded,
  category: LogCategory.storage,
);

/// Temporary image-compression artifacts could not be removed.
const storageImageCompressionCleanupDegraded = LogEvent(
  LogSubsystem.storage,
  'image_compression_cleanup',
  LogOutcome.degraded,
  category: LogCategory.storage,
);

/// The authentication identity observer could not be cancelled during
/// partition-controller disposal.
const storageLocalDataObserverCleanupDegraded = LogEvent(
  LogSubsystem.storage,
  'local_data_observer_cleanup',
  LogOutcome.degraded,
  category: LogCategory.general,
);

/// An explicit retry of the blocked local-data boundary operation failed
/// unexpectedly.
const storageLocalDataPartitionRetryFailed = LogEvent(
  LogSubsystem.storage,
  'local_data_partition_retry',
  LogOutcome.failed,
  category: LogCategory.general,
);

/// Periodic active-log retention cleanup did not complete.
const storageLogCleanupDegraded = LogEvent(
  LogSubsystem.storage,
  'log_cleanup',
  LogOutcome.degraded,
  category: LogCategory.storage,
);

/// A temporary file could not be removed after use.
const storageTemporaryFileCleanupDegraded = LogEvent(
  LogSubsystem.storage,
  'temporary_file_cleanup',
  LogOutcome.degraded,
  category: LogCategory.storage,
);

/// The terminal outcome of the migration ladder for one app launch.
///
/// [storageSchemaMigrationOk] marks the ladder finishing, but nothing records
/// the from/to pair and elapsed time for a launch that had nothing to migrate,
/// so a fleet-wide view cannot tell "everyone is on v42" from "nobody reported".
const storageSchemaMigrationObserved = LogEvent(
  LogSubsystem.storage,
  'schema_migration',
  LogOutcome.observed,
  category: LogCategory.storage,
  remote: true,
);

/// An owner close hook did not settle successfully.
const storageLocalDataAdmissionCloseFailed = LogEvent(
  LogSubsystem.storage,
  'local_data_admission_close',
  LogOutcome.failed,
  category: LogCategory.storage,
);

/// Reopening was refused while owner close was pending or failed.
const storageLocalDataAdmissionReopenBlocked = LogEvent(
  LogSubsystem.storage,
  'local_data_admission_reopen',
  LogOutcome.blocked,
  category: LogCategory.storage,
);

/// A saved MCP registry could not be decoded; no servers are enabled from it.
const storageMcpServerRegistryDegraded = LogEvent(
  LogSubsystem.storage,
  'mcp_server_registry',
  LogOutcome.degraded,
  category: LogCategory.storage,
);

/// Whether the Windows Store app-data directory has a system-owned alias.
const storageAppDataRootObserved = LogEvent(
  LogSubsystem.storage,
  'app_data_root',
  LogOutcome.observed,
  category: LogCategory.storage,
);

/// An attachment path escaped its intended storage directory.
const storageAttachmentPathBlocked = LogEvent(
  LogSubsystem.storage,
  'attachment_path',
  LogOutcome.blocked,
  category: LogCategory.storage,
);

const storagePolicyMutationDegraded = LogEvent(
  LogSubsystem.storage,
  'policy_mutation',
  LogOutcome.degraded,
  category: LogCategory.storage,
);
const storagePolicyMutationTimedOut = LogEvent(
  LogSubsystem.storage,
  'policy_mutation',
  LogOutcome.timedOut,
  category: LogCategory.storage,
);

const storagePrivateReadDegraded = LogEvent(
  LogSubsystem.storage,
  'private_read',
  LogOutcome.degraded,
  category: LogCategory.storage,
);
const storagePrivateReadTimedOut = LogEvent(
  LogSubsystem.storage,
  'private_read',
  LogOutcome.timedOut,
  category: LogCategory.storage,
);

const storageAuthPersistenceDegraded = LogEvent(
  LogSubsystem.storage,
  'auth_persistence',
  LogOutcome.degraded,
  category: LogCategory.storage,
);
const storageAuthPersistenceTimedOut = LogEvent(
  LogSubsystem.storage,
  'auth_persistence',
  LogOutcome.timedOut,
  category: LogCategory.storage,
);

/// Reads only the database key; presence never includes its value.
const storageDatabaseKeyReadStarted = LogEvent(
  LogSubsystem.storage,
  'database_key_read',
  LogOutcome.started,
  category: LogCategory.storage,
);

/// Reads only the database key; presence never includes its value.
const storageDatabaseKeyReadOk = LogEvent(
  LogSubsystem.storage,
  'database_key_read',
  LogOutcome.ok,
  category: LogCategory.storage,
);

/// Reads only the database key; presence never includes its value.
const storageDatabaseKeyReadFailed = LogEvent(
  LogSubsystem.storage,
  'database_key_read',
  LogOutcome.failed,
  category: LogCategory.storage,
);

/// Flushes a newly generated database key before database creation.
const storageDatabaseKeyDurabilityStarted = LogEvent(
  LogSubsystem.storage,
  'database_key_durability',
  LogOutcome.started,
  category: LogCategory.storage,
);

/// Flushes a newly generated database key before database creation.
const storageDatabaseKeyDurabilityOk = LogEvent(
  LogSubsystem.storage,
  'database_key_durability',
  LogOutcome.ok,
  category: LogCategory.storage,
);

/// Flushes a newly generated database key before database creation.
const storageDatabaseKeyDurabilityFailed = LogEvent(
  LogSubsystem.storage,
  'database_key_durability',
  LogOutcome.failed,
  category: LogCategory.storage,
);

/// Key/cipher preparation retains database and sidecar facts on every outcome.
const storageDatabaseKeyPrepareStarted = LogEvent(
  LogSubsystem.storage,
  'database_key_prepare',
  LogOutcome.started,
  category: LogCategory.storage,
);

/// Key/cipher preparation retains database and sidecar facts on every outcome.
const storageDatabaseKeyPrepareOk = LogEvent(
  LogSubsystem.storage,
  'database_key_prepare',
  LogOutcome.ok,
  category: LogCategory.storage,
);

/// Key/cipher preparation retains database and sidecar facts on every outcome.
const storageDatabaseKeyPrepareFailed = LogEvent(
  LogSubsystem.storage,
  'database_key_prepare',
  LogOutcome.failed,
  category: LogCategory.storage,
);

/// Every event declared in this library, in declaration order.
/// Explicit-consent preservation of an unreadable local database generation.
const storageLocalDataSetAsideStarted = LogEvent(
  LogSubsystem.storage,
  'local_data_set_aside',
  LogOutcome.started,
  category: LogCategory.storage,
);
const storageLocalDataSetAsideOk = LogEvent(
  LogSubsystem.storage,
  'local_data_set_aside',
  LogOutcome.ok,
  category: LogCategory.storage,
);
const storageLocalDataSetAsideFailed = LogEvent(
  LogSubsystem.storage,
  'local_data_set_aside',
  LogOutcome.failed,
  category: LogCategory.storage,
);

const storageSecureStorageCacheObserved = LogEvent(
  LogSubsystem.storage,
  'secure_storage_cache',
  LogOutcome.observed,
  category: LogCategory.storage,
);
const storageSecureStorageCacheCleared = LogEvent(
  LogSubsystem.storage,
  'secure_storage_cache_clear',
  LogOutcome.observed,
  category: LogCategory.storage,
);

const storageSecureStorageReadStarted = LogEvent(
  LogSubsystem.storage,
  'secure_storage_read',
  LogOutcome.started,
  category: LogCategory.storage,
);

const storageSecureStorageReadOk = LogEvent(
  LogSubsystem.storage,
  'secure_storage_read',
  LogOutcome.ok,
  category: LogCategory.storage,
);

const storageSecureStorageReadFailed = LogEvent(
  LogSubsystem.storage,
  'secure_storage_read',
  LogOutcome.failed,
  category: LogCategory.storage,
);

const storageSecureStorageReadTimedOut = LogEvent(
  LogSubsystem.storage,
  'secure_storage_read',
  LogOutcome.timedOut,
  category: LogCategory.storage,
);

/// The Linux startup probe found the Secret Service absent or locked.
const storageKeyringProbeBlocked = LogEvent(
  LogSubsystem.storage,
  'keyring_probe',
  LogOutcome.blocked,
  category: LogCategory.storage,
);

/// The Linux startup probe got no Secret Service reply within its budget.
const storageKeyringProbeTimedOut = LogEvent(
  LogSubsystem.storage,
  'keyring_probe',
  LogOutcome.timedOut,
  category: LogCategory.storage,
);

/// The Linux startup probe failed for a reason other than absent or locked.
const storageKeyringProbeFailed = LogEvent(
  LogSubsystem.storage,
  'keyring_probe',
  LogOutcome.failed,
  category: LogCategory.storage,
);

/// The probe's read succeeded after its budget, so the blocked start went on.
const storageKeyringProbeLateAvailable = LogEvent(
  LogSubsystem.storage,
  'keyring_probe_late_available',
  LogOutcome.ok,
  category: LogCategory.storage,
);

const storageDatabaseJournalRecoveryStarted = LogEvent(
  LogSubsystem.storage,
  'database_journal_recovery',
  LogOutcome.started,
  category: LogCategory.storage,
);

const storageDatabaseJournalRecoveryOk = LogEvent(
  LogSubsystem.storage,
  'database_journal_recovery',
  LogOutcome.ok,
  category: LogCategory.storage,
);

const storageDatabaseJournalRecoveryFailed = LogEvent(
  LogSubsystem.storage,
  'database_journal_recovery',
  LogOutcome.failed,
  category: LogCategory.storage,
);

const storageDownloadStarted = LogEvent(
  LogSubsystem.storage,
  'download',
  LogOutcome.started,
  category: LogCategory.storage,
);

const storageDownloadOk = LogEvent(
  LogSubsystem.storage,
  'download',
  LogOutcome.ok,
  category: LogCategory.storage,
);

const storageDownloadFailed = LogEvent(
  LogSubsystem.storage,
  'download',
  LogOutcome.failed,
  category: LogCategory.storage,
);

const storageDownloadDegraded = LogEvent(
  LogSubsystem.storage,
  'download',
  LogOutcome.degraded,
  category: LogCategory.storage,
);

const storageDownloadTimedOut = LogEvent(
  LogSubsystem.storage,
  'download',
  LogOutcome.timedOut,
  category: LogCategory.storage,
);

const storageDownloadCancelled = LogEvent(
  LogSubsystem.storage,
  'download',
  LogOutcome.cancelled,
  category: LogCategory.storage,
);

const storageDownloadModeObserved = LogEvent(
  LogSubsystem.storage,
  'download_mode',
  LogOutcome.observed,
  category: LogCategory.storage,
);

const storageDownloadPreferenceStarted = LogEvent(
  LogSubsystem.storage,
  'download_preference',
  LogOutcome.started,
  category: LogCategory.storage,
);

const storageDownloadPreferenceOk = LogEvent(
  LogSubsystem.storage,
  'download_preference',
  LogOutcome.ok,
  category: LogCategory.storage,
);

const storageDownloadPreferenceFailed = LogEvent(
  LogSubsystem.storage,
  'download_preference',
  LogOutcome.failed,
  category: LogCategory.storage,
);

const storageFileJournalStarted = LogEvent(
  LogSubsystem.storage,
  'file_journal',
  LogOutcome.started,
  category: LogCategory.storage,
);
const storageFileJournalOk = LogEvent(
  LogSubsystem.storage,
  'file_journal',
  LogOutcome.ok,
  category: LogCategory.storage,
);
const storageFileJournalDegraded = LogEvent(
  LogSubsystem.storage,
  'file_journal',
  LogOutcome.degraded,
  category: LogCategory.storage,
);
const storageReadCursorRepairOk = LogEvent(
  LogSubsystem.storage,
  'read_cursor_repair',
  LogOutcome.ok,
  category: LogCategory.storage,
);

const storageEvents = <LogEvent>[
  storageFileJournalStarted,
  storageFileJournalOk,
  storageFileJournalDegraded,
  storageReadCursorRepairOk,

  storageSecureStorageCacheObserved,
  storageSecureStorageCacheCleared,
  storageSecureStorageReadStarted,
  storageSecureStorageReadOk,
  storageSecureStorageReadFailed,
  storageSecureStorageReadTimedOut,
  storageKeyringProbeBlocked,
  storageKeyringProbeTimedOut,
  storageKeyringProbeFailed,
  storageKeyringProbeLateAvailable,
  storageDatabaseJournalRecoveryStarted,
  storageDatabaseJournalRecoveryOk,
  storageDatabaseJournalRecoveryFailed,

  storageLocalDataSetAsideStarted,
  storageLocalDataSetAsideOk,
  storageLocalDataSetAsideFailed,
  storageDatabaseKeyPrepareStarted,
  storageDatabaseKeyPrepareOk,
  storageDatabaseKeyPrepareFailed,

  storageDatabaseKeyReadStarted,
  storageDatabaseKeyReadOk,
  storageDatabaseKeyReadFailed,
  storageDatabaseKeyDurabilityStarted,
  storageDatabaseKeyDurabilityOk,
  storageDatabaseKeyDurabilityFailed,

  storageAuthPersistenceDegraded,
  storageAuthPersistenceTimedOut,
  storagePrivateReadDegraded,
  storagePrivateReadTimedOut,
  storagePolicyMutationDegraded,
  storagePolicyMutationTimedOut,
  storageEngineLockDetachDegraded,
  storageOwnedFileLockErrnoDegraded,
  storageWorkspacePublicationDetachDegraded,

  storagePortableMetadataDecodeDegraded,
  storageHermesMediaDegraded,
  storageHermesMediaCancelObserved,
  storageSchemaMigrationStarted,
  storageSchemaMigrationProgress,
  storageSchemaMigrationOk,
  storageSchemaMigrationStepFailed,
  storageSchemaRepairDegraded,
  storageRestoreCandidateValidationFailed,
  storageThemeSettingsMigrationOk,
  storageAgentRunBackfillOk,
  storageDatabaseCloseDegraded,
  storageLocalDataPartitionOk,
  storageLocalDataPartitionSwitchStarted,
  storageLocalDataPartitionSwitchProgress,
  storageLocalDataPartitionSwitchFailed,
  storageAccountDeletionCutoverStarted,
  storageAccountDeletionCutoverProgress,
  storageAccountDeletionCutoverOk,
  storageAccountDeletionCutoverFailed,
  storageDatabaseReplacementStageDegraded,
  storageDatabaseReplacementDegraded,
  storageDatabaseReplacementFailed,
  storageSecureStorageRetryTrace,
  storageSecureStorageKeyCheckDegraded,
  storageBackupKeyCleanupDegraded,
  storageChatRetentionTrace,
  storageChatRetentionStarted,
  storageChatRetentionOk,
  storageChatRetentionFailed,
  storageChatRetentionCountFailed,
  storageDocxExtractionTrace,
  storageDocxExtractionDegraded,
  storageDocxExtractionFailed,
  storageFilePickerTrace,
  storageFilePickerDegraded,
  storageFileValidationBlocked,
  storageImageCompressionTrace,
  storageImageCompressionStarted,
  storageImageCompressionOk,
  storageImageCompressionDegraded,
  storageImageCompressionFailed,
  storageImageGalleryCleanupDegraded,
  storageLegacyGuestJournalDegraded,
  storageLegacyGuestImportOk,
  storageLegacyGuestImportMarkerDegraded,
  storageLegacyGuestSyncOk,
  storageLegacyGuestSyncFailed,
  storageLegacyGuestCheckpointDegraded,
  storageLegacyGuestAssetCleanupDegraded,
  storageDatabaseStartupOk,
  storageDatabaseInfoObserved,
  storageDatabaseInfoTrace,
  storageLocalDataClientObserved,
  storageStartupRetentionOk,
  storageStartupRetentionFailed,
  storageDiagnosticLogsClearOk,
  storageBackupKeyMaterialDecodeDegraded,
  storageBackupVerifierDecodeDegraded,
  storageExportTempCleanupDegraded,
  storageImageCompressionCleanupDegraded,
  storageLocalDataObserverCleanupDegraded,
  storageLocalDataPartitionRetryFailed,
  storageLogCleanupDegraded,
  storageTemporaryFileCleanupDegraded,
  storageSchemaMigrationObserved,
  storageLocalDataAdmissionCloseFailed,
  storageLocalDataAdmissionReopenBlocked,
  storageMcpServerRegistryDegraded,
  storageAppDataRootObserved,
  storageAttachmentPathBlocked,
  storageDownloadStarted,
  storageDownloadOk,
  storageDownloadFailed,
  storageDownloadDegraded,
  storageDownloadTimedOut,
  storageDownloadCancelled,
  storageDownloadModeObserved,
  storageDownloadPreferenceStarted,
  storageDownloadPreferenceOk,
  storageDownloadPreferenceFailed,
];
