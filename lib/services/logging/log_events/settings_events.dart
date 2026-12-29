// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

/// Verbosity is device-local and must never expand remote reporting.
const settingsLogModeObserved = LogEvent(
  LogSubsystem.settings,
  'logging_mode',
  LogOutcome.observed,
  category: LogCategory.general,
  localOnly: true,
);

/// A missing preference and an unreadable preference are different states.
const settingsLogModeDegraded = LogEvent(
  LogSubsystem.settings,
  'logging_mode',
  LogOutcome.degraded,
  category: LogCategory.general,
  localOnly: true,
);

const settingsRenderModeDegraded = LogEvent(
  LogSubsystem.settings,
  'render_mode',
  LogOutcome.degraded,
  category: LogCategory.general,
);

const settingsLegacyHermesConsentCleanupOk = LogEvent(
  LogSubsystem.settings,
  'legacy_hermes_consent_cleanup',
  LogOutcome.ok,
  category: LogCategory.general,
);
const settingsLegacyHermesConsentCleanupTimedOut = LogEvent(
  LogSubsystem.settings,
  'legacy_hermes_consent_cleanup',
  LogOutcome.timedOut,
  category: LogCategory.general,
);

const settingsDebouncedPushFailed = LogEvent(
  LogSubsystem.settings,
  'debounced_push',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const settingsDebouncedPushTimedOut = LogEvent(
  LogSubsystem.settings,
  'debounced_push',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);
const settingsPersistFailed = LogEvent(
  LogSubsystem.settings,
  'persist_override',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsAgentChatPersistFailed = LogEvent(
  LogSubsystem.settings,
  'agent_chat_persist',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsAgentChatResetFailed = LogEvent(
  LogSubsystem.settings,
  'agent_chat_reset',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsAppLockPinSaveFailed = LogEvent(
  LogSubsystem.settings,
  'app_lock_pin_save',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsDeleteAllConversationsFailed = LogEvent(
  LogSubsystem.settings,
  'delete_all_conversations',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsAnalyticsPreferenceFailed = LogEvent(
  LogSubsystem.settings,
  'analytics_preference',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsAnalyticsPreferenceRollbackDegraded = LogEvent(
  LogSubsystem.settings,
  'analytics_preference_rollback',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const settingsMinimizeToTrayFailed = LogEvent(
  LogSubsystem.settings,
  'minimize_to_tray',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsUsageStatsLoadFailed = LogEvent(
  LogSubsystem.settings,
  'usage_stats_load',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsSystemPromptWriteFailed = LogEvent(
  LogSubsystem.settings,
  'system_prompt_write',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsSystemPromptListLoadFailed = LogEvent(
  LogSubsystem.settings,
  'system_prompt_list_load',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsApiKeySaveFailed = LogEvent(
  LogSubsystem.settings,
  'api_key_save',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsApiKeyValidationDegraded = LogEvent(
  LogSubsystem.settings,
  'api_key_validate',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const settingsApiKeyValidationFailed = LogEvent(
  LogSubsystem.settings,
  'api_key_validate',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsApiKeyProbeDegraded = LogEvent(
  LogSubsystem.settings,
  'api_key_probe',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const settingsApiKeyDeleteFailed = LogEvent(
  LogSubsystem.settings,
  'api_key_delete',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsHelperModelsLoadDegraded = LogEvent(
  LogSubsystem.settings,
  'helper_models_load',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const settingsHelperModelsCatalogDegraded = LogEvent(
  LogSubsystem.settings,
  'helper_models_catalog',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const settingsUpdateCheckDegraded = LogEvent(
  LogSubsystem.settings,
  'update_check',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const settingsUpdateInstallFailed = LogEvent(
  LogSubsystem.settings,
  'update_install',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsUpdateStoreOpenStarted = LogEvent(
  LogSubsystem.settings,
  'update_store_open',
  LogOutcome.started,
  category: LogCategory.general,
);
const settingsUpdateStoreOpenOk = LogEvent(
  LogSubsystem.settings,
  'update_store_open',
  LogOutcome.ok,
  category: LogCategory.general,
);
const settingsUpdateStoreOpenFailed = LogEvent(
  LogSubsystem.settings,
  'update_store_open',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsUpdateDialogFailed = LogEvent(
  LogSubsystem.settings,
  'update_dialog',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsAppVersionLoadFailed = LogEvent(
  LogSubsystem.settings,
  'app_version_load',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsLegacyGuestWorkspaceDetectionFailed = LogEvent(
  LogSubsystem.settings,
  'legacy_guest_workspace_detection',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsApiKeyStatusLoadFailed = LogEvent(
  LogSubsystem.settings,
  'api_key_status_load',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsDiagnosticLogsLoadFailed = LogEvent(
  LogSubsystem.settings,
  'diagnostic_logs_load',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsDiagnosticLogsExportCancelled = LogEvent(
  LogSubsystem.settings,
  'diagnostic_logs_export',
  LogOutcome.cancelled,
  category: LogCategory.general,
);

const settingsDiagnosticLogsExportStarted = LogEvent(
  LogSubsystem.settings,
  'diagnostic_logs_export',
  LogOutcome.started,
  category: LogCategory.general,
);
const settingsDiagnosticLogsExportOk = LogEvent(
  LogSubsystem.settings,
  'diagnostic_logs_export',
  LogOutcome.ok,
  category: LogCategory.general,
);
const settingsDiagnosticLogsExportFailed = LogEvent(
  LogSubsystem.settings,
  'diagnostic_logs_export',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsDiagnosticLogsClearFailed = LogEvent(
  LogSubsystem.settings,
  'diagnostic_logs_clear',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsLegacyGuestDiagnosticLogsExportFailed = LogEvent(
  LogSubsystem.settings,
  'legacy_guest_diagnostic_logs_export',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsBudgetSettingsLoadDegraded = LogEvent(
  LogSubsystem.settings,
  'budget_settings_load',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const settingsBudgetTotalsTrace = LogEvent(
  LogSubsystem.settings,
  'budget_totals',
  LogOutcome.trace,
  category: LogCategory.general,
);
const settingsBudgetTotalsDegraded = LogEvent(
  LogSubsystem.settings,
  'budget_totals',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const settingsBudgetBalanceTrace = LogEvent(
  LogSubsystem.settings,
  'budget_balance',
  LogOutcome.trace,
  category: LogCategory.general,
);
const settingsBudgetBalanceDegraded = LogEvent(
  LogSubsystem.settings,
  'budget_balance',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const settingsBudgetAttributionDegraded = LogEvent(
  LogSubsystem.settings,
  'budget_attribution',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const settingsPendingIdentityServerCheckDegraded = LogEvent(
  LogSubsystem.settings,
  'pending_identity_server_check',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const settingsEncryptionKeyRestoreObserved = LogEvent(
  LogSubsystem.settings,
  'encryption_key_restore',
  LogOutcome.observed,
  category: LogCategory.general,
);
const settingsAccountDeletionVisibilityObserved = LogEvent(
  LogSubsystem.settings,
  'account_deletion_visibility',
  LogOutcome.observed,
  category: LogCategory.general,
);
const settingsPendingAnonymousSetupStarted = LogEvent(
  LogSubsystem.settings,
  'pending_anonymous_setup',
  LogOutcome.started,
  category: LogCategory.general,
);
const settingsPendingAnonymousSetupOk = LogEvent(
  LogSubsystem.settings,
  'pending_anonymous_setup',
  LogOutcome.ok,
  category: LogCategory.general,
);
const settingsPendingAnonymousSetupTimedOut = LogEvent(
  LogSubsystem.settings,
  'pending_anonymous_setup',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const settingsPendingAnonymousSetupFailed = LogEvent(
  LogSubsystem.settings,
  'pending_anonymous_setup',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsPendingIdentityRecoveryOk = LogEvent(
  LogSubsystem.settings,
  'pending_identity_recovery',
  LogOutcome.ok,
  category: LogCategory.general,
);
const settingsPendingIdentityRecoveryFailed = LogEvent(
  LogSubsystem.settings,
  'pending_identity_recovery',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsAttachmentSyncSettingObserved = LogEvent(
  LogSubsystem.settings,
  'attachment_sync_setting',
  LogOutcome.observed,
  category: LogCategory.general,
);
const settingsApiKeySyncTrace = LogEvent(
  LogSubsystem.settings,
  'api_key_sync',
  LogOutcome.trace,
  category: LogCategory.general,
);
const settingsApiKeySyncDegraded = LogEvent(
  LogSubsystem.settings,
  'api_key_sync',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const settingsSyncActivationRollbackFailed = LogEvent(
  LogSubsystem.settings,
  'sync_activation_rollback',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsCostEventDuplicateTrace = LogEvent(
  LogSubsystem.settings,
  'cost_event_duplicate',
  LogOutcome.trace,
  category: LogCategory.general,
);
const settingsCostEventInsertFailed = LogEvent(
  LogSubsystem.settings,
  'cost_event_insert',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsCostEventRecordTrace = LogEvent(
  LogSubsystem.settings,
  'cost_event_record',
  LogOutcome.trace,
  category: LogCategory.general,
);
const settingsCostEventEnqueueDegraded = LogEvent(
  LogSubsystem.settings,
  'cost_event_enqueue',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const settingsSystemPromptResetOk = LogEvent(
  LogSubsystem.settings,
  'system_prompt_reset',
  LogOutcome.ok,
  category: LogCategory.general,
);
const settingsSystemPromptExportTrace = LogEvent(
  LogSubsystem.settings,
  'system_prompt_export',
  LogOutcome.trace,
  category: LogCategory.general,
);
const settingsSystemPromptImportStarted = LogEvent(
  LogSubsystem.settings,
  'system_prompt_import',
  LogOutcome.started,
  category: LogCategory.general,
);
const settingsSystemPromptImportTrace = LogEvent(
  LogSubsystem.settings,
  'system_prompt_import',
  LogOutcome.trace,
  category: LogCategory.general,
);
const settingsSystemPromptImportDegraded = LogEvent(
  LogSubsystem.settings,
  'system_prompt_import',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const settingsSystemPromptImportOk = LogEvent(
  LogSubsystem.settings,
  'system_prompt_import',
  LogOutcome.ok,
  category: LogCategory.general,
);
const settingsScheduledBackupSettingsDegraded = LogEvent(
  LogSubsystem.settings,
  'scheduled_backup_settings',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const settingsScheduledBackupSettingsObserved = LogEvent(
  LogSubsystem.settings,
  'scheduled_backup_settings',
  LogOutcome.observed,
  category: LogCategory.general,
);
const settingsBackgroundSyncFailed = LogEvent(
  LogSubsystem.settings,
  'background_sync',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsBudgetInitializationOk = LogEvent(
  LogSubsystem.settings,
  'budget_initialization',
  LogOutcome.ok,
  category: LogCategory.general,
);
const settingsBudgetInitializationFailed = LogEvent(
  LogSubsystem.settings,
  'budget_initialization',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsAppOpenRecordFailed = LogEvent(
  LogSubsystem.settings,
  'app_open_record',
  LogOutcome.failed,
  category: LogCategory.general,
);
const settingsUpgradeNudgeFailed = LogEvent(
  LogSubsystem.settings,
  'upgrade_nudge',
  LogOutcome.failed,
  category: LogCategory.general,
);

/// Automatic legacy-workspace prompt orchestration ended unexpectedly.
const settingsLegacyGuestWorkspacePromptDegraded = LogEvent(
  LogSubsystem.settings,
  'legacy_guest_workspace_prompt',
  LogOutcome.degraded,
  category: LogCategory.general,
);

/// Persisted web-search settings could not be decoded.
const settingsWebSearchSettingsLoadDegraded = LogEvent(
  LogSubsystem.settings,
  'web_search_settings_load',
  LogOutcome.degraded,
  category: LogCategory.general,
);

/// The app lock engaged and the lock screen is now in front of the app.
const settingsAppLockEngagedObserved = LogEvent(
  LogSubsystem.settings,
  'app_lock_engaged',
  LogOutcome.ok,
  category: LogCategory.general,
);

/// An unlock attempt succeeded; fields carry the method, never the secret.
const settingsAppLockUnlockOk = LogEvent(
  LogSubsystem.settings,
  'app_lock_unlock',
  LogOutcome.ok,
  category: LogCategory.general,
);

/// An unlock attempt was rejected. A wrong PIN is an expected outcome, not an
/// application error, so this is a warning rather than a failure.
const settingsAppLockUnlockDegraded = LogEvent(
  LogSubsystem.settings,
  'app_lock_unlock',
  LogOutcome.degraded,
  category: LogCategory.general,
);

/// Further unlock attempts are refused (lockout/backoff window active).
const settingsAppLockUnlockBlocked = LogEvent(
  LogSubsystem.settings,
  'app_lock_unlock',
  LogOutcome.blocked,
  category: LogCategory.general,
);

/// The native snapshot cover remains opaque because its Flutter bridge is unavailable.
const settingsAppLockSnapshotBridgeUnavailable = LogEvent(
  LogSubsystem.settings,
  'app_lock_snapshot_bridge',
  LogOutcome.degraded,
  category: LogCategory.general,
);

/// The biometric prompt did not authenticate; fields carry the sanitized
/// platform reason, never biometric data.
const settingsAppLockBiometricDegraded = LogEvent(
  LogSubsystem.settings,
  'app_lock_biometric',
  LogOutcome.degraded,
  category: LogCategory.general,
);

/// A bounded snapshot of the user's settings state, taken once per session, so
/// a field report can be read against the configuration that produced it.
const settingsSnapshotObserved = LogEvent(
  LogSubsystem.settings,
  'snapshot',
  LogOutcome.observed,
  category: LogCategory.general,
  remote: true,
);

/// Every event declared in this library, in declaration order.
const settingsBudgetRecoveryObserved = LogEvent(
  LogSubsystem.settings,
  'budget_recovery',
  LogOutcome.observed,
  category: LogCategory.general,
);

const settingsEvents = <LogEvent>[
  settingsBudgetRecoveryObserved,
  settingsBudgetSettingsSaveStarted,
  settingsBudgetSettingsSaveOk,
  settingsBudgetSettingsSaveFailed,
  settingsBudgetSettingsSaveCancelled,
  settingsBudgetSettingsSaveTimedOut,
  settingsUsageDataResetStarted,
  settingsUsageDataResetOk,
  settingsUsageDataResetFailed,
  settingsDiagnosticLogsExportCancelled,
  settingsLogModeObserved,
  settingsLogModeDegraded,
  settingsRenderModeDegraded,

  settingsLegacyHermesConsentCleanupOk,
  settingsLegacyHermesConsentCleanupTimedOut,

  settingsDebouncedPushFailed,
  settingsDebouncedPushTimedOut,
  settingsPersistFailed,
  settingsAgentChatPersistFailed,
  settingsAgentChatResetFailed,
  settingsAppLockPinSaveFailed,
  settingsDeleteAllConversationsFailed,
  settingsAnalyticsPreferenceFailed,
  settingsAnalyticsPreferenceRollbackDegraded,
  settingsMinimizeToTrayFailed,
  settingsUsageStatsLoadFailed,
  settingsSystemPromptWriteFailed,
  settingsSystemPromptListLoadFailed,
  settingsApiKeySaveFailed,
  settingsApiKeyValidationDegraded,
  settingsApiKeyValidationFailed,
  settingsApiKeyProbeDegraded,
  settingsApiKeyDeleteFailed,
  settingsHelperModelsLoadDegraded,
  settingsHelperModelsCatalogDegraded,
  settingsUpdateCheckDegraded,
  settingsUpdateInstallFailed,
  settingsUpdateStoreOpenStarted,
  settingsUpdateStoreOpenOk,
  settingsUpdateStoreOpenFailed,
  settingsUpdateDialogFailed,
  settingsAppVersionLoadFailed,
  settingsLegacyGuestWorkspaceDetectionFailed,
  settingsApiKeyStatusLoadFailed,
  settingsDiagnosticLogsLoadFailed,
  settingsDiagnosticLogsExportStarted,
  settingsDiagnosticLogsExportOk,
  settingsDiagnosticLogsExportFailed,
  settingsDiagnosticLogsClearFailed,
  settingsLegacyGuestDiagnosticLogsExportFailed,
  settingsBudgetSettingsLoadDegraded,
  settingsBudgetTotalsTrace,
  settingsBudgetTotalsDegraded,
  settingsBudgetBalanceTrace,
  settingsBudgetBalanceDegraded,
  settingsBudgetAttributionDegraded,
  settingsPendingIdentityServerCheckDegraded,
  settingsEncryptionKeyRestoreObserved,
  settingsAccountDeletionVisibilityObserved,
  settingsPendingAnonymousSetupFailed,
  settingsPendingAnonymousSetupStarted,
  settingsPendingAnonymousSetupOk,
  settingsPendingAnonymousSetupTimedOut,
  settingsPendingIdentityRecoveryOk,
  settingsPendingIdentityRecoveryFailed,
  settingsAttachmentSyncSettingObserved,
  settingsApiKeySyncTrace,
  settingsApiKeySyncDegraded,
  settingsSyncActivationRollbackFailed,
  settingsCostEventDuplicateTrace,
  settingsCostEventInsertFailed,
  settingsCostEventRecordTrace,
  settingsCostEventEnqueueDegraded,
  settingsSystemPromptResetOk,
  settingsSystemPromptExportTrace,
  settingsSystemPromptImportStarted,
  settingsSystemPromptImportTrace,
  settingsSystemPromptImportDegraded,
  settingsSystemPromptImportOk,
  settingsScheduledBackupSettingsDegraded,
  settingsScheduledBackupSettingsObserved,
  settingsBackgroundSyncFailed,
  settingsBudgetInitializationOk,
  settingsBudgetInitializationFailed,
  settingsAppOpenRecordFailed,
  settingsUpgradeNudgeFailed,
  settingsLegacyGuestWorkspacePromptDegraded,
  settingsWebSearchSettingsLoadDegraded,
  settingsAppLockEngagedObserved,
  settingsAppLockUnlockOk,
  settingsAppLockUnlockDegraded,
  settingsAppLockUnlockBlocked,
  settingsAppLockSnapshotBridgeUnavailable,
  settingsAppLockBiometricDegraded,
  settingsSnapshotObserved,
];

const settingsBudgetSettingsSaveStarted = LogEvent(
  LogSubsystem.settings,
  'budget_settings_save',
  LogOutcome.started,
  category: LogCategory.general,
);

const settingsBudgetSettingsSaveOk = LogEvent(
  LogSubsystem.settings,
  'budget_settings_save',
  LogOutcome.ok,
  category: LogCategory.general,
);

const settingsBudgetSettingsSaveFailed = LogEvent(
  LogSubsystem.settings,
  'budget_settings_save',
  LogOutcome.failed,
  category: LogCategory.general,
);

const settingsBudgetSettingsSaveCancelled = LogEvent(
  LogSubsystem.settings,
  'budget_settings_save',
  LogOutcome.cancelled,
  category: LogCategory.general,
);

const settingsUsageDataResetStarted = LogEvent(
  LogSubsystem.settings,
  'usage_data_reset',
  LogOutcome.started,
  category: LogCategory.general,
);

const settingsUsageDataResetOk = LogEvent(
  LogSubsystem.settings,
  'usage_data_reset',
  LogOutcome.ok,
  category: LogCategory.general,
);

const settingsUsageDataResetFailed = LogEvent(
  LogSubsystem.settings,
  'usage_data_reset',
  LogOutcome.failed,
  category: LogCategory.general,
);

const settingsBudgetSettingsSaveTimedOut = LogEvent(
  LogSubsystem.settings,
  'budget_settings_save',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
