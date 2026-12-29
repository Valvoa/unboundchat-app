// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

export 'sync_root_events.dart';

const syncAuthenticationDegraded = LogEvent(
  LogSubsystem.sync,
  'authentication',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncCloudAccountTimedOut = LogEvent(
  LogSubsystem.sync,
  'cloud_account',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);
const syncPushTimedOut = LogEvent(
  LogSubsystem.sync,
  'push',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);
const syncPullTimedOut = LogEvent(
  LogSubsystem.sync,
  'pull',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);
const syncCycleTimedOut = LogEvent(
  LogSubsystem.sync,
  'cycle',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);
const syncEngineActivityDegraded = LogEvent(
  LogSubsystem.sync,
  'engine_activity',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncRemoteWipeFailed = LogEvent(
  LogSubsystem.sync,
  'remote_wipe',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncRemoteWipeTimedOut = LogEvent(
  LogSubsystem.sync,
  'remote_wipe',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);
const syncConflictsLoadDegraded = LogEvent(
  LogSubsystem.sync,
  'conflicts_load',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncConflictResolveFailed = LogEvent(
  LogSubsystem.sync,
  'conflict_resolve',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncConflictResolveAllFailed = LogEvent(
  LogSubsystem.sync,
  'conflict_resolve_all',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncConflictCountLoadFailed = LogEvent(
  LogSubsystem.sync,
  'conflict_count_load',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncIndicatorStatusLoadFailed = LogEvent(
  LogSubsystem.sync,
  'indicator_status_load',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncIndicatorStatusReportedObserved = LogEvent(
  LogSubsystem.sync,
  'indicator_status_reported',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncHeaderStatusLoadFailed = LogEvent(
  LogSubsystem.sync,
  'header_status_load',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncHeaderOfflineStatusReportedObserved = LogEvent(
  LogSubsystem.sync,
  'header_offline_status',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncHeaderStatusReportedObserved = LogEvent(
  LogSubsystem.sync,
  'header_status_reported',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncPassphraseIdentityInitializationFailed = LogEvent(
  LogSubsystem.sync,
  'passphrase_identity_initialization',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncPassphraseAuthenticationFailed = LogEvent(
  LogSubsystem.sync,
  'passphrase_authentication',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncPassphraseSetupFailed = LogEvent(
  LogSubsystem.sync,
  'passphrase_setup',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncManualCycleFailed = LogEvent(
  LogSubsystem.sync,
  'manual_cycle',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncAttachmentDeleteFailed = LogEvent(
  LogSubsystem.sync,
  'attachment_delete',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncCloudWipeFailed = LogEvent(
  LogSubsystem.sync,
  'cloud_wipe',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncSidebarStatusReportedObserved = LogEvent(
  LogSubsystem.sync,
  'sidebar_status_reported',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncFooterStatusReportedObserved = LogEvent(
  LogSubsystem.sync,
  'footer_status_reported',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncAttachmentDownloadDegraded = LogEvent(
  LogSubsystem.sync,
  'attachment_download',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncAttachmentDownloadTimedOut = LogEvent(
  LogSubsystem.sync,
  'attachment_download',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);

const syncAttachmentSyncStarted = LogEvent(
  LogSubsystem.sync,
  'attachment_sync',
  LogOutcome.started,
  category: LogCategory.sync,
);
const syncAttachmentSyncOk = LogEvent(
  LogSubsystem.sync,
  'attachment_sync',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncAttachmentSyncFailed = LogEvent(
  LogSubsystem.sync,
  'attachment_sync',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncAttachmentSyncObserved = LogEvent(
  LogSubsystem.sync,
  'attachment_sync',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncGenerationCloudWinsObserved = LogEvent(
  LogSubsystem.sync,
  'generation_cloud_wins',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncAttachmentSettingObserved = LogEvent(
  LogSubsystem.sync,
  'attachment_setting',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncAttachmentCycleStarted = LogEvent(
  LogSubsystem.sync,
  'attachment_cycle',
  LogOutcome.started,
  category: LogCategory.sync,
);
const syncAttachmentCycleOk = LogEvent(
  LogSubsystem.sync,
  'attachment_cycle',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncAttachmentCycleDegraded = LogEvent(
  LogSubsystem.sync,
  'attachment_cycle',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncAttachmentCycleBlocked = LogEvent(
  LogSubsystem.sync,
  'attachment_cycle',
  LogOutcome.blocked,
  category: LogCategory.sync,
);
const syncAttachmentCycleTrace = LogEvent(
  LogSubsystem.sync,
  'attachment_cycle',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncAttachmentOrphanRetryObserved = LogEvent(
  LogSubsystem.sync,
  'attachment_orphan_retry',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncAttachmentOrphanCleanupTrace = LogEvent(
  LogSubsystem.sync,
  'attachment_orphan_cleanup',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncAttachmentOrphanCleanupDegraded = LogEvent(
  LogSubsystem.sync,
  'attachment_orphan_cleanup',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncAttachmentOrphanCleanupOk = LogEvent(
  LogSubsystem.sync,
  'attachment_orphan_cleanup',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncAttachmentParentLookupTrace = LogEvent(
  LogSubsystem.sync,
  'attachment_parent_lookup',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncAttachmentParentLookupObserved = LogEvent(
  LogSubsystem.sync,
  'attachment_parent_lookup',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncAttachmentParentLookupDegraded = LogEvent(
  LogSubsystem.sync,
  'attachment_parent_lookup',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncAttachmentParentBatchTrace = LogEvent(
  LogSubsystem.sync,
  'attachment_parent_batch',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncAttachmentParentBatchObserved = LogEvent(
  LogSubsystem.sync,
  'attachment_parent_batch',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncAttachmentParentBatchDegraded = LogEvent(
  LogSubsystem.sync,
  'attachment_parent_batch',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncAttachmentParentBatchFailed = LogEvent(
  LogSubsystem.sync,
  'attachment_parent_batch',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncCursorReadTrace = LogEvent(
  LogSubsystem.sync,
  'cursor_read',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncCursorReadDegraded = LogEvent(
  LogSubsystem.sync,
  'cursor_read',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncCursorReadFailed = LogEvent(
  LogSubsystem.sync,
  'cursor_read',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncCursorAdvanceTrace = LogEvent(
  LogSubsystem.sync,
  'cursor_advance',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncCursorAdvanceBlocked = LogEvent(
  LogSubsystem.sync,
  'cursor_advance',
  LogOutcome.blocked,
  category: LogCategory.sync,
);
const syncCursorProtocolTrace = LogEvent(
  LogSubsystem.sync,
  'cursor_protocol',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncRemoteCountTimedOut = LogEvent(
  LogSubsystem.sync,
  'remote_count',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);
const syncRemoteCountDegraded = LogEvent(
  LogSubsystem.sync,
  'remote_count',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncMetadataReconcileTrace = LogEvent(
  LogSubsystem.sync,
  'metadata_reconcile',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncMetadataReconcileDegraded = LogEvent(
  LogSubsystem.sync,
  'metadata_reconcile',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncPullTrace = LogEvent(
  LogSubsystem.sync,
  'pull',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncPullDegraded = LogEvent(
  LogSubsystem.sync,
  'pull',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncPullFailed = LogEvent(
  LogSubsystem.sync,
  'pull',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncPullBlocked = LogEvent(
  LogSubsystem.sync,
  'pull',
  LogOutcome.blocked,
  category: LogCategory.sync,
);
const syncEntityPullTrace = LogEvent(
  LogSubsystem.sync,
  'entity_pull',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncEntityPullFailed = LogEvent(
  LogSubsystem.sync,
  'entity_pull',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncEntityPullDegraded = LogEvent(
  LogSubsystem.sync,
  'entity_pull',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncEntityApplyTrace = LogEvent(
  LogSubsystem.sync,
  'entity_apply',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncEntityApplyObserved = LogEvent(
  LogSubsystem.sync,
  'entity_apply',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncRowDecryptionDegraded = LogEvent(
  LogSubsystem.sync,
  'row_decryption',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncParentResolutionTrace = LogEvent(
  LogSubsystem.sync,
  'parent_resolution',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncParentResolutionDegraded = LogEvent(
  LogSubsystem.sync,
  'parent_resolution',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncConflictCopyTrace = LogEvent(
  LogSubsystem.sync,
  'conflict_copy',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncLocalOrphanCleanupDegraded = LogEvent(
  LogSubsystem.sync,
  'local_orphan_cleanup',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncLocalOrphanCleanupFailed = LogEvent(
  LogSubsystem.sync,
  'local_orphan_cleanup',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncPushTrace = LogEvent(
  LogSubsystem.sync,
  'push',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncPushObserved = LogEvent(
  LogSubsystem.sync,
  'push',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncPushFailed = LogEvent(
  LogSubsystem.sync,
  'push',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncPushBlocked = LogEvent(
  LogSubsystem.sync,
  'push',
  LogOutcome.blocked,
  category: LogCategory.sync,
);
const syncWriteDenialRemapped = LogEvent(
  LogSubsystem.sync,
  'write_denial_remap',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncPushBatchStarted = LogEvent(
  LogSubsystem.sync,
  'push_batch',
  LogOutcome.started,
  category: LogCategory.sync,
);
const syncPushBatchOk = LogEvent(
  LogSubsystem.sync,
  'push_batch',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncPushBatchDegraded = LogEvent(
  LogSubsystem.sync,
  'push_batch',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncPushBatchBlocked = LogEvent(
  LogSubsystem.sync,
  'push_batch',
  LogOutcome.blocked,
  category: LogCategory.sync,
);
const syncPushItemTrace = LogEvent(
  LogSubsystem.sync,
  'push_item',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncPushItemObserved = LogEvent(
  LogSubsystem.sync,
  'push_item',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncPushItemDegraded = LogEvent(
  LogSubsystem.sync,
  'push_item',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncPushItemBlocked = LogEvent(
  LogSubsystem.sync,
  'push_item',
  LogOutcome.blocked,
  category: LogCategory.sync,
);
const syncServerAckDegraded = LogEvent(
  LogSubsystem.sync,
  'server_ack',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncSyncIdRecoveryObserved = LogEvent(
  LogSubsystem.sync,
  'sync_id_recovery',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncSyncIdRecoveryFailed = LogEvent(
  LogSubsystem.sync,
  'sync_id_recovery',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncTombstonePurgeTrace = LogEvent(
  LogSubsystem.sync,
  'tombstone_purge',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncTombstonePurgeOk = LogEvent(
  LogSubsystem.sync,
  'tombstone_purge',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncReadStatusTrace = LogEvent(
  LogSubsystem.sync,
  'read_status',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncReadStatusDegraded = LogEvent(
  LogSubsystem.sync,
  'read_status',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncRealtimeSubscribeTrace = LogEvent(
  LogSubsystem.sync,
  'realtime_subscribe',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncRealtimeSubscribeObserved = LogEvent(
  LogSubsystem.sync,
  'realtime_subscribe',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncRealtimeSubscribeDegraded = LogEvent(
  LogSubsystem.sync,
  'realtime_subscribe',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncRealtimeSubscribeFailed = LogEvent(
  LogSubsystem.sync,
  'realtime_subscribe',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncRealtimeSubscribeBlocked = LogEvent(
  LogSubsystem.sync,
  'realtime_subscribe',
  LogOutcome.blocked,
  category: LogCategory.sync,
);
const syncRealtimeSubscribeTimedOut = LogEvent(
  LogSubsystem.sync,
  'realtime_subscribe',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);
const syncRealtimeChannelTrace = LogEvent(
  LogSubsystem.sync,
  'realtime_channel',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncRealtimeChannelDegraded = LogEvent(
  LogSubsystem.sync,
  'realtime_channel',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncRealtimeAuthRefreshObserved = LogEvent(
  LogSubsystem.sync,
  'realtime_auth_refresh',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncRealtimeAuthRefreshDegraded = LogEvent(
  LogSubsystem.sync,
  'realtime_auth_refresh',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncRealtimeAuthRefreshFailed = LogEvent(
  LogSubsystem.sync,
  'realtime_auth_refresh',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncRealtimeUpdateTrace = LogEvent(
  LogSubsystem.sync,
  'realtime_update',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncRealtimeUpdateDegraded = LogEvent(
  LogSubsystem.sync,
  'realtime_update',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncRealtimeUpdateBlocked = LogEvent(
  LogSubsystem.sync,
  'realtime_update',
  LogOutcome.blocked,
  category: LogCategory.sync,
);
const syncRealtimeAccountWipeDegraded = LogEvent(
  LogSubsystem.sync,
  'realtime_account_wipe',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncRealtimeAccountWipeFailed = LogEvent(
  LogSubsystem.sync,
  'realtime_account_wipe',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncRealtimeUnsubscribeOk = LogEvent(
  LogSubsystem.sync,
  'realtime_unsubscribe',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncRealtimeUnsubscribeDegraded = LogEvent(
  LogSubsystem.sync,
  'realtime_unsubscribe',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncRealtimeReconnectObserved = LogEvent(
  LogSubsystem.sync,
  'realtime_reconnect',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncRealtimeReconnectDegraded = LogEvent(
  LogSubsystem.sync,
  'realtime_reconnect',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncVersionTrace = LogEvent(
  LogSubsystem.sync,
  'version',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncVersionDegraded = LogEvent(
  LogSubsystem.sync,
  'version',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncVersionFailed = LogEvent(
  LogSubsystem.sync,
  'version',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncVersionTimedOut = LogEvent(
  LogSubsystem.sync,
  'version',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);
const syncVersionObserved = LogEvent(
  LogSubsystem.sync,
  'version',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncProgressInitObserved = LogEvent(
  LogSubsystem.sync,
  'progress_init',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncProgressGuardDegraded = LogEvent(
  LogSubsystem.sync,
  'progress_guard',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncProgressTrace = LogEvent(
  LogSubsystem.sync,
  'progress',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncPendingQueueObserved = LogEvent(
  LogSubsystem.sync,
  'pending_queue',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncCycleOk = LogEvent(
  LogSubsystem.sync,
  'cycle',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncCycleDegraded = LogEvent(
  LogSubsystem.sync,
  'cycle',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncCycleBlocked = LogEvent(
  LogSubsystem.sync,
  'cycle',
  LogOutcome.blocked,
  category: LogCategory.sync,
);
const syncCycleFailed = LogEvent(
  LogSubsystem.sync,
  'cycle',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncPostSyncCallbackDegraded = LogEvent(
  LogSubsystem.sync,
  'post_sync_callback',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncWorkspaceLabelTrace = LogEvent(
  LogSubsystem.sync,
  'workspace_label',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncCycleAuditObserved = LogEvent(
  LogSubsystem.sync,
  'cycle_audit',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncOrphanHealProgress = LogEvent(
  LogSubsystem.sync,
  'orphan_heal',
  LogOutcome.progress,
  category: LogCategory.sync,
);
const syncOrphanHealOk = LogEvent(
  LogSubsystem.sync,
  'orphan_heal',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncProfileLastSyncTrace = LogEvent(
  LogSubsystem.sync,
  'profile_last_sync',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncProfileLastSyncDegraded = LogEvent(
  LogSubsystem.sync,
  'profile_last_sync',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncAuthInitializationOk = LogEvent(
  LogSubsystem.sync,
  'auth_initialization',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncAuthInitializationFailed = LogEvent(
  LogSubsystem.sync,
  'auth_initialization',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncAuthTokenRefreshOk = LogEvent(
  LogSubsystem.sync,
  'auth_token_refresh',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncAuthTokenRefreshDegraded = LogEvent(
  LogSubsystem.sync,
  'auth_token_refresh',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncAuthSessionBlocked = LogEvent(
  LogSubsystem.sync,
  'auth_session',
  LogOutcome.blocked,
  category: LogCategory.sync,
);
const syncAuthSessionOk = LogEvent(
  LogSubsystem.sync,
  'auth_session',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncAuthSessionFailed = LogEvent(
  LogSubsystem.sync,
  'auth_session',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncAuthenticationTrace = LogEvent(
  LogSubsystem.sync,
  'authentication',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncAuthenticationStarted = LogEvent(
  LogSubsystem.sync,
  'authentication',
  LogOutcome.started,
  category: LogCategory.sync,
);
const syncAuthenticationOk = LogEvent(
  LogSubsystem.sync,
  'authentication',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncAuthenticationBlocked = LogEvent(
  LogSubsystem.sync,
  'authentication',
  LogOutcome.blocked,
  category: LogCategory.sync,
);
const syncAuthenticationTimedOut = LogEvent(
  LogSubsystem.sync,
  'authentication',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);
const syncAuthenticationCancelled = LogEvent(
  LogSubsystem.sync,
  'authentication',
  LogOutcome.cancelled,
  category: LogCategory.sync,
);
const syncAuthenticationFailed = LogEvent(
  LogSubsystem.sync,
  'authentication',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncEncryptionIdentityTrace = LogEvent(
  LogSubsystem.sync,
  'encryption_identity',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncEncryptionIdentityOk = LogEvent(
  LogSubsystem.sync,
  'encryption_identity',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncEncryptionIdentityDegraded = LogEvent(
  LogSubsystem.sync,
  'encryption_identity',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncEncryptionIdentityBlocked = LogEvent(
  LogSubsystem.sync,
  'encryption_identity',
  LogOutcome.blocked,
  category: LogCategory.sync,
);
const syncEncryptionIdentityFailed = LogEvent(
  LogSubsystem.sync,
  'encryption_identity',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncAccountDeleteTrace = LogEvent(
  LogSubsystem.sync,
  'account_delete',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncAccountDeleteStarted = LogEvent(
  LogSubsystem.sync,
  'account_delete',
  LogOutcome.started,
  category: LogCategory.sync,
);
const syncAccountDeleteProgress = LogEvent(
  LogSubsystem.sync,
  'account_delete',
  LogOutcome.progress,
  category: LogCategory.sync,
);
const syncAccountDeleteOk = LogEvent(
  LogSubsystem.sync,
  'account_delete',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncAccountDeleteFailed = LogEvent(
  LogSubsystem.sync,
  'account_delete',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncRemoteBlobCleanupOk = LogEvent(
  LogSubsystem.sync,
  'remote_blob_cleanup',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncRemoteBlobCleanupDegraded = LogEvent(
  LogSubsystem.sync,
  'remote_blob_cleanup',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncStateValidationFailed = LogEvent(
  LogSubsystem.sync,
  'state_validation',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncSyncSettingTrace = LogEvent(
  LogSubsystem.sync,
  'sync_setting',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncSyncSettingObserved = LogEvent(
  LogSubsystem.sync,
  'sync_setting',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncPasswordResetFailed = LogEvent(
  LogSubsystem.sync,
  'password_reset',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncRemoteWipeStarted = LogEvent(
  LogSubsystem.sync,
  'remote_wipe',
  LogOutcome.started,
  category: LogCategory.sync,
);
const syncRemoteWipeOk = LogEvent(
  LogSubsystem.sync,
  'remote_wipe',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncRemoteWipeBlocked = LogEvent(
  LogSubsystem.sync,
  'remote_wipe',
  LogOutcome.blocked,
  category: LogCategory.sync,
);
const syncCloudAccountStarted = LogEvent(
  LogSubsystem.sync,
  'cloud_account',
  LogOutcome.started,
  category: LogCategory.sync,
);
const syncCloudAccountTrace = LogEvent(
  LogSubsystem.sync,
  'cloud_account',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncCloudAccountBlocked = LogEvent(
  LogSubsystem.sync,
  'cloud_account',
  LogOutcome.blocked,
  category: LogCategory.sync,
);
const syncCloudAccountOk = LogEvent(
  LogSubsystem.sync,
  'cloud_account',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncCloudAccountDegraded = LogEvent(
  LogSubsystem.sync,
  'cloud_account',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncCloudAccountObserved = LogEvent(
  LogSubsystem.sync,
  'cloud_account',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncCloudAccountFailed = LogEvent(
  LogSubsystem.sync,
  'cloud_account',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncCiphertextMigrationDegraded = LogEvent(
  LogSubsystem.sync,
  'ciphertext_migration',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncDecryptionAttemptObserved = LogEvent(
  LogSubsystem.sync,
  'decryption_attempt',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncDecryptionAttemptOk = LogEvent(
  LogSubsystem.sync,
  'decryption_attempt',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncDecryptionAttemptDegraded = LogEvent(
  LogSubsystem.sync,
  'decryption_attempt',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncDecryptionAttemptFailed = LogEvent(
  LogSubsystem.sync,
  'decryption_attempt',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncSchedulerStarted = LogEvent(
  LogSubsystem.sync,
  'scheduler',
  LogOutcome.started,
  category: LogCategory.sync,
);
const syncSchedulerOk = LogEvent(
  LogSubsystem.sync,
  'scheduler',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncGeneratedImageMigrationTrace = LogEvent(
  LogSubsystem.sync,
  'generated_image_migration',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncGeneratedImageMigrationDegraded = LogEvent(
  LogSubsystem.sync,
  'generated_image_migration',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncAttachmentSettingTrace = LogEvent(
  LogSubsystem.sync,
  'attachment_setting',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncAttachmentSettingDegraded = LogEvent(
  LogSubsystem.sync,
  'attachment_setting',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncBackgroundScheduleObserved = LogEvent(
  LogSubsystem.sync,
  'background_schedule',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncBackgroundScheduleFailed = LogEvent(
  LogSubsystem.sync,
  'background_schedule',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncSchedulerConnectivityObserved = LogEvent(
  LogSubsystem.sync,
  'scheduler_connectivity',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncScheduleDecisionTrace = LogEvent(
  LogSubsystem.sync,
  'schedule_decision',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncConflictBreakerDegraded = LogEvent(
  LogSubsystem.sync,
  'conflict_breaker',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncConflictBreakerTrace = LogEvent(
  LogSubsystem.sync,
  'conflict_breaker',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncCycleStarted = LogEvent(
  LogSubsystem.sync,
  'cycle',
  LogOutcome.started,
  category: LogCategory.sync,
);
const syncCycleTrace = LogEvent(
  LogSubsystem.sync,
  'cycle',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncScheduleSettingsObserved = LogEvent(
  LogSubsystem.sync,
  'schedule_settings',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncPullStarted = LogEvent(
  LogSubsystem.sync,
  'pull',
  LogOutcome.started,
  category: LogCategory.sync,
);
const syncPullOk = LogEvent(
  LogSubsystem.sync,
  'pull',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncPullObserved = LogEvent(
  LogSubsystem.sync,
  'pull',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncPushOk = LogEvent(
  LogSubsystem.sync,
  'push',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncPushDegraded = LogEvent(
  LogSubsystem.sync,
  'push',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
const syncCycleAuditTrace = LogEvent(
  LogSubsystem.sync,
  'cycle_audit',
  LogOutcome.trace,
  category: LogCategory.sync,
);
const syncEngineActivityObserved = LogEvent(
  LogSubsystem.sync,
  'engine_activity',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncPassphraseAuthenticationOk = LogEvent(
  LogSubsystem.sync,
  'passphrase_authentication',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncPassphraseAuthenticationBlocked = LogEvent(
  LogSubsystem.sync,
  'passphrase_authentication',
  LogOutcome.blocked,
  category: LogCategory.sync,
);
const syncConnectorMetadataRunObserved = LogEvent(
  LogSubsystem.sync,
  'connector_metadata_run',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncConnectorMetadataJobObserved = LogEvent(
  LogSubsystem.sync,
  'connector_metadata_job',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncConnectorMetadataJobOk = LogEvent(
  LogSubsystem.sync,
  'connector_metadata_job',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncConnectorMetadataJobDegraded = LogEvent(
  LogSubsystem.sync,
  'connector_metadata_job',
  LogOutcome.degraded,
  category: LogCategory.sync,
);

/// A realtime profile update or missed-version notification could not be
/// processed.
const syncRealtimeUpdateFailed = LogEvent(
  LogSubsystem.sync,
  'realtime_update',
  LogOutcome.failed,
  category: LogCategory.sync,
);

/// Two devices edited one runtime v2 row before syncing; the newest edit won.
const syncRuntimeV2ConflictObserved = LogEvent(
  LogSubsystem.sync,
  'runtime_v2_conflict',
  LogOutcome.observed,
  category: LogCategory.sync,
);

/// Older cloud copies of a workspace file that keeps no history were deleted.
const syncWorkspaceHistoryForgetOk = LogEvent(
  LogSubsystem.sync,
  'workspace_history_forget',
  LogOutcome.ok,
  category: LogCategory.sync,
);

const syncQueueStatsLoadFailed = LogEvent(
  LogSubsystem.sync,
  'queue_stats_load',
  LogOutcome.failed,
  category: LogCategory.sync,
);

/// Every event declared in this library, in declaration order.
const syncEvents = <LogEvent>[
  syncAuthenticationDegraded,
  syncCloudAccountTimedOut,

  syncPushTimedOut,
  syncPullTimedOut,
  syncCycleTimedOut,
  syncEngineActivityDegraded,
  syncRemoteWipeFailed,
  syncRemoteWipeTimedOut,
  syncConflictsLoadDegraded,
  syncConflictResolveFailed,
  syncConflictResolveAllFailed,
  syncConflictCountLoadFailed,
  syncIndicatorStatusLoadFailed,
  syncIndicatorStatusReportedObserved,
  syncHeaderStatusLoadFailed,
  syncHeaderOfflineStatusReportedObserved,
  syncHeaderStatusReportedObserved,
  syncPassphraseIdentityInitializationFailed,
  syncPassphraseAuthenticationFailed,
  syncPassphraseSetupFailed,
  syncManualCycleFailed,
  syncAttachmentDeleteFailed,
  syncCloudWipeFailed,
  syncSidebarStatusReportedObserved,
  syncFooterStatusReportedObserved,
  syncAttachmentDownloadDegraded,
  syncAttachmentDownloadTimedOut,
  syncAttachmentSyncStarted,
  syncAttachmentSyncOk,
  syncAttachmentSyncFailed,
  syncAttachmentSyncObserved,
  syncGenerationCloudWinsObserved,
  syncAttachmentSettingObserved,
  syncAttachmentCycleStarted,
  syncAttachmentCycleOk,
  syncAttachmentCycleDegraded,
  syncAttachmentCycleBlocked,
  syncAttachmentCycleTrace,
  syncAttachmentOrphanRetryObserved,
  syncAttachmentOrphanCleanupTrace,
  syncAttachmentOrphanCleanupDegraded,
  syncAttachmentOrphanCleanupOk,
  syncAttachmentParentLookupTrace,
  syncAttachmentParentLookupObserved,
  syncAttachmentParentLookupDegraded,
  syncAttachmentParentBatchTrace,
  syncAttachmentParentBatchObserved,
  syncAttachmentParentBatchDegraded,
  syncAttachmentParentBatchFailed,
  syncCursorReadTrace,
  syncCursorReadDegraded,
  syncCursorReadFailed,
  syncCursorAdvanceTrace,
  syncCursorAdvanceBlocked,
  syncCursorProtocolTrace,
  syncRemoteCountTimedOut,
  syncRemoteCountDegraded,
  syncMetadataReconcileTrace,
  syncMetadataReconcileDegraded,
  syncPullTrace,
  syncPullDegraded,
  syncPullFailed,
  syncPullBlocked,
  syncEntityPullTrace,
  syncEntityPullFailed,
  syncEntityPullDegraded,
  syncEntityApplyTrace,
  syncEntityApplyObserved,
  syncRowDecryptionDegraded,
  syncParentResolutionTrace,
  syncParentResolutionDegraded,
  syncConflictCopyTrace,
  syncLocalOrphanCleanupDegraded,
  syncLocalOrphanCleanupFailed,
  syncPushTrace,
  syncPushObserved,
  syncPushFailed,
  syncPushBlocked,
  syncWriteDenialRemapped,
  syncPushBatchStarted,
  syncPushBatchOk,
  syncPushBatchDegraded,
  syncPushBatchBlocked,
  syncPushItemTrace,
  syncPushItemObserved,
  syncPushItemDegraded,
  syncPushItemBlocked,
  syncServerAckDegraded,
  syncSyncIdRecoveryObserved,
  syncSyncIdRecoveryFailed,
  syncTombstonePurgeTrace,
  syncTombstonePurgeOk,
  syncReadStatusTrace,
  syncReadStatusDegraded,
  syncRealtimeSubscribeTrace,
  syncRealtimeSubscribeObserved,
  syncRealtimeSubscribeDegraded,
  syncRealtimeSubscribeFailed,
  syncRealtimeSubscribeBlocked,
  syncRealtimeSubscribeTimedOut,
  syncRealtimeChannelTrace,
  syncRealtimeChannelDegraded,
  syncRealtimeAuthRefreshObserved,
  syncRealtimeAuthRefreshDegraded,
  syncRealtimeAuthRefreshFailed,
  syncRealtimeUpdateTrace,
  syncRealtimeUpdateDegraded,
  syncRealtimeUpdateBlocked,
  syncRealtimeAccountWipeDegraded,
  syncRealtimeAccountWipeFailed,
  syncRealtimeUnsubscribeOk,
  syncRealtimeUnsubscribeDegraded,
  syncRealtimeReconnectObserved,
  syncRealtimeReconnectDegraded,
  syncVersionTrace,
  syncVersionDegraded,
  syncVersionFailed,
  syncVersionTimedOut,
  syncVersionObserved,
  syncProgressInitObserved,
  syncProgressGuardDegraded,
  syncProgressTrace,
  syncPendingQueueObserved,
  syncCycleOk,
  syncCycleDegraded,
  syncCycleBlocked,
  syncCycleFailed,
  syncPostSyncCallbackDegraded,
  syncWorkspaceLabelTrace,
  syncCycleAuditObserved,
  syncOrphanHealProgress,
  syncOrphanHealOk,
  syncProfileLastSyncTrace,
  syncProfileLastSyncDegraded,
  syncAuthInitializationOk,
  syncAuthInitializationFailed,
  syncAuthTokenRefreshOk,
  syncAuthTokenRefreshDegraded,
  syncAuthSessionBlocked,
  syncAuthSessionOk,
  syncAuthSessionFailed,
  syncAuthenticationTrace,
  syncAuthenticationStarted,
  syncAuthenticationOk,
  syncAuthenticationBlocked,
  syncAuthenticationTimedOut,
  syncAuthenticationCancelled,
  syncAuthenticationFailed,
  syncEncryptionIdentityTrace,
  syncEncryptionIdentityOk,
  syncEncryptionIdentityDegraded,
  syncEncryptionIdentityBlocked,
  syncEncryptionIdentityFailed,
  syncAccountDeleteTrace,
  syncAccountDeleteStarted,
  syncAccountDeleteProgress,
  syncAccountDeleteOk,
  syncAccountDeleteFailed,
  syncRemoteBlobCleanupOk,
  syncRemoteBlobCleanupDegraded,
  syncStateValidationFailed,
  syncSyncSettingTrace,
  syncSyncSettingObserved,
  syncPasswordResetFailed,
  syncRemoteWipeStarted,
  syncRemoteWipeOk,
  syncRemoteWipeBlocked,
  syncCloudAccountStarted,
  syncCloudAccountTrace,
  syncCloudAccountBlocked,
  syncCloudAccountOk,
  syncCloudAccountDegraded,
  syncCloudAccountFailed,
  syncCloudAccountObserved,
  syncCiphertextMigrationDegraded,
  syncDecryptionAttemptObserved,
  syncDecryptionAttemptOk,
  syncDecryptionAttemptDegraded,
  syncDecryptionAttemptFailed,
  syncSchedulerStarted,
  syncSchedulerOk,
  syncGeneratedImageMigrationTrace,
  syncGeneratedImageMigrationDegraded,
  syncAttachmentSettingTrace,
  syncAttachmentSettingDegraded,
  syncBackgroundScheduleObserved,
  syncBackgroundScheduleFailed,
  syncSchedulerConnectivityObserved,
  syncScheduleDecisionTrace,
  syncConflictBreakerDegraded,
  syncConflictBreakerTrace,
  syncCycleStarted,
  syncCycleTrace,
  syncScheduleSettingsObserved,
  syncPullStarted,
  syncPullOk,
  syncPullObserved,
  syncPushOk,
  syncPushDegraded,
  syncCycleAuditTrace,
  syncEngineActivityObserved,
  syncPassphraseAuthenticationOk,
  syncPassphraseAuthenticationBlocked,
  syncConnectorMetadataRunObserved,
  syncConnectorMetadataJobObserved,
  syncConnectorMetadataJobOk,
  syncConnectorMetadataJobDegraded,
  syncRealtimeUpdateFailed,
  syncRuntimeV2ConflictObserved,
  syncWorkspaceHistoryForgetOk,
  syncQueueStatsLoadFailed,
];
