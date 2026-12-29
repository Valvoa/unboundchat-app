// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const backupScheduleFailed = LogEvent(
  LogSubsystem.backup,
  'schedule_trigger',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupPickFileFailed = LogEvent(
  LogSubsystem.backup,
  'pick_backup_file',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupDeleteFailed = LogEvent(
  LogSubsystem.backup,
  'delete_backup',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupEncryptionProbeDegraded = LogEvent(
  LogSubsystem.backup,
  'encryption_probe',
  LogOutcome.degraded,
  category: LogCategory.backup,
);
const backupRemoteDisconnectFailed = LogEvent(
  LogSubsystem.backup,
  'remote_disconnect',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupEncryptionUpdateFailed = LogEvent(
  LogSubsystem.backup,
  'encryption_update',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupEncryptionUpdateAbandoned = LogEvent(
  LogSubsystem.backup,
  'encryption_update',
  LogOutcome.observed,
  category: LogCategory.backup,
);
const backupS3SnapshotLoadFailed = LogEvent(
  LogSubsystem.backup,
  's3_snapshot_load',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupNetworkShareSnapshotLoadFailed = LogEvent(
  LogSubsystem.backup,
  'network_share_snapshot_load',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupLocalListLoadFailed = LogEvent(
  LogSubsystem.backup,
  'local_list_load',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupGoogleDriveListLoadFailed = LogEvent(
  LogSubsystem.backup,
  'google_drive_list_load',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupS3ListLoadFailed = LogEvent(
  LogSubsystem.backup,
  's3_list_load',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupNetworkShareListLoadFailed = LogEvent(
  LogSubsystem.backup,
  'network_share_list_load',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupCreateFailed = LogEvent(
  LogSubsystem.backup,
  'create',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupRestoreFailed = LogEvent(
  LogSubsystem.backup,
  'restore',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupEncryptionResolutionFailed = LogEvent(
  LogSubsystem.backup,
  'encryption_resolution',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupGoogleDriveConnectionFailed = LogEvent(
  LogSubsystem.backup,
  'google_drive_connection',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupUploadReconciliationBlocked = LogEvent(
  LogSubsystem.backup,
  'upload_reconciliation',
  LogOutcome.blocked,
  category: LogCategory.backup,
);
const backupShareFailed = LogEvent(
  LogSubsystem.backup,
  'share',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupSaveCopyFailed = LogEvent(
  LogSubsystem.backup,
  'save_copy',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupS3ConfigFailed = LogEvent(
  LogSubsystem.backup,
  's3_config',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupNetworkShareConfigFailed = LogEvent(
  LogSubsystem.backup,
  'network_share_config',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupS3ConnectionTestFailed = LogEvent(
  LogSubsystem.backup,
  's3_connection_test',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupNetworkShareConnectionTestFailed = LogEvent(
  LogSubsystem.backup,
  'network_share_connection_test',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupRemoteDestinationRemovalFailed = LogEvent(
  LogSubsystem.backup,
  'remote_destination_removal',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupLastBackupFailed = LogEvent(
  LogSubsystem.backup,
  'last_backup',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupStatusLoadFailed = LogEvent(
  LogSubsystem.backup,
  'status_load',
  LogOutcome.failed,
  category: LogCategory.backup,
);

/// A WorkManager background-isolate task that failed, replayed from the
/// isolate's journal on the next scheduler start.
///
/// The isolate has no Flutter engine and no AppLogger, so failures there are
/// journaled to SharedPreferences and drained here. `occurredAtEpochMs`
/// preserves when it actually happened, since the event fires at drain time.
const backupIsolateTaskFailed = LogEvent(
  LogSubsystem.backup,
  'isolate_task',
  LogOutcome.failed,
  category: LogCategory.backup,
);

/// The isolate error journal could not be parsed and was cleared.
///
/// Deliberately reported rather than swallowed: losing the journal means
/// losing the only record that background failures occurred at all.
const backupIsolateErrorJournalDegraded = LogEvent(
  LogSubsystem.backup,
  'isolate_error_journal',
  LogOutcome.degraded,
  category: LogCategory.backup,
);
const backupEncryptionTrace = LogEvent(
  LogSubsystem.backup,
  'encryption',
  LogOutcome.trace,
  category: LogCategory.backup,
);
const backupEncryptionInputBlocked = LogEvent(
  LogSubsystem.backup,
  'encryption_input',
  LogOutcome.blocked,
  category: LogCategory.backup,
);
const backupArchiveTrace = LogEvent(
  LogSubsystem.backup,
  'archive',
  LogOutcome.trace,
  category: LogCategory.backup,
);
const backupScheduledSettingsDegraded = LogEvent(
  LogSubsystem.backup,
  'scheduled_settings',
  LogOutcome.degraded,
  category: LogCategory.backup,
);
const backupSchedulerLifecycleOk = LogEvent(
  LogSubsystem.backup,
  'scheduler_lifecycle',
  LogOutcome.ok,
  category: LogCategory.general,
);
const backupSchedulerLifecycleFailed = LogEvent(
  LogSubsystem.backup,
  'scheduler_lifecycle',
  LogOutcome.failed,
  category: LogCategory.general,
);
const backupSchedulerSettingsOk = LogEvent(
  LogSubsystem.backup,
  'scheduler_settings',
  LogOutcome.ok,
  category: LogCategory.general,
);
const backupSchedulerRegistrationStarted = LogEvent(
  LogSubsystem.backup,
  'scheduler_registration',
  LogOutcome.started,
  category: LogCategory.general,
);
const backupSchedulerRegistrationOk = LogEvent(
  LogSubsystem.backup,
  'scheduler_registration',
  LogOutcome.ok,
  category: LogCategory.general,
);
const backupSchedulerIdentityUnbound = LogEvent(
  LogSubsystem.backup,
  'scheduler_identity',
  LogOutcome.observed,
  category: LogCategory.general,
);
const backupPendingCheckObserved = LogEvent(
  LogSubsystem.backup,
  'pending_check',
  LogOutcome.observed,
  category: LogCategory.general,
);
const backupScheduledRunStarted = LogEvent(
  LogSubsystem.backup,
  'scheduled_run',
  LogOutcome.started,
  category: LogCategory.general,
);
const backupScheduledRunOk = LogEvent(
  LogSubsystem.backup,
  'scheduled_run',
  LogOutcome.ok,
  category: LogCategory.general,
);
const backupScheduledRunFailed = LogEvent(
  LogSubsystem.backup,
  'scheduled_run',
  LogOutcome.failed,
  category: LogCategory.general,
);
const backupScheduledResultDegraded = LogEvent(
  LogSubsystem.backup,
  'scheduled_result',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const backupStaleCompletionObserved = LogEvent(
  LogSubsystem.backup,
  'stale_completion',
  LogOutcome.observed,
  category: LogCategory.general,
);
const backupRetentionOk = LogEvent(
  LogSubsystem.backup,
  'retention',
  LogOutcome.ok,
  category: LogCategory.general,
);
const backupRetentionDegraded = LogEvent(
  LogSubsystem.backup,
  'retention',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const backupLastTimeMigrationOk = LogEvent(
  LogSubsystem.backup,
  'last_time_migration',
  LogOutcome.ok,
  category: LogCategory.general,
);
const backupScheduleDecisionTrace = LogEvent(
  LogSubsystem.backup,
  'schedule_decision',
  LogOutcome.trace,
  category: LogCategory.general,
);
const backupPendingFlagOk = LogEvent(
  LogSubsystem.backup,
  'pending_flag',
  LogOutcome.ok,
  category: LogCategory.general,
);
const backupCreateProgress = LogEvent(
  LogSubsystem.backup,
  'create',
  LogOutcome.progress,
  category: LogCategory.backup,
);
const backupCreateOk = LogEvent(
  LogSubsystem.backup,
  'create',
  LogOutcome.ok,
  category: LogCategory.backup,
);
const backupCreateCancelled = LogEvent(
  LogSubsystem.backup,
  'create',
  LogOutcome.cancelled,
  category: LogCategory.backup,
);
const backupCreateObserved = LogEvent(
  LogSubsystem.backup,
  'create',
  LogOutcome.observed,
  category: LogCategory.backup,
);
const backupSourceSkippedDegraded = LogEvent(
  LogSubsystem.backup,
  'source_skipped',
  LogOutcome.degraded,
  category: LogCategory.backup,
);
const backupAttachmentIntegrityDegraded = LogEvent(
  LogSubsystem.backup,
  'attachment_integrity',
  LogOutcome.degraded,
  category: LogCategory.backup,
);
const backupUploadProgress = LogEvent(
  LogSubsystem.backup,
  'upload',
  LogOutcome.progress,
  category: LogCategory.backup,
);
const backupUploadOk = LogEvent(
  LogSubsystem.backup,
  'upload',
  LogOutcome.ok,
  category: LogCategory.backup,
);
const backupUploadBlocked = LogEvent(
  LogSubsystem.backup,
  'upload',
  LogOutcome.blocked,
  category: LogCategory.backup,
);
const backupUploadFailed = LogEvent(
  LogSubsystem.backup,
  'upload',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupUploadCancelled = LogEvent(
  LogSubsystem.backup,
  'upload',
  LogOutcome.cancelled,
  category: LogCategory.backup,
);
const backupUploadOutcomeUnknownDegraded = LogEvent(
  LogSubsystem.backup,
  'upload_outcome_unknown',
  LogOutcome.degraded,
  category: LogCategory.backup,
);
const backupUploadReconciliationDegraded = LogEvent(
  LogSubsystem.backup,
  'upload_reconciliation',
  LogOutcome.degraded,
  category: LogCategory.backup,
);
const backupLocalCleanupDegraded = LogEvent(
  LogSubsystem.backup,
  'local_cleanup',
  LogOutcome.degraded,
  category: LogCategory.backup,
);
const backupRestoreProgress = LogEvent(
  LogSubsystem.backup,
  'restore',
  LogOutcome.progress,
  category: LogCategory.backup,
);
const backupRestoreOk = LogEvent(
  LogSubsystem.backup,
  'restore',
  LogOutcome.ok,
  category: LogCategory.backup,
);
const backupRestoreCancelled = LogEvent(
  LogSubsystem.backup,
  'restore',
  LogOutcome.cancelled,
  category: LogCategory.backup,
);
const backupRestoreCleanupDegraded = LogEvent(
  LogSubsystem.backup,
  'restore_cleanup',
  LogOutcome.degraded,
  category: LogCategory.backup,
);
const backupRestoreRollbackFailed = LogEvent(
  LogSubsystem.backup,
  'restore_rollback',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupEstimateDatabaseTrace = LogEvent(
  LogSubsystem.backup,
  'estimate_database',
  LogOutcome.trace,
  category: LogCategory.backup,
);
const backupDeviceInfoFailed = LogEvent(
  LogSubsystem.backup,
  'device_info',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupRestoreDatabaseDegraded = LogEvent(
  LogSubsystem.backup,
  'restore_database',
  LogOutcome.degraded,
  category: LogCategory.backup,
);
const backupRestoreSyncBlocked = LogEvent(
  LogSubsystem.backup,
  'restore_sync',
  LogOutcome.blocked,
  category: LogCategory.backup,
);
const backupRestoreSyncRollbackFailed = LogEvent(
  LogSubsystem.backup,
  'restore_sync_rollback',
  LogOutcome.failed,
  category: LogCategory.backup,
);
const backupProviderInitializeOk = LogEvent(
  LogSubsystem.backup,
  'provider_initialize',
  LogOutcome.ok,
  category: LogCategory.general,
);
const backupProviderInitializeFailed = LogEvent(
  LogSubsystem.backup,
  'provider_initialize',
  LogOutcome.failed,
  category: LogCategory.general,
);
const backupProviderAuthBlocked = LogEvent(
  LogSubsystem.backup,
  'provider_auth',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const backupProviderAuthFailed = LogEvent(
  LogSubsystem.backup,
  'provider_auth',
  LogOutcome.failed,
  category: LogCategory.general,
);
const backupProviderSignInStarted = LogEvent(
  LogSubsystem.backup,
  'provider_sign_in',
  LogOutcome.started,
  category: LogCategory.general,
);
const backupProviderSignInProgress = LogEvent(
  LogSubsystem.backup,
  'provider_sign_in',
  LogOutcome.progress,
  category: LogCategory.general,
);
const backupProviderSignInBlocked = LogEvent(
  LogSubsystem.backup,
  'provider_sign_in',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const backupProviderSignInOk = LogEvent(
  LogSubsystem.backup,
  'provider_sign_in',
  LogOutcome.ok,
  category: LogCategory.general,
);
const backupProviderSignInCancelled = LogEvent(
  LogSubsystem.backup,
  'provider_sign_in',
  LogOutcome.cancelled,
  category: LogCategory.general,
);
const backupProviderSignInFailed = LogEvent(
  LogSubsystem.backup,
  'provider_sign_in',
  LogOutcome.failed,
  category: LogCategory.general,
);
const backupProviderSignInOutcomeUnknownDegraded = LogEvent(
  LogSubsystem.backup,
  'provider_sign_in_outcome_unknown',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const backupProviderSignOutOk = LogEvent(
  LogSubsystem.backup,
  'provider_sign_out',
  LogOutcome.ok,
  category: LogCategory.general,
);
const backupProviderSignOutFailed = LogEvent(
  LogSubsystem.backup,
  'provider_sign_out',
  LogOutcome.failed,
  category: LogCategory.general,
);
const backupProviderSignOutOutcomeUnknownDegraded = LogEvent(
  LogSubsystem.backup,
  'provider_sign_out_outcome_unknown',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const backupProviderAuthStateObserved = LogEvent(
  LogSubsystem.backup,
  'provider_auth_state',
  LogOutcome.observed,
  category: LogCategory.general,
);
const backupProviderAuthorizationFailed = LogEvent(
  LogSubsystem.backup,
  'provider_authorization',
  LogOutcome.failed,
  category: LogCategory.general,
);
const backupProviderCacheDegraded = LogEvent(
  LogSubsystem.backup,
  'provider_cache',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const backupProviderQuotaFailed = LogEvent(
  LogSubsystem.backup,
  'provider_quota',
  LogOutcome.failed,
  category: LogCategory.general,
);
const backupProviderQuotaOutcomeUnknownDegraded = LogEvent(
  LogSubsystem.backup,
  'provider_quota_outcome_unknown',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const backupProviderUploadOk = LogEvent(
  LogSubsystem.backup,
  'provider_upload',
  LogOutcome.ok,
  category: LogCategory.general,
);
const backupProviderUploadOutcomeUnknownDegraded = LogEvent(
  LogSubsystem.backup,
  'provider_upload_outcome_unknown',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const backupProviderListOutcomeUnknownDegraded = LogEvent(
  LogSubsystem.backup,
  'provider_list_outcome_unknown',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const backupProviderDownloadFailed = LogEvent(
  LogSubsystem.backup,
  'provider_download',
  LogOutcome.failed,
  category: LogCategory.general,
);
const backupProviderDownloadOutcomeUnknownDegraded = LogEvent(
  LogSubsystem.backup,
  'provider_download_outcome_unknown',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const backupProviderDeleteOk = LogEvent(
  LogSubsystem.backup,
  'provider_delete',
  LogOutcome.ok,
  category: LogCategory.general,
);
const backupProviderDeleteFailed = LogEvent(
  LogSubsystem.backup,
  'provider_delete',
  LogOutcome.failed,
  category: LogCategory.general,
);
const backupProviderDeleteOutcomeUnknownDegraded = LogEvent(
  LogSubsystem.backup,
  'provider_delete_outcome_unknown',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const backupProviderApiStarted = LogEvent(
  LogSubsystem.backup,
  'provider_api',
  LogOutcome.started,
  category: LogCategory.general,
);
const backupProviderApiObserved = LogEvent(
  LogSubsystem.backup,
  'provider_api',
  LogOutcome.observed,
  category: LogCategory.general,
);
const backupProviderApiOk = LogEvent(
  LogSubsystem.backup,
  'provider_api',
  LogOutcome.ok,
  category: LogCategory.general,
);
const backupProviderApiBlocked = LogEvent(
  LogSubsystem.backup,
  'provider_api',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const backupProviderApiFailed = LogEvent(
  LogSubsystem.backup,
  'provider_api',
  LogOutcome.failed,
  category: LogCategory.general,
);
const backupProviderFolderOk = LogEvent(
  LogSubsystem.backup,
  'provider_folder',
  LogOutcome.ok,
  category: LogCategory.general,
);
const backupProviderRetentionOk = LogEvent(
  LogSubsystem.backup,
  'provider_retention',
  LogOutcome.ok,
  category: LogCategory.general,
);
const backupProviderRetentionFailed = LogEvent(
  LogSubsystem.backup,
  'provider_retention',
  LogOutcome.failed,
  category: LogCategory.general,
);
const backupProviderTokenRefreshStarted = LogEvent(
  LogSubsystem.backup,
  'provider_token_refresh',
  LogOutcome.started,
  category: LogCategory.general,
);
const backupProviderTokenRefreshOk = LogEvent(
  LogSubsystem.backup,
  'provider_token_refresh',
  LogOutcome.ok,
  category: LogCategory.general,
);
const backupProviderTokenRefreshDegraded = LogEvent(
  LogSubsystem.backup,
  'provider_token_refresh',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const backupProviderTokenRefreshFailed = LogEvent(
  LogSubsystem.backup,
  'provider_token_refresh',
  LogOutcome.failed,
  category: LogCategory.general,
);
const backupProviderConfigDegraded = LogEvent(
  LogSubsystem.backup,
  'provider_config',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const backupPendingEncryptionObserved = LogEvent(
  LogSubsystem.backup,
  'pending_encryption',
  LogOutcome.observed,
  category: LogCategory.general,
);
const backupScheduledFileStatTrace = LogEvent(
  LogSubsystem.backup,
  'scheduled_file_stat',
  LogOutcome.trace,
  category: LogCategory.general,
);

/// Persisted last-backup info could not be decoded.
const backupLastBackupInfoLoadDegraded = LogEvent(
  LogSubsystem.backup,
  'last_backup_info_load',
  LogOutcome.degraded,
  category: LogCategory.backup,
);

/// Scanning local backup files for the last-backup display failed.
const backupLastBackupLocalScanDegraded = LogEvent(
  LogSubsystem.backup,
  'last_backup_local_scan',
  LogOutcome.degraded,
  category: LogCategory.backup,
);

const backupAsyncOperationDegraded = LogEvent(
  LogSubsystem.backup,
  'async_operation',
  LogOutcome.degraded,
  category: LogCategory.backup,
);
const backupAsyncOperationTimedOut = LogEvent(
  LogSubsystem.backup,
  'async_operation',
  LogOutcome.timedOut,
  category: LogCategory.backup,
);

/// Every event declared in this library, in declaration order.
const backupEvents = <LogEvent>[
  backupAsyncOperationDegraded,
  backupAsyncOperationTimedOut,
  backupScheduleFailed,
  backupPickFileFailed,
  backupDeleteFailed,
  backupEncryptionProbeDegraded,
  backupRemoteDisconnectFailed,
  backupEncryptionUpdateFailed,
  backupEncryptionUpdateAbandoned,
  backupS3SnapshotLoadFailed,
  backupNetworkShareSnapshotLoadFailed,
  backupLocalListLoadFailed,
  backupGoogleDriveListLoadFailed,
  backupS3ListLoadFailed,
  backupNetworkShareListLoadFailed,
  backupCreateFailed,
  backupRestoreFailed,
  backupEncryptionResolutionFailed,
  backupGoogleDriveConnectionFailed,
  backupUploadReconciliationBlocked,
  backupShareFailed,
  backupSaveCopyFailed,
  backupS3ConfigFailed,
  backupNetworkShareConfigFailed,
  backupS3ConnectionTestFailed,
  backupNetworkShareConnectionTestFailed,
  backupRemoteDestinationRemovalFailed,
  backupLastBackupFailed,
  backupStatusLoadFailed,
  backupIsolateTaskFailed,
  backupIsolateErrorJournalDegraded,
  backupEncryptionTrace,
  backupEncryptionInputBlocked,
  backupArchiveTrace,
  backupScheduledSettingsDegraded,
  backupSchedulerLifecycleOk,
  backupSchedulerLifecycleFailed,
  backupSchedulerSettingsOk,
  backupSchedulerRegistrationStarted,
  backupSchedulerRegistrationOk,
  backupSchedulerIdentityUnbound,
  backupPendingCheckObserved,
  backupScheduledRunStarted,
  backupScheduledRunOk,
  backupScheduledRunFailed,
  backupScheduledResultDegraded,
  backupStaleCompletionObserved,
  backupRetentionOk,
  backupRetentionDegraded,
  backupLastTimeMigrationOk,
  backupScheduleDecisionTrace,
  backupPendingFlagOk,
  backupCreateProgress,
  backupCreateOk,
  backupCreateCancelled,
  backupCreateObserved,
  backupAttachmentIntegrityDegraded,
  backupSourceSkippedDegraded,
  backupUploadProgress,
  backupUploadOk,
  backupUploadBlocked,
  backupUploadFailed,
  backupUploadCancelled,
  backupUploadOutcomeUnknownDegraded,
  backupUploadReconciliationDegraded,
  backupLocalCleanupDegraded,
  backupRestoreProgress,
  backupRestoreOk,
  backupRestoreCancelled,
  backupRestoreCleanupDegraded,
  backupRestoreRollbackFailed,
  backupEstimateDatabaseTrace,
  backupDeviceInfoFailed,
  backupRestoreDatabaseDegraded,
  backupRestoreSyncBlocked,
  backupRestoreSyncRollbackFailed,
  backupProviderInitializeOk,
  backupProviderInitializeFailed,
  backupProviderAuthBlocked,
  backupProviderAuthFailed,
  backupProviderSignInStarted,
  backupProviderSignInProgress,
  backupProviderSignInBlocked,
  backupProviderSignInOk,
  backupProviderSignInCancelled,
  backupProviderSignInFailed,
  backupProviderSignInOutcomeUnknownDegraded,
  backupProviderSignOutOk,
  backupProviderSignOutFailed,
  backupProviderSignOutOutcomeUnknownDegraded,
  backupProviderAuthStateObserved,
  backupProviderAuthorizationFailed,
  backupProviderCacheDegraded,
  backupProviderQuotaFailed,
  backupProviderQuotaOutcomeUnknownDegraded,
  backupProviderUploadOk,
  backupProviderUploadOutcomeUnknownDegraded,
  backupProviderListOutcomeUnknownDegraded,
  backupProviderDownloadFailed,
  backupProviderDownloadOutcomeUnknownDegraded,
  backupProviderDeleteOk,
  backupProviderDeleteFailed,
  backupProviderDeleteOutcomeUnknownDegraded,
  backupProviderApiStarted,
  backupProviderApiObserved,
  backupProviderApiOk,
  backupProviderApiBlocked,
  backupProviderApiFailed,
  backupProviderFolderOk,
  backupProviderRetentionOk,
  backupProviderRetentionFailed,
  backupProviderTokenRefreshStarted,
  backupProviderTokenRefreshOk,
  backupProviderTokenRefreshDegraded,
  backupProviderTokenRefreshFailed,
  backupProviderConfigDegraded,
  backupPendingEncryptionObserved,
  backupScheduledFileStatTrace,
  backupLastBackupInfoLoadDegraded,
  backupLastBackupLocalScanDegraded,
];
