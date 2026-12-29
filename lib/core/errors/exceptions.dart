// SPDX-License-Identifier: MIT
import '../../services/logging/log_fields.dart';

/// Stable, privacy-safe error categories for diagnostics.
///
/// Every value is a source string literal so it remains meaningful when Dart
/// identifiers and runtime type names are renamed by `--obfuscate`.
abstract final class AppErrorCode {
  static const analyticsNameUnsupported = 'analytics_name_unsupported';
  static const String addAutoInvalidShape = 'invalid_shape';
  static const String addAutoInvalidEncoding = 'invalid_encoding';
  static const String addAutoLimitExceeded = 'limit_exceeded';
  static const String addAutoUnsupportedVersion = 'unsupported_version';
  static const String addAutoQuotaExceeded = 'quota_exceeded';
  static const String addAutoLocatorCapacity = 'locator_capacity';
  static const String addAutoIdempotencyConflict = 'idempotency_conflict';
  static const String addAutoPacketOutcomeExists = 'packet_outcome_exists';
  static const String addAutoReceiptMismatch = 'receipt_mismatch';
  static const String addAutoTemporarilyUnavailable = 'temporarily_unavailable';
  static const String addAutoInvalidProof = 'invalid_proof';
  static const String addAutoPairUsed = 'pair_used';
  static const String addAutoIntentInvalidated = 'intent_invalidated';
  static const String addAutoLocalStoreFailed = 'local_store_failed';
  static const String addAutoUserCancelled = 'user_cancelled';
  static const String addAutoPairExpired = 'pair_expired';
  static const String addAutoStaleEpoch = 'stale_epoch';
  static const String addAutoUpgradeRequired = 'upgrade_required';
  static const String addAutoSurvivorPending = 'survivor_pending';
  static const String addAutoUnavailable = 'unavailable';
  static const String addAutoRequestInFlight = 'request_in_flight';
  static const String addAutoIdleTimeout = 'idle_timeout';
  static const String addAutoDeliveryUnknown = 'delivery_unknown';
  static const String addAutoInvalidSignature = 'invalid_signature';
  static const String addAutoScopeMismatch = 'scope_mismatch';
  static const String addAutoLocalRejected = 'local_rejected';
  static const String addAutoMembershipSuperseded = 'membership_superseded';
  static const String addAutoErasurePending = 'erasure_pending';
  static const String addAutoListRollback = 'list_rollback';
  static const String addAutoRotationRequired = 'rotation_required';
  static const String addAutoUntrustedSigner = 'untrusted_signer';
  static const String addAutoNotFound = 'not_found';
  static const String addAutoWorkBusy = 'work_busy';
  static const String addAutoForbidden = 'forbidden';
  static const String addAutoInvalidKey = 'invalid_key';
  static const String addAutoInvalidPadding = 'invalid_padding';
  static const String addAutoCommitmentMismatch = 'commitment_mismatch';
  static const String addAutoSequenceGap = 'sequence_gap';
  static const String addAutoProtocolConflict = 'protocol_conflict';
  static const String addAutoUnknownOperation = 'unknown_operation';
  static const String addAutoUnsupportedOperation = 'unsupported_operation';
  static const String addAutoUnauthenticated = 'unauthenticated';
  static const String addAutoRateLimited = 'rate_limited';
  static const String addAutoInvalidEnvelope = 'invalid_envelope';

  static const String budgetSettingsPersistUnknown =
      'budget_settings_persist_unknown';
  static const String budgetSettingsPersistFailed =
      'budget_settings_persist_failed';
  static const String usageDataResetFailed = 'usage_data_reset_failed';
  static const String agentReminderPrivacyFailed =
      'agent_reminder_privacy_failed';
  static const String deviceProfilesUnsupported = 'device_profiles_unsupported';
  static const String startupFailed = 'startup_failed';
  static const String startupVersionUnavailable = 'startup_version_unavailable';
  static const String startupCodeCopyFailed = 'startup_code_copy_failed';
  static const String startupRetryUnavailable = 'startup_retry_unavailable';
  static const String subscriptionPurchaseOtherAccount =
      'subscription_purchase_other_account';
  static const String subscriptionPurchaseOwnershipUnknown =
      'subscription_purchase_ownership_unknown';
  static const String subscriptionPurchaseLinkFailed =
      'subscription_purchase_link_failed';
  static const String accountCheckoutAccountMissing =
      'account_checkout_account_missing';
  static const String accountCheckoutIdentityUnsettled =
      'account_checkout_identity_unsettled';
  static const String accountCheckoutIdentityChanged =
      'account_checkout_identity_changed';
  static const String accountCheckoutStatusUnverified =
      'account_checkout_status_unverified';
  static const String accountGateRouteFailed = 'account_gate_route_failed';
  static const String accountCheckoutIdentityFailed =
      'account_checkout_identity_failed';
  static const String accountCheckoutIdentityTimedOut =
      'account_checkout_identity_timed_out';
  static const String hermesMigrationPreferenceFailed =
      'hermes_migration_preference_failed';
  static const String hermesDeviceRemovalFailed =
      'hermes_device_removal_failed';
  static const String legacyMemoryTaskAmbiguous =
      'legacy_memory_task_ambiguous';
  static const String legacyMemoryRecordInvalid =
      'legacy_memory_record_invalid';
  static const String runtimeLegacyMigrationFailed =
      'runtime_legacy_migration_failed';
  static const String legacyMemoryTrackerHeaderConflict =
      'legacy_memory_tracker_header_conflict';
  static const String legacyMemoryTrackerArchiveConflict =
      'legacy_memory_tracker_archive_conflict';
  static const String legacyMemorySeedCapacity = 'legacy_memory_seed_capacity';
  static const String legacyMemorySeedEntryOversized =
      'legacy_memory_seed_entry_oversized';
  static const String legacyMemorySeedRejected = 'legacy_memory_seed_rejected';

  static const String syncPreferenceFailed = 'sync_preference_failed';
  static const String e2eAddCodeUnavailable = 'e2e_code_unavailable';
  static const String hermesMailboxFull = 'hermes_mailbox_full';
  static const String hermesMailboxUnavailable = 'hermes_mailbox_unavailable';
  static const String e2eProtocolStateFull = 'e2e_state_full';
  static const String e2eAddCodeAvailabilityUnknown = 'e2e_probe_timeout';
  static const String e2eAddCodeMailboxUnavailable = 'e2e_code_closed';
  static const String e2eAddCodeUpgradeRequired = 'e2e_code_upgrade';
  static const String e2eAddCodeInvalidProof = 'e2e_code_proof';
  static const String e2eOwnerAuthorityRequired = 'e2e_owner_required';
  static const String e2eAuthorityBusy = 'e2e_authority_busy';
  static const String e2ePairingWaitReconnect = 'e2e_wait_reconnect';
  static const String e2ePairingOutcomeUnknown = 'e2e_pair_unknown';
  static const String cloudGrantRevoked = 'cloud_grant_revoked';
  static const String subscriptionAccountRequired =
      'subscription_account_required';
  static const String sshAuthorizationUnavailable =
      'ssh_authorization_unavailable';
  static const String agentSshActionFailed = 'agent_ssh_action_failed';
  static const String anonymousAccountSetupContextChanged =
      'anonymous_account_setup_context_changed';
  static const String anonymousAccountCreationFailed =
      'anonymous_account_creation_failed';
  static const String chatSendFailed = 'chat_send_failed';
  static const String agentCapabilityFailureUnclassified =
      'agent_capability_failure_unclassified';
  static const String deepLinkReceiveFailed = 'deep_link_receive_failed';
  static const String deepLinkInitializationFailed =
      'deep_link_initialization_failed';
  static const String recordingNoSpeech = 'recording_no_speech';
  static const String recordingAudioMissing = 'recording_audio_missing';
  static const String recordingHandlerMissing = 'recording_handler_missing';
  static const String recordingStopFailed = 'recording_stop_failed';
  static const String subscriptionServerRefreshFailed =
      'subscription_server_refresh_failed';
  static const String agentNotificationInitializationFailed =
      'agent_notification_initialization_failed';

  static const String agentNotificationInitTimedOut =
      'agent_notification_init_timed_out';
  static const String agentNotificationLaunchDetailsFailed =
      'agent_notification_launch_details_failed';
  static const String agentNotificationInitRefused =
      'agent_notification_init_refused';
  static const String agentNotificationPluginMissing =
      'agent_notification_plugin_missing';
  static const String agentNotificationLinuxCacheInvalid =
      'agent_notification_linux_cache_invalid';
  static const String agentNotificationLinuxCacheUnreadable =
      'agent_notification_linux_cache_unreadable';
  static const String agentNotificationLinuxBusConnectionFailed =
      'agent_notification_linux_bus_connection_failed';

  static const String clockSkew = 'clock_skew';
  static const String syncAuthProfilePermissionDenied =
      'sync_auth_profile_permission_denied';
  static const String syncAuthStateInvalid = 'sync_auth_state_invalid';
  static const String syncAuthUnexpectedException =
      'sync_auth_unexpected_exception';
  static const String syncAuthKeyringLocked = 'sync_auth_keyring_locked';
  static const String syncAuthKeyringUnavailable =
      'sync_auth_keyring_unavailable';
  static const String syncAuthSecureStorageFailed =
      'sync_auth_secure_storage_failed';
  static const String syncAuthOutcomeUnknown = 'sync_auth_outcome_unknown';
  static const String syncAuthNetworkUnavailable =
      'sync_auth_network_unavailable';
  static const String syncAuthServiceUnavailable =
      'sync_auth_service_unavailable';
  static const String syncGoogleInterrupted = 'sync_google_interrupted';
  static const String syncGoogleClientConfiguration =
      'sync_google_client_configuration';
  static const String syncGoogleProviderConfiguration =
      'sync_google_provider_configuration';
  static const String syncGoogleUiUnavailable = 'sync_google_ui_unavailable';
  static const String syncGoogleUserMismatch = 'sync_google_user_mismatch';
  static const String syncGoogleProviderFailed = 'sync_google_provider_failed';
  static const String syncAuthInvalidCredentials =
      'sync_auth_invalid_credentials';
  static const String syncAuthWeakPassword = 'sync_auth_weak_password';
  static const String syncAuthAccountExists = 'sync_auth_account_exists';
  static const String syncAuthRateLimited = 'sync_auth_rate_limited';
  static const String syncAuthSessionRejected = 'sync_auth_session_rejected';
  static const String syncAuthProviderRejected = 'sync_auth_provider_rejected';
  static const String syncGoogleMissingToken = 'sync_google_missing_token';
  static const String syncAuthProviderResponseInvalid =
      'sync_auth_provider_response_invalid';
  static const String syncAuthProfileUnavailable =
      'sync_auth_profile_unavailable';
  static const String syncAuthPartitionUnavailable =
      'sync_auth_partition_unavailable';
  static const String syncAuthCleanupPending = 'sync_auth_cleanup_pending';
  static const String syncCloudReadOutcomeUnknown =
      'sync_cloud_read_outcome_unknown';
  static const String syncCloudNetworkUnavailable =
      'sync_cloud_network_unavailable';
  static const String syncCloudPermissionDenied =
      'sync_cloud_permission_denied';
  static const String syncCloudResponseInvalid = 'sync_cloud_response_invalid';
  static const String syncCloudReadFailed = 'sync_cloud_read_failed';
  static const String syncCloudBootstrapRefused =
      'sync_cloud_bootstrap_refused';
  // SyncReasonException emits this status code on offline bootstrap.
  static const String syncNetworkErrorWillRetry = 'network_error_will_retry';
  static const String syncCapabilityBootstrapFailed =
      'sync_capability_bootstrap_failed';
  static const String syncCloudProfileUnavailable =
      'sync_cloud_profile_unavailable';
  static const String cloudGrantConfigInvalid = 'cloud_grant_config_invalid';
  static const String subscriptionCacheRetired = 'subscription_cache_retired';
  static const String subscriptionCacheMutationFailed =
      'subscription_cache_mutation_failed';
  static const String subscriptionDeviceRegistrationFailed =
      'subscription_device_registration_failed';
  static const String subscriptionDeviceSessionProbeFailed =
      'subscription_device_session_probe_failed';
  static const String subscriptionOfferingsLoadFailed =
      'subscription_offerings_load_failed';
  static const String subscriptionRestoreFailed = 'subscription_restore_failed';
  static const String subscriptionSignedOut = 'subscription_signed_out';
  static const String accountDeletionInProgress =
      'account_deletion_in_progress';
  static const String subscriptionCacheReadFailed =
      'subscription_cache_read_failed';
  static const String subscriptionReadOutcomeUnknown =
      'subscription_read_outcome_unknown';
  static const String subscriptionNetworkUnavailable =
      'subscription_network_unavailable';
  static const String subscriptionReadCancelled = 'subscription_read_cancelled';
  static const String subscriptionStoreUnavailable =
      'subscription_store_unavailable';
  static const String subscriptionStoreCredentialsInvalid =
      'subscription_store_credentials_invalid';
  static const String subscriptionStoreConfiguration =
      'subscription_store_configuration';
  static const String subscriptionPermissionDenied =
      'subscription_permission_denied';
  static const String subscriptionResponseInvalid =
      'subscription_response_invalid';
  static const String subscriptionReadFailed = 'subscription_read_failed';
  static const String subscriptionCacheInconsistent =
      'subscription_cache_inconsistent';

  static const String operationTimedOut = 'operation_timed_out';
  static const String operationInvalidState = 'operation_invalid_state';
  static const String syncDatabaseClosed = 'sync_database_closed';
  static const String syncQueueDatabaseBusy = 'sync_queue_database_busy';
  static const String syncQueueDatabaseFailed = 'sync_queue_database_failed';
  static const String syncPageKeyMissing = 'sync_page_key_missing';
  static const String syncPageKeyInvalid = 'sync_page_key_invalid';
  static const String syncPageNotAdvancing = 'sync_page_not_advancing';
  static const String syncMigrationProfileMissing =
      'sync_migration_profile_missing';
  static const String syncMigrationProfilePairIncomplete =
      'sync_migration_profile_pair_incomplete';
  static const String syncMigrationRowChanged = 'sync_migration_row_changed';
  static const String syncMigrationRuntimeUnavailable =
      'sync_migration_runtime_unavailable';
  static const String syncMigrationAttachmentCleanupIncomplete =
      'sync_migration_attachment_cleanup_incomplete';

  static const String syncBootstrapStateInvalid =
      'sync_bootstrap_state_invalid';
  static const String syncEncryptionStateInvalid =
      'sync_encryption_state_invalid';
  static const String syncPreparationStateInvalid =
      'sync_preparation_state_invalid';
  static const String syncPushStateInvalid = 'sync_push_state_invalid';
  static const String syncPullStateInvalid = 'sync_pull_state_invalid';
  static const String syncAttachmentStateInvalid =
      'sync_attachment_state_invalid';
  static const String syncFinalizeStateInvalid = 'sync_finalize_state_invalid';
  static const String syncSchedulerStateInvalid =
      'sync_scheduler_state_invalid';
  static const String syncSettingsStateInvalid = 'sync_settings_state_invalid';
  static const String syncSettingsUploadUnconfirmed =
      'sync_settings_upload_unconfirmed';
  static const String syncChangeHorizonUnavailable =
      'sync_change_horizon_unavailable';

  static const String operationInvalidFormat = 'operation_invalid_format';
  static const String operationInvalidArgument = 'operation_invalid_argument';
  static const String operationFileSystemFailed =
      'operation_file_system_failed';

  /// Shared by add-auto mutations and uncertain web workspace publication.
  static const String outcomeUnknown = 'outcome_unknown';
  static const String networkUnavailable = 'network_unavailable';
  static const String platformPluginMissing = 'platform_plugin_missing';
  static const String platformCallFailed = 'platform_call_failed';
  static const String localDatabaseBusy = 'local_database_busy';
  static const String localDatabaseFailed = 'local_database_failed';
  static const String remoteDatabaseBusy = 'remote_database_busy';
  static const String remotePermissionDenied = 'remote_permission_denied';
  static const String remoteUniqueViolation = 'remote_unique_violation';
  static const String remoteForeignKeyViolation =
      'remote_foreign_key_violation';
  static const String remoteCheckViolation = 'remote_check_violation';
  static const String remoteNotNullViolation = 'remote_not_null_violation';
  static const String remoteDatabaseRejected = 'remote_database_rejected';
  static const String remoteSchemaUnavailable = 'remote_schema_unavailable';
  static const String boundedOperationFailed = 'bounded_operation_failed';
  static const String agentTraceSqlFailed = 'agent_trace_sql_failed';
  static const String agentTraceWriteFailed = 'agent_trace_write_failed';
  static const String agentPrivateContextWriteFailed =
      'agent_private_context_write_failed';
  static const String agentOrchestratorFailed = 'agent_orchestrator_failed';
  static const String e2ePushTokenFailed = 'e2e_push_token_failed';
  static const String providerCancelled = 'provider_cancelled';
  static const String providerTlsFailed = 'provider_tls_failed';
  static const String aiTransferPermissionRequired =
      'ai_transfer_permission_required';
  static const String aiTransferContextChanged = 'ai_transfer_context_changed';
  static const String aiTransferRetentionUnavailable =
      'ai_transfer_retention_unavailable';
  static const String aiTransferUnavailable = 'ai_transfer_unavailable';
  static const String hermesPromptSettlementPending =
      'hermes_prompt_settlement_pending';
  static const String hermesPromptAnswerFailed = 'hermes_prompt_answer_failed';
  static const String agentRemovalFailed = 'agent_removal_failed';
  static const String agentNotificationBindingRemoved = 'binding_removed';
  static const String agentNotificationTargetUnavailable = 'target_unavailable';
  static const String agentNotificationTimeout = 'agent_notification_timeout';
  static const String e2eNativeWakeRejected = 'e2e_wake_rejected';
  static const String mailboxDeleted = 'mailbox_deleted';
  static const String guestAdmissionDisabled = 'guest_admission_disabled';
  static const String bootProofInvalid = 'boot_proof_invalid';
  static const String bootProofReplayed = 'boot_proof_replayed';
  static const String guestQuotaNetwork = 'guest_quota_network';
  static const String guestQuotaDevice = 'guest_quota_device';
  static const String guestQuotaGlobal = 'guest_quota_global';
  static const String hermesConnectorRefused = 'hermes_connector_refused';
  static const String hermesRequestConflict = 'hermes_request_conflict';
  static const String hermesRuntimeNotReady = 'hermes_runtime_not_ready';
  static const String hermesSendAdmissionFailed =
      'hermes_send_admission_failed';
  static const String hermesSendRefused = 'hermes_send_refused';
  static const String hermesRecoveryBlocked = 'hermes_recovery_blocked';
  static const String hermesDeleteBindingMissing =
      'hermes_delete_binding_missing';
  static const String hermesDeleteGatewayUnavailable =
      'hermes_delete_gateway_unavailable';
  static const String hermesDeleteMediaCleanupFailed =
      'hermes_delete_media_cleanup_failed';
  static const String conversationDeleteRevisionConflict =
      'conversation_delete_revision_conflict';
  static const String syncDeleteIdentityRecoveryRequired =
      'sync_delete_identity_recovery_required';
  static const String hermesDeleteLocalFailed = 'hermes_delete_local_failed';
  static const String hermesDeleteRemoteUnavailable =
      'hermes_delete_remote_unavailable';
  static const String hermesConversationDescriptorRefused =
      'hermes_conversation_descriptor_refused';
  static const String hermesRemoteEventRefused = 'hermes_remote_event_refused';
  static const String hermesTurnInterrupted = 'hermes_turn_interrupted';
  static const String hermesEventQuarantineFailed =
      'hermes_event_quarantine_failed';
  static const String e2eMailboxDeleteFailed = 'e2e_delete_failed';
  static const String e2eBindingRemovalFailed = 'e2e_remove_failed';
  static const String e2eBindingPushClearFailed = 'e2e_clear_failed';
  static const String e2ePushRegistrationFailed = 'e2e_push_failed';
  static const String e2ePushUnsupported = 'e2e_push_unsupported';
  static const String e2eWakeFailed = 'e2e_wake_failed';

  /// A connector returned an unknown credential code; never retain its text.
  static const String agentCredentialsRemoteUnclassified =
      'agent_credentials_remote_unclassified';

  /// Per-gateway route and refresh diagnostics retain their stable identity.
  static const String notificationPermissionUnavailable =
      'notification_permission_unavailable';
  static const String hermesBackgroundSendFailed =
      'hermes_background_send_failed';
  static const String hermesBackgroundSendPending =
      'hermes_background_send_pending';
  static const String hermesForegroundRequired = 'hermes_foreground_required';
  static const String hermesLegacyRouteBlocked = 'hermes_legacy_route_blocked';
  static const String hermesManagementGatewayUnreadable =
      'hermes_management_gateway_unreadable';
  static const String hermesMigrationIdentityUnverified =
      'hermes_migration_identity_unverified';

  /// Mailbox admission failed before the encrypted runtime became usable.
  static const String hermesMailboxAuthRejected =
      'hermes_mailbox_auth_rejected';
  static const String diagnosticLogExportFailed =
      'diagnostic_log_export_failed';
  static const String localDataSetAsideFailed = 'local_data_set_aside_failed';
  static const String initialSyncQueueIncomplete =
      'initial_sync_queue_incomplete';
  static const String hermesPushDepartureFailed =
      'hermes_push_departure_failed';
  static const String byocInvalidToken = 'byoc_invalid_token';
  static const String byocPermissionMissing = 'byoc_permission_missing';
  static const String byocInsufficientQuota = 'byoc_insufficient_quota';
  static const String byocLocationUnavailable = 'byoc_location_unavailable';
  static const String byocRateLimited = 'byoc_rate_limited';
  static const String bootQuotaExceeded = 'boot_quota_exceeded';
  static const String bootPairExpired = 'boot_pair_expired';
  static const String bootRelayRejected = 'boot_relay_rejected';
  static const String bootIdempotencyConflict = 'boot_idempotency_conflict';
  static const String bootPairUsed = 'boot_pair_used';
  static const String bootUnauthenticated = 'boot_unauthenticated';
  static const String bootForbidden = 'boot_forbidden';
  static const String bootInvalidEnvelope = 'boot_invalid_envelope';
  static const String bootInvalidShape = 'boot_invalid_shape';
  static const String bootInvalidEncoding = 'boot_invalid_encoding';
  static const String bootDowngradeRefused = 'boot_downgrade_refused';
  static const String bootLimitExceeded = 'boot_limit_exceeded';
  static const String bootCandidateRejected = 'boot_candidate_rejected';
  static const String bootUntrustedSigner = 'boot_untrusted_signer';
  static const String bootTemporarilyUnavailable =
      'boot_temporarily_unavailable';
  static const String bootStaleEpoch = 'boot_stale_epoch';
  static const String bootRateLimited = 'boot_rate_limited';
  static const String bootCloudBindingQuotaExceeded =
      'boot_cloud_binding_quota_exceeded';
  static const String bootCloudStorageQuotaExceeded =
      'boot_cloud_storage_quota_exceeded';
  static const String bootCloudDeviceQuotaExceeded =
      'boot_cloud_device_quota_exceeded';
  static const String bootCloudPaidRequired = 'boot_cloud_paid_required';
  static const String bootCloudAuthorityUnavailable =
      'boot_cloud_authority_unavailable';
  static const String bootCloudIdentityConflict =
      'boot_cloud_identity_conflict';
  static const String bootCloudHistoryCapacityExceeded =
      'boot_cloud_history_capacity_exceeded';
  static const String bootInvalidSignature = 'boot_invalid_signature';
  static const String bootInvalidKey = 'boot_invalid_key';
  static const String bootRecipientMismatch = 'boot_recipient_mismatch';
  static const String bootRecoveryBlocked = 'boot_recovery_blocked';
  static const String bootProtocolRejected = 'boot_protocol_rejected';
  static const String byocUserDataLimit = 'byoc_user_data_limit';
  static const String bootResponseInvalid = 'boot_response_invalid';
  static const String byocJournalFailed = 'byoc_journal_failed';
  static const String byocOperationFailed = 'byoc_operation_failed';
  static const String agentCredentialsUnauthorizedDevice =
      'agent_credentials_unauthorized_device';
  static const String agentCredentialsRemoteFailed =
      'agent_credentials_remote_failed';
  static const String agentCredentialsUnreachable =
      'agent_credentials_unreachable';
  static const String agentCredentialsOutcomeUnknown =
      'agent_credentials_outcome_unknown';
  static const String agentCredentialsRestartFailed =
      'agent_credentials_restart_failed';
  static const String byocBootstrapFailed = 'byoc_bootstrap_failed';
  static const String byocBootstrapTimedOut = 'byoc_bootstrap_timed_out';
  static const String byocUnknown = 'byoc_unknown';
  static const String byocConfirmationRequired = 'byoc_confirmation_required';
  static const String byocStateConflict = 'byoc_state_conflict';
  static const String byocBootstrapMissing = 'byoc_bootstrap_missing';
  static const String byocBootstrapProfileInvalid =
      'byoc_bootstrap_profile_invalid';
  static const String byocBootstrapRetiredAfterGrant =
      'byoc_bootstrap_retired_after_grant';
  static const String byocBootstrapRetiredAfterPrepare =
      'byoc_bootstrap_retired_after_prepare';
  static const String byocBootstrapRetiredAfterReserve =
      'byoc_bootstrap_retired_after_reserve';
  static const String byocBootstrapRouteInvalid =
      'byoc_bootstrap_route_invalid';
  static const String byocBootstrapShapeInvalid =
      'byoc_bootstrap_shape_invalid';
  static const String byocFirewallAmbiguous = 'byoc_firewall_ambiguous';
  static const String byocFirewallIdentityMismatch =
      'byoc_firewall_identity_mismatch';
  static const String byocGrantResponseInvalid = 'byoc_grant_response_invalid';
  static const String byocJournalBusy = 'byoc_journal_busy';
  static const String byocJournalFirewallIdInvalid =
      'byoc_journal_firewall_id_invalid';
  static const String byocJournalLockRequired = 'byoc_journal_lock_required';
  static const String byocJournalMissing = 'byoc_journal_missing';
  static const String byocJournalOrphanedWrite = 'byoc_journal_orphaned_write';
  static const String byocJournalOversized = 'byoc_journal_oversized';
  static const String byocJournalResourceIdInvalid =
      'byoc_journal_resource_id_invalid';
  static const String byocJournalStateInvalid = 'byoc_journal_state_invalid';
  static const String byocJournalUnreadable = 'byoc_journal_unreadable';
  static const String byocJournalVersionUnsupported =
      'byoc_journal_version_unsupported';
  static const String byocMailboxRetiredAfterRequest =
      'byoc_mailbox_retired_after_request';
  static const String byocMailboxRetiredBeforeRequest =
      'byoc_mailbox_retired_before_request';
  static const String byocManualPartitionRetired =
      'byoc_manual_partition_retired';
  static const String byocManualRetiredAfterGrant =
      'byoc_manual_retired_after_grant';
  static const String byocManualRetiredAfterPrepare =
      'byoc_manual_retired_after_prepare';
  static const String byocManualRetiredAfterReserve =
      'byoc_manual_retired_after_reserve';
  static const String byocOperationAlreadyPlanned =
      'byoc_operation_already_planned';
  static const String byocOperationIdInvalid = 'byoc_operation_id_invalid';
  static const String byocPairingOfferMismatch = 'byoc_pairing_offer_mismatch';
  static const String byocPairingReceiptMismatch =
      'byoc_pairing_receipt_mismatch';
  static const String byocPairingTargetMismatch =
      'byoc_pairing_target_mismatch';
  static const String byocPairingWaitRetired = 'byoc_pairing_wait_retired';
  static const String byocPairingWindowInvalid = 'byoc_pairing_window_invalid';
  static const String byocPlanValueInvalid = 'byoc_plan_value_invalid';
  static const String byocProviderMismatch = 'byoc_provider_mismatch';
  static const String byocReleaseOriginMissing = 'byoc_release_origin_missing';
  static const String byocReserveResponseInvalid =
      'byoc_reserve_response_invalid';
  static const String byocResourceIdInvalid = 'byoc_resource_id_invalid';
  static const String byocServerAmbiguous = 'byoc_server_ambiguous';
  static const String byocServerIdentityMismatch =
      'byoc_server_identity_mismatch';
  static const String hermesPushUnavailable = 'hermes_push_unavailable';
  static const String hermesDeviceQuotaExceeded =
      'hermes_device_quota_exceeded';
  static const String hermesPushInvalid = 'hermes_push_invalid';
  static const String chatPreviewInvalid = 'chat_preview_invalid';
  static const String conversationListFieldsInvalid =
      'conversation_list_fields_invalid';
  static const String agentSelectionUnavailable = 'agent_selection_unavailable';
  static const String agentChatCreationFailed = 'agent_chat_creation_failed';
  static const String homePreferenceCleanup = 'home_preference_cleanup';
  static const String conversationListRowInvalid =
      'conversation_list_row_invalid';
  static const String conversationListLoadFailed =
      'conversation_list_load_failed';
  static const String imageRenderFailed = 'image_render_failed';
  static const String themeCaptureFailed = 'theme_capture_failed';
  static const String sshStreamFailed = 'ssh_stream_failed';
  static const String hapticFailed = 'haptic_failed';
  static const String onboardingReadTimedOut = 'onboarding_read_timed_out';
  static const String hermesHistorySettingsInvalid =
      'hermes_history_settings_invalid';
  static const String agentEngineSnapshotMissing =
      'agent_engine_snapshot_missing';
  static const String agentEngineSnapshotInvalid =
      'agent_engine_snapshot_invalid';
  static const String agentEngineSnapshotStoreFailed =
      'agent_engine_snapshot_store_failed';
  static const String agentProfileInvalid = 'agent_profile_invalid';
  static const String agentProfileUnsupported = 'agent_profile_unsupported';
  static const String agentProfileReadFailed = 'agent_profile_read_failed';
  static const String agentProfilePeersUpgradeRequired =
      'agent_profile_peers_upgrade_required';
  static const String agentProfileStoreFailed = 'agent_profile_store_failed';
  static const String asyncReadFailed = 'async_read_failed';
  static const String asyncOperationCancelled = 'async_operation_cancelled';
  static const String clipboardWriteFailed = 'clipboard_write_failed';
  static const String onboardingCompletionUnconfirmed =
      'onboarding_completion_unconfirmed';
  static const String onboardingChoiceFailed = 'onboarding_choice_failed';
  static const String desktopOperationUnknown = 'desktop_operation_unknown';
  static const String desktopOperationFailed = 'desktop_operation_failed';
  static const String desktopOperationTimedOut = 'desktop_operation_timed_out';
  static const String desktopAdmissionBlocked = 'desktop_admission_blocked';
  static const String desktopProtocolRejected = 'desktop_protocol_rejected';
  static const String browserUploadInvalid = 'browser_upload_invalid';
  static const String browserUploadChanged = 'browser_upload_changed';
  static const String browserUploadTakeoverRequired =
      'browser_upload_takeover_required';
  static const String browserUploadWindowsQualificationRequired =
      'browser_upload_windows_qualification_required';
  static const String popupUnsupported = 'popup_unsupported';
  static const String popupReplayFenced = 'popup_replay_fenced';
  static const String tabLimit = 'tab_limit';
  static const String tabUnknown = 'tab_unknown';
  static const String tabWrongOwner = 'tab_wrong_owner';
  static const String tabStaleReference = 'tab_stale_reference';
  static const String tabInactive = 'tab_inactive';
  static const String tabStaleDialog = 'tab_stale_dialog';
  static const String tabPermitMismatch = 'tab_permit_mismatch';
  static const String tabBufferLimit = 'tab_buffer_limit';
  static const String tabCleanupPending = 'tab_cleanup_pending';
  static const String tabCloseTimedOut = 'tab_close_timed_out';
  static const String tabDialogTimedOut = 'tab_dialog_timed_out';
  static const String tabRetired = 'tab_retired';
  static const String tabGuardRequired = 'tab_guard_required';
  static const String tabGuardInstalledTooLate = 'tab_guard_installed_too_late';
  static const String mediaOwnerBusy = 'media_owner_busy';
  static const String agentSessionBookkeepingTooLarge =
      'agent_session_bookkeeping_too_large';
  static const String agentSkillRevisionConflict =
      'agent_skill_revision_conflict';
  static const String agentSessionSqlFailed = 'agent_session_sql_failed';
  static const String agentSessionInvalidWrite = 'agent_session_invalid_write';
  static const String agentSessionStateTooLarge =
      'agent_session_state_too_large';
  // runtime v2
  static const String agentSessionPersistFailed =
      'agent_session_persist_failed';
  static const String agentRuntimeRunSettled = 'agent_runtime_run_settled';
  static const String agentRuntimeContextMissing =
      'agent_runtime_context_missing';
  static const String workspacePathInvalid = 'workspace_path_invalid';
  static const String workspaceMountUnavailable = 'workspace_mount_unavailable';
  static const String workspaceNotFound = 'workspace_not_found';
  static const String workspaceRevisionConflict = 'workspace_revision_conflict';
  static const String workspaceTooLarge = 'workspace_too_large';
  static const String workspaceIsDirectory = 'workspace_is_directory';
  static const String workspaceBinaryFile = 'workspace_binary_file';
  static const String mcpUnreachable = 'mcp_unreachable';
  static const String mcpAuthFailed = 'mcp_auth_failed';
  static const String mcpProtocolError = 'mcp_protocol_error';
  static const String mcpToolError = 'mcp_tool_error';
  static const String apiSseProtocolViolation = 'api_sse_protocol_violation';
  static const String providerAuthenticationFailed =
      'provider_authentication_failed';
  static const String providerPaymentRequired = 'provider_payment_required';
  static const String providerRateLimited = 'provider_rate_limited';
  static const String providerServiceUnavailable =
      'provider_service_unavailable';
  static const String providerContextLengthExceeded =
      'provider_context_length_exceeded';
  static const String providerContentPolicyViolation =
      'provider_content_policy_violation';
  static const String providerModelNotFound = 'provider_model_not_found';
  static const String providerInvalidRequest = 'provider_invalid_request';
  static const String providerTimeout = 'provider_timeout';
  static const String providerNetworkError = 'provider_network_error';
  static const String providerApiError = 'provider_api_error';
  static const String providerFreeTierExhausted =
      'provider_free_tier_exhausted';
  static const String providerFreeTierBusy = 'provider_free_tier_busy';
  static const String providerFreeTierClientLimit =
      'provider_free_tier_client_limit';
  static const String providerFreeTierNamingLimit =
      'provider_free_tier_naming_limit';
  static const String providerFreeTierAttachmentLimit =
      'provider_free_tier_attachment_limit';
  static const String providerFreeTierBadRequest =
      'provider_free_tier_bad_request';
  static const String providerFreeTierUnavailable =
      'provider_free_tier_unavailable';
  static const String apiUnclassified = 'api_unclassified';
  static const String remoteAccountDeletionPending =
      'remote_account_deletion_pending';
  static const String accountDeletionFailed = 'account_deletion_failed';
  static const String remoteAccountDeletionResponseInvalid =
      'remote_account_deletion_response_invalid';
  static const String remoteAccountDeletionBindingMismatch =
      'remote_account_deletion_binding_mismatch';
  static const String remoteAccountDeletionAuthorizationRequired =
      'remote_account_deletion_authorization_required';
  static const String localAccountDeletionCutoverFailed =
      'local_account_deletion_cutover_failed';
  static const String localAccountDeletionPersistenceUnavailable =
      'local_account_deletion_persistence_unavailable';
  static const String modelCatalogMissingApiKey =
      'model_catalog_missing_api_key';
  static const String modelCatalogProviderErrors =
      'model_catalog_provider_errors';
  static const String syncPushOutcomeUnknown = 'sync_push_outcome_unknown';
  static const String syncPullOutcomeUnknown = 'sync_pull_outcome_unknown';
  static const String subscriptionDeviceRegistrationCheckOutcomeUnknown =
      'subscription_device_registration_check_outcome_unknown';
  static const String subscriptionDeviceRegistrationOutcomeUnknown =
      'subscription_device_registration_outcome_unknown';
  static const String subscriptionDeviceListOutcomeUnknown =
      'subscription_device_list_outcome_unknown';
  static const String subscriptionDeviceDeactivationOutcomeUnknown =
      'subscription_device_deactivation_outcome_unknown';
  static const String subscriptionDeviceTouchOutcomeUnknown =
      'subscription_device_touch_outcome_unknown';
  static const String remoteOperationOutcomeUnknownUnclassified =
      'remote_operation_outcome_unknown_unclassified';
  static const String remoteBlobFailureUnclassified =
      'remote_blob_failure_unclassified';
  static const String remoteBlobSignOutcomeUnknown =
      'remote_blob_sign_outcome_unknown';
  static const String remoteBlobSignRequestRejected =
      'remote_blob_sign_request_rejected';
  static const String remoteBlobSignServiceFailed =
      'remote_blob_sign_service_failed';
  static const String remoteBlobSignContractInvalid =
      'remote_blob_sign_contract_invalid';
  static const String remoteBlobPutConnectOutcomeUnknown =
      'remote_blob_put_connect_outcome_unknown';
  static const String remoteBlobPutSendOutcomeUnknown =
      'remote_blob_put_send_outcome_unknown';
  static const String remoteBlobPutResponseOutcomeUnknown =
      'remote_blob_put_response_outcome_unknown';
  static const String remoteBlobPutHttpTimeoutOutcomeUnknown =
      'remote_blob_put_http_timeout_outcome_unknown';
  static const String remoteBlobPutForbidden = 'remote_blob_put_forbidden';
  static const String remoteBlobPutRateLimited = 'remote_blob_put_rate_limited';
  static const String remoteBlobPutRequestRejected =
      'remote_blob_put_request_rejected';
  static const String remoteBlobPutServiceOutcomeUnknown =
      'remote_blob_put_service_outcome_unknown';
  static const String remoteBlobWireSizeRejected =
      'remote_blob_wire_size_rejected';
  static const String remoteBlobNetworkOutcomeUnknown =
      'remote_blob_network_outcome_unknown';
  static const String settingsModelDecodeFailed =
      'settings_model_decode_failed';
  static const String settingsWebSearchDecodeFailed =
      'settings_web_search_decode_failed';
  static const String settingsTitleGenerationDecodeFailed =
      'settings_title_generation_decode_failed';
  static const String settingsSystemPromptsDecodeFailed =
      'settings_system_prompts_decode_failed';
  static const String settingsChatRetentionDecodeFailed =
      'settings_chat_retention_decode_failed';
  static const String settingsDecodeFailedUnclassified =
      'settings_decode_failed_unclassified';
  static const String settingsModelPullOutcomeUnknown =
      'settings_model_pull_outcome_unknown';
  static const String settingsWebSearchPullOutcomeUnknown =
      'settings_web_search_pull_outcome_unknown';
  static const String settingsTitleGenerationPullOutcomeUnknown =
      'settings_title_generation_pull_outcome_unknown';
  static const String settingsSystemPromptsPullOutcomeUnknown =
      'settings_system_prompts_pull_outcome_unknown';
  static const String settingsChatRetentionPullOutcomeUnknown =
      'settings_chat_retention_pull_outcome_unknown';
  static const String settingsPullOutcomeUnknownUnclassified =
      'settings_pull_outcome_unknown_unclassified';

  /// A crypto worker isolate failed and the payload was too large to redo on
  /// the UI isolate.
  static const String cryptoIsolateUnavailable = 'crypto_isolate_unavailable';
  static const String syncEncryptionFailureUnclassified =
      'sync_encryption_failure_unclassified';
  static const String syncPartitionNotReady = 'sync_partition_not_ready';
  static const String syncGuestPartitionBlocked =
      'sync_guest_partition_blocked';
  static const String syncAuthenticatedSessionMissing =
      'sync_authenticated_session_missing';
  static const String syncIdentityMismatch = 'sync_identity_mismatch';
  static const String syncAppleUnavailable = 'sync_apple_unavailable';
  static const String syncAppleMissingToken = 'sync_apple_missing_token';
  static const String syncAppleMissingSession = 'sync_apple_missing_session';
  static const String syncAppleCancelled = 'sync_apple_cancelled';
  static const String syncAppleAuthorizationFailed =
      'sync_apple_authorization_failed';
  static const String syncAppleFailed = 'sync_apple_failed';
  static const String syncAppleTimedOut = 'sync_apple_timed_out';

  /// Sign-up succeeded but the server withheld a session: the address must be
  /// confirmed through the emailed link before the account can be used.
  static const String authEmailConfirmationRequired =
      'auth_email_confirmation_required';

  /// Sign-in refused because the address has not been confirmed yet
  /// (Supabase `email_not_confirmed`).
  static const String authEmailNotConfirmed = 'auth_email_not_confirmed';
  static const String authFailed = 'auth_failed';
  static const String syncAuthInProgress = 'sync_auth_in_progress';
  static const String syncAuthLaunchFailed = 'sync_auth_launch_failed';
  static const String syncAuthLaunchTimedOut = 'sync_auth_launch_timed_out';
  static const String syncAuthCancelled = 'sync_auth_cancelled';
  static const String syncAuthCallbackTimedOut = 'sync_auth_callback_timed_out';
  static const String syncAuthListenerFailed = 'sync_auth_listener_failed';
  static const String syncAuthCallbackRejected = 'sync_auth_callback_rejected';
  static const String syncAuthExchangeFailed = 'sync_auth_exchange_failed';
  static const String syncConfirmationRequired = 'sync_confirmation_required';
  static const String syncLocalSnapshotSuperseded =
      'sync_local_snapshot_superseded';
  static const String syncServerAckUpdatedAtMissing =
      'sync_server_ack_updated_at_missing';
  static const String pendingIdentityActionIdentityMismatch =
      'pending_identity_action_identity_mismatch';
  static const String pendingIdentityActionSuperseded =
      'pending_identity_action_superseded';
  static const String pendingIdentityActionExpired =
      'pending_identity_action_expired';
  static const String pendingIdentityActionPackageUnavailable =
      'pending_identity_action_package_unavailable';
  static const String pendingIdentityActionResumeFailed =
      'pending_identity_action_resume_failed';
  static const String pendingIdentityApiKeyApplyFailed =
      'pending_identity_api_key_apply_failed';
  static const String attachmentCiphertextPolicyUnclassified =
      'attachment_ciphertext_policy_unclassified';
  static const String agentCronFailureUnclassified =
      'agent_cron_failure_unclassified';
  static const String agentCronSqliteBusy = 'agent_cron_sqlite_busy';
  static const String agentCronSqliteLocked = 'agent_cron_sqlite_locked';
  static const String agentCronSqliteReadOnly = 'agent_cron_sqlite_read_only';
  static const String agentCronSqliteCannotOpen =
      'agent_cron_sqlite_cannot_open';
  static const String agentCronSqliteFull = 'agent_cron_sqlite_full';
  static const String agentCronSqliteIo = 'agent_cron_sqlite_io';
  static const String agentCronSqliteCorrupt = 'agent_cron_sqlite_corrupt';
  static const String agentCronSqliteConstraint =
      'agent_cron_sqlite_constraint';
  static const String agentCronSqliteFailed = 'agent_cron_sqlite_failed';
  static const String agentCronFileAccessDenied =
      'agent_cron_file_access_denied';
  static const String agentCronFileNotFound = 'agent_cron_file_not_found';
  static const String agentCronFileLocked = 'agent_cron_file_locked';
  static const String agentCronFileFull = 'agent_cron_file_full';
  static const String agentCronFileSystemFailed =
      'agent_cron_file_system_failed';
  static const String agentCronProcessLaunchFailed =
      'agent_cron_process_launch_failed';
  static const String agentCronPlatformFailed = 'agent_cron_platform_failed';
  static const String agentCronTimeZoneUnavailable =
      'agent_cron_timezone_unavailable';
  static const String agentCronTimeZoneInvalid = 'agent_cron_timezone_invalid';
  static const String agentCronTimeZoneDstDisabled =
      'agent_cron_timezone_dst_disabled';
  static const String agentCronTypeError = 'agent_cron_type_error';
  static const String agentCronUnsupported = 'agent_cron_unsupported';
  static const String agentCronNativeCleanupUnproved =
      'agent_cron_native_cleanup_unproved';
  static const String agentCronStorageDirectoryUnavailable =
      'agent_cron_storage_directory_unavailable';
  static const String agentCronFileLockSettlementUnknown =
      'agent_cron_file_lock_settlement_unknown';
  static const String agentCronTimedOut = 'agent_cron_timed_out';
  static const String agentCronWorkerStopped = 'agent_cron_worker_stopped';
  static const String agentCronInvalidCommand = 'agent_cron_invalid_command';
  static const String agentRunCancelled = 'agent_run_cancelled';
  static const String agentRunFeedbackPaused = 'agent_run_feedback_paused';
  static const String browserNativeBoundaryUnavailable =
      'browser_native_boundary_unavailable';
  static const String browserNativeSessionMissing =
      'browser_native_session_missing';
  static const String browserNativeInvalidRequest =
      'browser_native_invalid_request';
  static const String browserNativeQueueFull = 'browser_native_queue_full';
  static const String browserNativeDocumentNotReady =
      'browser_native_document_not_ready';
  static const String browserNativeDocumentChanged =
      'browser_native_document_changed';
  static const String browserNativeActionUnknown =
      'browser_native_action_unknown';
  static const String browserNativeReplyInvalid =
      'browser_native_reply_invalid';
  static const String browserNativeCancelled = 'browser_native_cancelled';
  static const String browserNativeActionTimeout =
      'browser_native_action_timeout';
  static const String webEmptyContent = 'empty_content';
  static const String webUrlContainsSecret = 'url_contains_secret';
  static const String webExtractFailed = 'web_extract_failed';
  static const String webRedirectInvalid = 'redirect_invalid';
  static const String webRedirectLimit = 'redirect_limit';
  static const String webRedirectPermissionRequired =
      'redirect_permission_required';
  static const String webUnsupportedContentType = 'unsupported_content_type';
  static const String webPdfTooLarge = 'pdf_too_large';
  static const String webPdfInvalidContent = 'pdf_invalid_content';
  static const String webPageTooLarge = 'page_too_large';
  static const String webBinaryContent = 'binary_content';
  static const String webExtractCacheUnavailable =
      'web_extract_cache_unavailable';
  static const String webDeadlineExceeded = 'deadline_exceeded';
  static const String webInvalidUrl = 'invalid_url';
  static const String webHostUnresolvedOrBlocked = 'host_unresolved_or_blocked';
  static const String webNetworkFailed = 'network_failed';
  static const String webResponseFormatInvalid = 'response_format_invalid';
  static const String webParserFailed = 'parser_failed';
  static const String webCleanupFailed = 'cleanup_failed';
  static const String webHttpNotFound = 'http_not_found';
  static const String webHttpGone = 'http_gone';
  static const String webHttpForbidden = 'http_forbidden';
  static const String webHttpRateLimited = 'http_rate_limited';
  static const String webHttpServerError = 'http_server_error';
  static const String webHttpError = 'http_error';
  static const String webPageNotFound = 'page_not_found';
  static const String webPageError = 'page_error';
  static const String browserNativeFailure = 'browser_native_failure';
  static const String agentBrowserTimedOut = 'agent_browser_timed_out';
  static const String agentBrowserWebViewUpdateRequired =
      'browser_actions_require_webview_update';
  static const String agentBrowserCancelled = 'agent_browser_cancelled';
  static const String agentBrowserDialogPending = 'dialog_pending';
  static const String agentBrowserSessionNotFound =
      'agent_browser_session_not_found';
  static const String agentBrowserActionDraftNotFound =
      'agent_browser_action_draft_not_found';
  static const String agentBrowserEngineUnavailable =
      'agent_browser_engine_unavailable';
  static const String agentBrowserControllerUnavailable =
      'agent_browser_controller_unavailable';
  static const String agentBrowserStartupUnclassified =
      'agent_browser_startup_unclassified';
  static const String agentBrowserInvalidFieldValues =
      'agent_browser_invalid_field_values';
  static const String agentBrowserSessionBusy = 'agent_browser_session_busy';
  static const String agentBrowserRecoveryNotWaiting =
      'agent_browser_recovery_not_waiting';
  static const String agentBrowserPageBridgeUnavailable =
      'agent_browser_page_bridge_unavailable';
  static const String agentBrowserElementNotFound =
      'agent_browser_element_not_found';
  static const String agentBrowserActivationFailed =
      'agent_browser_activation_failed';
  static const String agentBrowserFailureUnclassified =
      'agent_browser_failure_unclassified';
  static const String agentBrowserHostBlockedOrUnresolved =
      'agent_browser_host_blocked_or_unresolved';
  static const String agentBrowserHostResolutionUnclassified =
      'agent_browser_host_resolution_unclassified';
  static const String agentOcrFailureUnclassified =
      'agent_ocr_failure_unclassified';
  static const String agentUiAnnotationFailureUnclassified =
      'agent_ui_annotation_failure_unclassified';
  static const String agentWorkspaceFileNotFound =
      'agent_workspace_file_not_found';
  static const String agentWorkspaceInvalidFileName =
      'agent_workspace_invalid_file_name';
  static const String agentWorkspaceTargetConflict =
      'agent_workspace_target_conflict';
  static const String agentWorkspacePathIsolationFailed =
      'agent_workspace_path_isolation_failed';
  static const String agentCapabilityCancelled = 'agent_capability_cancelled';
  static const String agentChatSettingsUnavailable =
      'agent_chat_settings_unavailable';
  static const String agentDocumentOfficePackageTooLarge =
      'agent_document_office_package_too_large';
  static const String agentDocumentOfficeEntryLimitExceeded =
      'agent_document_office_entry_limit_exceeded';
  static const String agentDocumentOfficeExpansionLimitExceeded =
      'agent_document_office_expansion_limit_exceeded';
  static const String agentModelStreamFailureUnclassified =
      'agent_model_stream_failure_unclassified';
  static const String databaseRestorePreviousDatabaseAvailable =
      'database_restore_previous_database_available';
  static const String databaseRestoreRecoveryUnavailable =
      'database_restore_recovery_unavailable';
  static const String localDataProviderRebuildFailed =
      'local_data_provider_rebuild_failed';
  static const String localDataProviderRebuildTimedOut =
      'local_data_provider_rebuild_timed_out';
  static const String databaseRestoreRecoveryOutcomeUnknown =
      'database_restore_recovery_outcome_unknown';
  static const String databaseEncryptionFailed = 'database_encryption_failed';
  static const String databaseEncryptionFailureUnclassified =
      'database_encryption_failure_unclassified';
  static const String schemaDowngradeBlocked = 'schema_downgrade_blocked';
  static const String schemaMigrationIncomplete = 'schema_migration_incomplete';
  static const String localDataWorkAdmissionBlocked =
      'local_data_work_admission_blocked';
  static const String localDataWorkAdmissionCloseBlocked =
      'local_data_work_admission_close_blocked';
  static const String secureStorageReadFailed = 'secure_storage_read_failed';
  static const String secureStorageReadTimedOut =
      'secure_storage_read_timed_out';
  static const String deviceKeyRecordInvalid = 'device_key_record_invalid';
  static const String deviceKeyVersionUnsupported =
      'device_key_version_unsupported';
  static const String secureStorageFailureUnclassified =
      'secure_storage_failure_unclassified';
  static const String backupEncryptionConfigurationReadFailed =
      'backup_encryption_configuration_read_failed';
  static const String backupEncryptionFailed = 'backup_encryption_failed';
  static const String backupDecryptionFailed = 'backup_decryption_failed';
  static const String backupInvalidSecurityKey = 'backup_invalid_security_key';
  static const String backupCorrupted = 'backup_corrupted';
  static const String backupSizeLimitExceeded = 'backup_size_limit_exceeded';
  static const String backupIncompatibleVersion = 'backup_incompatible_version';
  static const String backupChecksumMismatch = 'backup_checksum_mismatch';
  static const String backupCloudAuthenticationFailed =
      'backup_cloud_authentication_failed';
  static const String backupCloudAuthenticationOutcomeUnknown =
      'backup_cloud_authentication_outcome_unknown';
  static const String backupCloudUploadFailed = 'backup_cloud_upload_failed';
  static const String backupCloudUploadOutcomeUnknown =
      'backup_cloud_upload_outcome_unknown';
  static const String backupCloudDownloadFailed =
      'backup_cloud_download_failed';
  static const String backupCloudDownloadOutcomeUnknown =
      'backup_cloud_download_outcome_unknown';
  static const String backupRemoteDeleteFailed = 'backup_remote_delete_failed';
  static const String backupRemoteDeleteOutcomeUnknown =
      'backup_remote_delete_outcome_unknown';
  static const String backupRemoteListFailed = 'backup_remote_list_failed';
  static const String backupRemoteListOutcomeUnknown =
      'backup_remote_list_outcome_unknown';
  static const String backupInsufficientStorage = 'backup_insufficient_storage';
  static const String backupStorageQuotaOutcomeUnknown =
      'backup_storage_quota_outcome_unknown';
  static const String backupFileAccessDenied = 'backup_file_access_denied';
  static const String backupDatabaseError = 'backup_database_error';
  static const String backupCancelled = 'backup_cancelled';
  static const String backupFailureUnclassified = 'backup_failure_unclassified';
  static const String backupPostInstallFailure = 'backup_post_install_failure';
  static const String backupRestoreFinalizationFailure =
      'backup_restore_finalization_failure';
  static const String legacyImportNoLegacyData = 'legacy_import_no_legacy_data';
  static const String legacyImportExplicitChoiceRequired =
      'legacy_import_explicit_choice_required';
  static const String legacyImportTargetConflict =
      'legacy_import_target_conflict';
  static const String legacyImportBackupConfigurationConflict =
      'legacy_import_backup_configuration_conflict';
  static const String legacyImportUnsupportedFileAssets =
      'legacy_import_unsupported_file_assets';
  static const String legacyImportCompleted = 'legacy_import_completed';
  static const String legacyImportAwaitingSyncConfirmation =
      'legacy_import_awaiting_sync_confirmation';
  static const String legacyImportInstallFailedRolledBack =
      'legacy_import_install_failed_rolled_back';
  static const String legacyImportInstallFailedBlocked =
      'legacy_import_install_failed_blocked';
  static const String chatDiagramInvalidSyntax = 'chat_diagram_invalid_syntax';
  static const String chatDiagramInvalidOutput = 'chat_diagram_invalid_output';
  static const String chatDiagramUpstreamRejected =
      'chat_diagram_upstream_rejected';
  static const String chatDiagramTransportOutcomeUnknown =
      'chat_diagram_transport_outcome_unknown';
  static const String chatDiagramProcessingFailure =
      'chat_diagram_processing_failure';
  static const String connectorContentPermissionNotConfirmed =
      'connector_content_permission_not_confirmed';
  static const String connectorContentInvalidRequest =
      'connector_content_invalid_request';
  static const String connectorContentAccountNotFound =
      'connector_content_account_not_found';
  static const String connectorContentItemNotFound =
      'connector_content_item_not_found';
  static const String connectorContentAccountDisconnected =
      'connector_content_account_disconnected';
  static const String connectorContentUnsupportedProvider =
      'connector_content_unsupported_provider';
  static const String connectorContentUnsupportedItemKind =
      'connector_content_unsupported_item_kind';
  static const String connectorContentUnsupportedMimeType =
      'connector_content_unsupported_mime_type';
  static const String connectorContentMissingProviderHandle =
      'connector_content_missing_provider_handle';
  static const String connectorContentNotConnected =
      'connector_content_not_connected';
  static const String connectorContentScopeMissing =
      'connector_content_scope_missing';
  static const String connectorContentAuthUnavailable =
      'connector_content_auth_unavailable';
  static const String connectorContentTransientNetwork =
      'connector_content_transient_network';
  static const String connectorContentProviderError =
      'connector_content_provider_error';
  static const String connectorContentCancelled = 'connector_content_cancelled';
  static const String connectorGoogleAuthNotConnected =
      'connector_google_auth_not_connected';
  static const String connectorGoogleAuthScopeMissing =
      'connector_google_auth_scope_missing';
  static const String connectorGoogleAuthUserCancelled =
      'connector_google_auth_user_cancelled';
  static const String connectorGoogleAuthUnavailable =
      'connector_google_auth_unavailable';
  static const String connectorGoogleAuthTransientNetwork =
      'connector_google_auth_transient_network';
  static const String connectorGoogleAuthProviderError =
      'connector_google_auth_provider_error';
  static const String connectorGoogleOperationCancelled =
      'connector_google_operation_cancelled';
  static const String connectorMetadataSyncNotConnected =
      'connector_metadata_sync_not_connected';
  static const String connectorMetadataSyncScopeMissing =
      'connector_metadata_sync_scope_missing';
  static const String connectorMetadataSyncAuthUnavailable =
      'connector_metadata_sync_auth_unavailable';
  static const String connectorMetadataSyncTransientNetwork =
      'connector_metadata_sync_transient_network';
  static const String connectorMetadataSyncRateLimited =
      'connector_metadata_sync_rate_limited';
  static const String connectorMetadataSyncApiDisabled =
      'connector_metadata_sync_api_disabled';
  static const String connectorMetadataSyncPermissionDenied =
      'connector_metadata_sync_permission_denied';
  static const String connectorMetadataSyncProviderError =
      'connector_metadata_sync_provider_error';
  static const String connectorMetadataSyncValidationFailed =
      'connector_metadata_sync_validation_failed';
  static const String connectorMetadataSyncCancellationReported =
      'connector_metadata_sync_cancellation_reported';
  static const String connectorMetadataSyncAccountDisconnected =
      'connector_metadata_sync_account_disconnected';
  static const String connectorMetadataSyncFailureUnclassified =
      'connector_metadata_sync_failure_unclassified';
  static const String connectorMetadataSyncCancelled =
      'connector_metadata_sync_cancelled';
  static const String projectFileNotFound = 'project_file_not_found';
  static const String projectFileInvalidName = 'project_file_invalid_name';
  static const String projectFileTargetConflict =
      'project_file_target_conflict';
  static const String projectFileRevisionConflict =
      'project_file_revision_conflict';
  static const String projectFilePathIsolationFailed =
      'project_file_path_isolation_failed';
  static const String supportSubmissionFailed = 'support_submission_failed';
  static const String supportProcessorRejected = 'support_processor_rejected';
  static const String supportSubmissionOutcomeUnknown =
      'support_submission_outcome_unknown';
  static const String supportSubmissionUnclassified =
      'support_submission_unclassified';
  static const String tipJarUnavailable = 'tip_jar_unavailable';
  static const String diagramRenderInvalidSyntax =
      'diagram_render_invalid_syntax';
  static const String diagramRenderInvalidOutput =
      'diagram_render_invalid_output';
  static const String diagramRenderUpstreamRejected =
      'diagram_render_upstream_rejected';
  static const String diagramRenderTransportOutcomeUnknown =
      'diagram_render_transport_outcome_unknown';
  static const String diagramRenderProcessingFailure =
      'diagram_render_processing_failure';
  static const String exportOperationStale = 'export_operation_stale';
  static const String fileImageCompressionFailureUnclassified =
      'file_image_compression_failure_unclassified';
  static const String attachmentCopyIntegrityMismatch =
      'attachment_copy_integrity_mismatch';
  static const String downloadLocationUnavailable =
      'download_location_unavailable';
  static const String downloadTreePermissionRevoked =
      'download_tree_permission_revoked';
  static const String downloadPreferenceFailed = 'download_preference_failed';
  static const String fileSaveSourceUnavailable =
      'file_save_source_unavailable';
  static const String fileSavePermissionDenied = 'file_save_permission_denied';
  static const String fileSaveDestinationOutcomeUnknown =
      'file_save_destination_outcome_unknown';
  static const String fileSaveStagingOutcomeUnknown =
      'file_save_staging_outcome_unknown';
  static const String fileSaveGalleryOutcomeUnknown =
      'file_save_gallery_outcome_unknown';
  static const String urlFetchProxyNotAllowed = 'url_fetch_proxy_not_allowed';
  static const String urlFetchConnectionTargetMismatch =
      'url_fetch_connection_target_mismatch';
  static const String urlFetchNoPublicAddress = 'url_fetch_no_public_address';
  static const String urlFetchTransportUnclassified =
      'url_fetch_transport_unclassified';
  static const String updateInstallerManifestUnverified =
      'update_installer_manifest_unverified';
  static const String updateInstallerUpdatesDisabled =
      'update_installer_updates_disabled';
  static const String updateInstallerFileMissing =
      'update_installer_file_missing';
  static const String updateInstallerSizeMismatch =
      'update_installer_size_mismatch';
  static const String updateInstallerSha256Mismatch =
      'update_installer_sha256_mismatch';
  static const String updateInstallerAuthenticodeInvalid =
      'update_installer_authenticode_invalid';
  static const String updateInstallerPublisherMismatch =
      'update_installer_publisher_mismatch';
  static const String updateInstallerAuthenticodePlatformUnsupported =
      'update_installer_authenticode_platform_unsupported';
  static const String updateInstallerAuthenticodeCheckIncomplete =
      'update_installer_authenticode_check_incomplete';
  static const String updateInstallerAuthenticodeResultUnreadable =
      'update_installer_authenticode_result_unreadable';
  static const String updateInstallerDownloadOriginInvalid =
      'update_installer_download_origin_invalid';
  static const String updateInstallerVerificationUnclassified =
      'update_installer_verification_unclassified';
  static const String storeLaunchRefused = 'store_launch_refused';
  static const String updateManifestKeyMissing = 'update_manifest_key_missing';
  static const String updateManifestKeyInvalid = 'update_manifest_key_invalid';
  static const String updateManifestInvalid = 'update_manifest_invalid';
  static const String updateManifestSignatureAlgorithmInvalid =
      'update_manifest_signature_algorithm_invalid';
  static const String updateManifestSignatureMissing =
      'update_manifest_signature_missing';
  static const String updateManifestSignatureInvalid =
      'update_manifest_signature_invalid';
  static const String updateManifestPayloadInvalid =
      'update_manifest_payload_invalid';
  static const String updateManifestVersionUnsupported =
      'update_manifest_version_unsupported';
  static const String updateManifestVersionInvalid =
      'update_manifest_version_invalid';
  static const String updateManifestNumberInvalid =
      'update_manifest_number_invalid';
  static const String updateManifestSha256Invalid =
      'update_manifest_sha256_invalid';
  static const String updateManifestPublisherInvalid =
      'update_manifest_publisher_invalid';
  static const String updateManifestKillSwitchInvalid =
      'update_manifest_kill_switch_invalid';
  static const String updateDownloadOriginInvalid =
      'update_download_origin_invalid';
  static const String updateManifestOriginInvalid =
      'update_manifest_origin_invalid';
  static const String updateManifestTooLarge = 'update_manifest_too_large';
  static const String updateManifestVersionFieldInvalid =
      'update_manifest_version_field_invalid';
  static const String updateManifestBuildNumberFieldInvalid =
      'update_manifest_build_number_field_invalid';
  static const String updateManifestDownloadUrlFieldInvalid =
      'update_manifest_download_url_field_invalid';
  static const String updateManifestReleaseNotesFieldInvalid =
      'update_manifest_release_notes_field_invalid';
  static const String updateManifestReleaseDateFieldInvalid =
      'update_manifest_release_date_field_invalid';
  static const String updateManifestMinVersionFieldInvalid =
      'update_manifest_min_version_field_invalid';
  static const String updateManifestFileSizeFieldInvalid =
      'update_manifest_file_size_field_invalid';
  static const String updateManifestAndroidVersionFieldInvalid =
      'update_manifest_android_version_field_invalid';
  static const String updateManifestAndroidBuildNumberFieldInvalid =
      'update_manifest_android_build_number_field_invalid';
  static const String updateManifestAndroidMinVersionFieldInvalid =
      'update_manifest_android_min_version_field_invalid';
  static const String updateManifestInstallerSha256FieldInvalid =
      'update_manifest_installer_sha256_field_invalid';
  static const String updateManifestAuthenticodePublisherFieldInvalid =
      'update_manifest_authenticode_publisher_field_invalid';
  static const String updateManifestFailureUnclassified =
      'update_manifest_failure_unclassified';
  static const String privateFileAuthenticationFailed =
      'private_file_authentication_failed';
  static const String privateFileEnvelopeTruncated =
      'private_file_envelope_truncated';
  static const String privateFileEnvelopeTrailingData =
      'private_file_envelope_trailing_data';
  static const String privateFileFormatUnsupported =
      'private_file_format_unsupported';
  static const String privateFileKeyUnavailable =
      'private_file_key_unavailable';
  static const String privateFileSourceChunkTooLarge =
      'private_file_source_chunk_too_large';
  static const String privateFileSourceCancelled =
      'private_file_source_cancelled';
  static const String privateFileBindingInvalid =
      'private_file_binding_invalid';
  static const String privateFileCipherInputInvalid =
      'private_file_cipher_input_invalid';
  static const String privateFileWorkerUnavailable =
      'private_file_worker_unavailable';
  static const String privateFileReadTooLarge = 'private_file_read_too_large';
  static const String privateFileManifestInvalid =
      'private_file_manifest_invalid';
  static const String privateFileOwnerUnavailable =
      'private_file_owner_unavailable';

  /// Anonymous signup cannot follow a confirmation link sent to its
  /// synthetic address.
  static const String anonSignupConfirmationRequired =
      'anon_signup_confirmation_required';

  // runtime v2
  static const String agentModelAuthFailed = 'agent_model_auth_failed';

  // runtime v2
  static const String agentLearningReviewFailed =
      'agent_learning_review_failed';
  static const String agentLearningRetryExhausted =
      'agent_learning_retry_exhausted';
  static const String agentLearningInputCapExceeded =
      'agent_learning_input_cap_exceeded';
  static const String agentLearningContextUnavailable =
      'agent_learning_context_unavailable';
  static const String agentLearningUndoConflict =
      'agent_learning_undo_conflict';
  static const String agentLearningActionUnknown =
      'agent_learning_action_unknown';

  static const String attachmentBlobTruncated = 'attachment_blob_truncated';
  static const String attachmentBlobPathInvalid =
      'attachment_blob_path_invalid';
  static const String attachmentSizeMismatch = 'attachment_size_mismatch';
  static const String attachmentMetadataInvalid = 'attachment_metadata_invalid';
  static const String attachmentDecryptFailed = 'attachment_decrypt_failed';
  static const String attachmentWriteFailed = 'attachment_write_failed';
  static const String attachmentDatabaseFailed = 'attachment_database_failed';
  static const String attachmentDownloadFailed = 'attachment_download_failed';
  static const String attachmentDownloadUnavailable =
      'attachment_download_unavailable';
  static const String attachmentDownloadAuthRequired =
      'attachment_download_auth_required';
  static const String attachmentDownloadOutcomeUnknown =
      'attachment_download_outcome_unknown';
  static const String attachmentDownloadRateLimited =
      'attachment_download_rate_limited';
  static const String attachmentDownloadHttpRejected =
      'attachment_download_http_rejected';
  static const String attachmentDownloadServiceFailed =
      'attachment_download_service_failed';
  static const String attachmentPathInvalid = 'attachment_path_invalid';
}

/// An error with a stable diagnostic category and privacy-safe fields.
mixin LoggableError {
  String get errorCode;

  Map<String, LogValue> get fields => const {};
}

/// Intentional lifetime retirement, distinct from a transport/protocol failure.
/// [reason] must be a fixed, content-free code supplied by the retiring owner.
final class AsyncOperationCancelledException
    with LoggableError
    implements Exception {
  const AsyncOperationCancelledException(this.reason);
  final String reason;

  @override
  String get errorCode => AppErrorCode.asyncOperationCancelled;

  @override
  Map<String, LogValue> get fields => {'reason': LogValue.token(reason)};
}

/// Protected protocol stores preserve FormatException outcomes while sanitizing
/// platform failures. Keep explicit binding retirement typed through that
/// boundary, as with mailbox tombstones, without classifying arbitrary format
/// failures or store errors as cancellation.
final class HermesBindingCancelledException extends FormatException
    with LoggableError
    implements AsyncOperationCancelledException {
  const HermesBindingCancelledException(this.reason)
    : super('operation_cancelled');

  @override
  final String reason;

  @override
  String get errorCode => AppErrorCode.asyncOperationCancelled;

  @override
  Map<String, LogValue> get fields => {'reason': LogValue.token(reason)};
}

/// A terminal hosted mailbox tombstone, distinct from authentication failure.
final class HermesMailboxDeletedException extends FormatException
    with LoggableError {
  const HermesMailboxDeletedException() : super('mailbox_deleted');

  @override
  String get errorCode => AppErrorCode.mailboxDeleted;
}

/// Local readiness is distinct from a connector's credential rejection.
final class HermesRuntimeNotReadyException
    with LoggableError
    implements Exception {
  const HermesRuntimeNotReadyException(this.cause);
  final Object cause;
  @override
  String get errorCode => AppErrorCode.hermesRuntimeNotReady;
  @override
  Map<String, LogValue> get fields => {
    'stage': LogValue.token('runtime_not_ready'),
    'errorRuntimeType': LogValue.errorType(cause),
  };
}

/// Fixed admission steps survive obfuscation and contain no user data.
enum HermesSendAdmissionStage {
  identity,
  partition,
  binding,
  recovery,
  runtimeNotReady,
  lifetime;

  String get token => this == runtimeNotReady ? 'runtime_not_ready' : name;
}

/// Retains the original failure instead of replacing it at the screen boundary.
final class HermesSendAdmissionException
    with LoggableError
    implements Exception {
  const HermesSendAdmissionException(this.stage, this.cause);
  final HermesSendAdmissionStage stage;
  final Object cause;
  @override
  String get errorCode => cause is LoggableError
      ? (cause as LoggableError).errorCode
      : AppErrorCode.hermesSendAdmissionFailed;
  @override
  Map<String, LogValue> get fields => {
    if (cause is LoggableError) ...(cause as LoggableError).fields,
    'stage': LogValue.token(stage.token),
    'errorRuntimeType': LogValue.errorType(
      cause is HermesRuntimeNotReadyException
          ? (cause as HermesRuntimeNotReadyException).cause
          : cause,
    ),
  };
}

/// A system save dialog was dismissed before any output was admitted.
final class DownloadCancelled implements Exception {
  const DownloadCancelled();
}

/// A stored conversation row contains an invalid field.
final class ConversationListFieldsInvalidException
    with LoggableError
    implements Exception {
  const ConversationListFieldsInvalidException();
  @override
  String get errorCode => AppErrorCode.conversationListFieldsInvalid;
}

/// The remote turn ended without a confirmed terminal result.
final class HermesTurnInterruptedException
    with LoggableError
    implements Exception {
  const HermesTurnInterruptedException();
  @override
  String get errorCode => AppErrorCode.hermesTurnInterrupted;
}

/// Push delivery is unavailable for the observed preview outcome.
final class HermesPushUnavailableException
    with LoggableError
    implements Exception {
  const HermesPushUnavailableException();
  @override
  String get errorCode => AppErrorCode.hermesPushUnavailable;
}

/// The conversation could not be tombstoned at the revision that was read.
final class ConversationDeleteRevisionConflict
    with LoggableError
    implements Exception {
  const ConversationDeleteRevisionConflict({
    required this.expectedRevision,
    required this.actualRevision,
    required this.affectedRows,
  });

  final int expectedRevision;
  final int? actualRevision;
  final int affectedRows;

  @override
  String get errorCode => AppErrorCode.conversationDeleteRevisionConflict;

  @override
  Map<String, LogValue> get fields => {
    'expectedRevision': LogValue.number(expectedRevision),
    if (actualRevision case final revision?)
      'actualRevision': LogValue.number(revision),
    'affectedRows': LogValue.count(affectedRows),
  };
}

/// An attempted remote write has no usable identifier for a delete.
final class SyncDeleteIdentityRecoveryRequired
    with LoggableError
    implements Exception {
  const SyncDeleteIdentityRecoveryRequired();

  @override
  String get errorCode => AppErrorCode.syncDeleteIdentityRecoveryRequired;
}
