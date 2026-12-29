// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const uiHermesSimpleChoiceObserved = LogEvent(
  LogSubsystem.ui,
  'hermes_simple_choice',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const uiHermesHeaderModeObserved = LogEvent(
  LogSubsystem.ui,
  'hermes_header_mode',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const uiHermesModeCardsObserved = LogEvent(
  LogSubsystem.ui,
  'hermes_mode_cards',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const uiByocErrorObserved = LogEvent(
  LogSubsystem.ui,
  'byoc_error',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiByocBootstrapFailed = LogEvent(
  LogSubsystem.ui,
  'byoc_bootstrap',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiByocBootstrapTimedOut = LogEvent(
  LogSubsystem.ui,
  'byoc_bootstrap',
  LogOutcome.timedOut,
  category: LogCategory.ui,
);
const uiByocRecoveryObserved = LogEvent(
  LogSubsystem.ui,
  'byoc_recovery',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const uiHermesMigrationRemovalObserved = LogEvent(
  LogSubsystem.ui,
  'hermes_migration_removal',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const uiHermesMigrationPreferenceStarted = LogEvent(
  LogSubsystem.ui,
  'hermes_migration_preference',
  LogOutcome.started,
  category: LogCategory.ui,
);

const uiHermesMigrationPreferenceOk = LogEvent(
  LogSubsystem.ui,
  'hermes_migration_preference',
  LogOutcome.ok,
  category: LogCategory.ui,
);

const uiHermesMigrationPreferenceFailed = LogEvent(
  LogSubsystem.ui,
  'hermes_migration_preference',
  LogOutcome.failed,
  category: LogCategory.ui,
);

const uiManualPairPasteBlocked = LogEvent(
  LogSubsystem.ui,
  'manual_pair_paste',
  LogOutcome.blocked,
  category: LogCategory.ui,
);

const uiManualPairCopyObserved = LogEvent(
  LogSubsystem.ui,
  'manual_pair_copy',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const uiManualPairCopyStarted = LogEvent(
  LogSubsystem.ui,
  'manual_pair_copy',
  LogOutcome.started,
  category: LogCategory.ui,
);

const uiManualPairCopyOk = LogEvent(
  LogSubsystem.ui,
  'manual_pair_copy',
  LogOutcome.ok,
  category: LogCategory.ui,
);

const uiManualPairCopyFailed = LogEvent(
  LogSubsystem.ui,
  'manual_pair_copy',
  LogOutcome.failed,
  category: LogCategory.ui,
);

const uiManualPairCopyTimedOut = LogEvent(
  LogSubsystem.ui,
  'manual_pair_copy',
  LogOutcome.timedOut,
  category: LogCategory.ui,
);

const uiManualPairNewCommandObserved = LogEvent(
  LogSubsystem.ui,
  'manual_pair_new_command',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const uiHermesSimpleModeNoticeObserved = LogEvent(
  LogSubsystem.ui,
  'hermes_simple_mode_notice',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const uiHermesSimpleModePreferenceFailed = LogEvent(
  LogSubsystem.ui,
  'hermes_simple_mode_preference',
  LogOutcome.failed,
  category: LogCategory.ui,
);

const uiNotificationOpenStarted = LogEvent(
  LogSubsystem.ui,
  'notification_open',
  LogOutcome.started,
  category: LogCategory.ui,
);
const uiNotificationOpenOk = LogEvent(
  LogSubsystem.ui,
  'notification_open',
  LogOutcome.ok,
  category: LogCategory.ui,
  remote: true,
);
const uiNotificationOpenDegraded = LogEvent(
  LogSubsystem.ui,
  'notification_open',
  LogOutcome.degraded,
  category: LogCategory.ui,
);

const uiNavigationStackObserved = LogEvent(
  LogSubsystem.ui,
  'navigation_stack',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiNavigationLifecycleObserved = LogEvent(
  LogSubsystem.ui,
  'navigation_lifecycle',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiResumeFrameObserved = LogEvent(
  LogSubsystem.ui,
  'resume_frame',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiResumeFrameTimedOut = LogEvent(
  LogSubsystem.ui,
  'resume_frame',
  LogOutcome.timedOut,
  category: LogCategory.ui,
);

const uiSectionUnavailable = LogEvent(
  LogSubsystem.ui,
  'render_section',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiActionFailed = LogEvent(
  LogSubsystem.ui,
  'guarded_action',
  LogOutcome.failed,
  category: LogCategory.general,
);
const uiActionTimedOut = LogEvent(
  LogSubsystem.ui,
  'guarded_action',
  LogOutcome.timedOut,
  category: LogCategory.general,
);

/// A guarded action whose widget left the tree before it finished.
///
/// Deliberately `observed`, not `failed`: the user navigating away during a
/// slow operation is an outcome, not an error, and the action may well have
/// succeeded. Reporting it at ERROR would flood the log with noise on every
/// navigation — in logs that exist to make real failures findable.
const uiActionAbandoned = LogEvent(
  LogSubsystem.ui,
  'guarded_action',
  LogOutcome.observed,
  category: LogCategory.ui,
);

/// A workspace comparison lost its captured account or file authority.
const uiWorkspaceRevisionCompareUnavailable = LogEvent(
  LogSubsystem.ui,
  'workspace_revision_compare',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiPendingIdentityActionRecorded = LogEvent(
  LogSubsystem.ui,
  'pending_identity_action',
  LogOutcome.started,
  category: LogCategory.ui,
);
const uiPendingIdentityActionResumed = LogEvent(
  LogSubsystem.ui,
  'pending_identity_action',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiPendingIdentityActionDropped = LogEvent(
  LogSubsystem.ui,
  'pending_identity_action',
  LogOutcome.cancelled,
  category: LogCategory.ui,
);
const uiContactDeveloperSubmitTimedOut = LogEvent(
  LogSubsystem.ui,
  'contact_developer_submit',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const uiContactDeveloperSubmitFailed = LogEvent(
  LogSubsystem.ui,
  'contact_developer_submit',
  LogOutcome.failed,
  category: LogCategory.general,
);
const uiContactDeveloperLogsDegraded = LogEvent(
  LogSubsystem.ui,
  'contact_developer_logs',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const uiContactDeveloperSubmitDegraded = LogEvent(
  LogSubsystem.ui,
  'contact_developer_submit',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const uiAnonymousSetupStarted = LogEvent(
  LogSubsystem.ui,
  'anonymous_setup',
  LogOutcome.started,
  category: LogCategory.general,
);
const uiAnonymousSetupObserved = LogEvent(
  LogSubsystem.ui,
  'anonymous_setup',
  LogOutcome.observed,
  category: LogCategory.general,
);
const uiAnonymousSetupFailed = LogEvent(
  LogSubsystem.ui,
  'anonymous_setup',
  LogOutcome.failed,
  category: LogCategory.general,
);
const uiAccountRecoveryOk = LogEvent(
  LogSubsystem.ui,
  'account_recovery',
  LogOutcome.ok,
  category: LogCategory.general,
);
const uiRecoveryPhraseConfirmationObserved = LogEvent(
  LogSubsystem.ui,
  'recovery_phrase_confirmation',
  LogOutcome.observed,
  category: LogCategory.general,
);
const uiSyncSettingsObserved = LogEvent(
  LogSubsystem.ui,
  'sync_settings',
  LogOutcome.observed,
  category: LogCategory.general,
);
const uiSyncSettingsTrace = LogEvent(
  LogSubsystem.ui,
  'sync_settings',
  LogOutcome.trace,
  category: LogCategory.general,
);
const uiSyncPassphrasePromptStarted = LogEvent(
  LogSubsystem.ui,
  'sync_passphrase_prompt',
  LogOutcome.started,
  category: LogCategory.general,
);
const uiSyncAuthStarted = LogEvent(
  LogSubsystem.ui,
  'sync_auth',
  LogOutcome.started,
  category: LogCategory.general,
);
const uiSyncAuthObserved = LogEvent(
  LogSubsystem.ui,
  'sync_auth',
  LogOutcome.observed,
  category: LogCategory.general,
);
const uiSyncAuthOk = LogEvent(
  LogSubsystem.ui,
  'sync_auth',
  LogOutcome.ok,
  category: LogCategory.general,
);
const uiSystemPromptEditDegraded = LogEvent(
  LogSubsystem.ui,
  'system_prompt_edit',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiSystemPromptEditObserved = LogEvent(
  LogSubsystem.ui,
  'system_prompt_edit',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiSystemPromptEditOk = LogEvent(
  LogSubsystem.ui,
  'system_prompt_edit',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiSystemPromptEditTrace = LogEvent(
  LogSubsystem.ui,
  'system_prompt_edit',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiSystemPromptEditorLaunchDegraded = LogEvent(
  LogSubsystem.ui,
  'system_prompt_editor_launch',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const uiSystemPromptEditorRouteStarted = LogEvent(
  LogSubsystem.ui,
  'system_prompt_editor_route',
  LogOutcome.started,
  category: LogCategory.ui,
);
const uiSystemPromptEditorLaunchFailed = LogEvent(
  LogSubsystem.ui,
  'system_prompt_editor_launch',
  LogOutcome.failed,
  category: LogCategory.general,
);
const uiNavigationRedirectDegraded = LogEvent(
  LogSubsystem.ui,
  'navigation_redirect',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const uiClipboardCopyFailed = LogEvent(
  LogSubsystem.ui,
  'clipboard_copy',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiRecoveryClipboardExpiryUnavailable = LogEvent(
  LogSubsystem.ui,
  'recovery_clipboard_expiry',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiHelperSettingsTrace = LogEvent(
  LogSubsystem.ui,
  'helper_settings',
  LogOutcome.trace,
  category: LogCategory.general,
);
const uiHelperSettingsDegraded = LogEvent(
  LogSubsystem.ui,
  'helper_settings',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const uiHelperSettingsMigrationOk = LogEvent(
  LogSubsystem.ui,
  'helper_settings_migration',
  LogOutcome.ok,
  category: LogCategory.general,
);
const uiPrivacySettingsObserved = LogEvent(
  LogSubsystem.ui,
  'privacy_settings',
  LogOutcome.observed,
  category: LogCategory.general,
);
const uiPrivacySettingBlocked = LogEvent(
  LogSubsystem.ui,
  'privacy_setting',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const uiAudioCueInitializationObserved = LogEvent(
  LogSubsystem.ui,
  'audio_cue_initialization',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiAudioCueInitializationFailed = LogEvent(
  LogSubsystem.ui,
  'audio_cue_initialization',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiAudioCueTrace = LogEvent(
  LogSubsystem.ui,
  'audio_cue',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiAudioCueSettingFailed = LogEvent(
  LogSubsystem.ui,
  'audio_cue_setting',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiAudioCueCacheOk = LogEvent(
  LogSubsystem.ui,
  'audio_cue_cache',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiAudioCueCacheTrace = LogEvent(
  LogSubsystem.ui,
  'audio_cue_cache',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiBackgroundStreamingObserved = LogEvent(
  LogSubsystem.ui,
  'background_streaming',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiForegroundStreamingServiceOk = LogEvent(
  LogSubsystem.ui,
  'foreground_streaming_service',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiForegroundStreamingServiceFailed = LogEvent(
  LogSubsystem.ui,
  'foreground_streaming_service',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiCompletionNotificationTrace = LogEvent(
  LogSubsystem.ui,
  'completion_notification',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiCompletionNotificationBlocked = LogEvent(
  LogSubsystem.ui,
  'completion_notification',
  LogOutcome.blocked,
  category: LogCategory.ui,
);
const uiCompletionNotificationFailed = LogEvent(
  LogSubsystem.ui,
  'completion_notification',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiNotificationActionObserved = LogEvent(
  LogSubsystem.ui,
  'notification_action',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiDeepLinkObserved = LogEvent(
  LogSubsystem.ui,
  'deep_link',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiDeepLinkReceiveFailed = LogEvent(
  LogSubsystem.ui,
  'deep_link_receive',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiDeepLinkInitializationOk = LogEvent(
  LogSubsystem.ui,
  'deep_link_initialization',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiDeepLinkInitializationFailed = LogEvent(
  LogSubsystem.ui,
  'deep_link_initialization',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiDeepLinkSchemeRegistrationOk = LogEvent(
  LogSubsystem.ui,
  'deep_link_scheme_registration',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiDeepLinkSchemeRegistrationFailed = LogEvent(
  LogSubsystem.ui,
  'deep_link_scheme_registration',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiDiagramCacheTrace = LogEvent(
  LogSubsystem.ui,
  'diagram_cache',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiDiagramCacheDegraded = LogEvent(
  LogSubsystem.ui,
  'diagram_cache',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiDiagramCacheOk = LogEvent(
  LogSubsystem.ui,
  'diagram_cache',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiDiagramRenderTrace = LogEvent(
  LogSubsystem.ui,
  'diagram_render',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiDiagramProcessingDegraded = LogEvent(
  LogSubsystem.ui,
  'diagram_processing',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiUpdateCheckTrace = LogEvent(
  LogSubsystem.ui,
  'update_check',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiUpdateCheckStarted = LogEvent(
  LogSubsystem.ui,
  'update_check',
  LogOutcome.started,
  category: LogCategory.ui,
);
const uiUpdateCheckObserved = LogEvent(
  LogSubsystem.ui,
  'update_check',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiUpdateCheckFailed = LogEvent(
  LogSubsystem.ui,
  'update_check',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiUpdateDownloadStarted = LogEvent(
  LogSubsystem.ui,
  'update_download',
  LogOutcome.started,
  category: LogCategory.ui,
);
const uiUpdateDownloadOk = LogEvent(
  LogSubsystem.ui,
  'update_download',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiUpdateDownloadFailed = LogEvent(
  LogSubsystem.ui,
  'update_download',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiUpdateCleanupDegraded = LogEvent(
  LogSubsystem.ui,
  'update_cleanup',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiUpdateInstallerStarted = LogEvent(
  LogSubsystem.ui,
  'update_installer',
  LogOutcome.started,
  category: LogCategory.ui,
);
const uiUpdateInstallerFailed = LogEvent(
  LogSubsystem.ui,
  'update_installer',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiStoreLaunchStarted = LogEvent(
  LogSubsystem.ui,
  'store_launch',
  LogOutcome.started,
  category: LogCategory.ui,
);
const uiStoreLaunchFailed = LogEvent(
  LogSubsystem.ui,
  'store_launch',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiUpdateVersionSkippedObserved = LogEvent(
  LogSubsystem.ui,
  'update_version_skipped',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiUpdateVersionComparisonDegraded = LogEvent(
  LogSubsystem.ui,
  'update_version_comparison',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiWindowInitializationTrace = LogEvent(
  LogSubsystem.ui,
  'window_initialization',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiWindowEffectOk = LogEvent(
  LogSubsystem.ui,
  'window_effect',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiWindowEffectDegraded = LogEvent(
  LogSubsystem.ui,
  'window_effect',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiWindowStateTrace = LogEvent(
  LogSubsystem.ui,
  'window_state',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiWindowStateObserved = LogEvent(
  LogSubsystem.ui,
  'window_state',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiWindowStateDegraded = LogEvent(
  LogSubsystem.ui,
  'window_state',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiWindowCloseStarted = LogEvent(
  LogSubsystem.ui,
  'window_close',
  LogOutcome.started,
  category: LogCategory.ui,
);
const uiWindowCloseTrace = LogEvent(
  LogSubsystem.ui,
  'window_close',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiWindowCloseObserved = LogEvent(
  LogSubsystem.ui,
  'window_close',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiWindowCloseFailed = LogEvent(
  LogSubsystem.ui,
  'window_close',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiFrameworkErrorFailed = LogEvent(
  LogSubsystem.ui,
  'framework_error',
  LogOutcome.failed,
  category: LogCategory.general,
);
const uiPlatformErrorFailed = LogEvent(
  LogSubsystem.ui,
  'platform_error',
  LogOutcome.failed,
  category: LogCategory.general,
);
const uiZoneErrorFailed = LogEvent(
  LogSubsystem.ui,
  'zone_error',
  LogOutcome.failed,
  category: LogCategory.general,
);
const uiExpectedNonCrashDegraded = LogEvent(
  LogSubsystem.ui,
  'expected_non_crash',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const uiStartupUpdateCheckFailed = LogEvent(
  LogSubsystem.ui,
  'startup_update_check',
  LogOutcome.failed,
  category: LogCategory.general,
);
const uiOnboardingStatusFailed = LogEvent(
  LogSubsystem.ui,
  'onboarding_status',
  LogOutcome.failed,
  category: LogCategory.general,
);

const uiSystemTrayInitializeTrace = LogEvent(
  LogSubsystem.ui,
  'system_tray_initialize',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiSystemTrayInitializeOk = LogEvent(
  LogSubsystem.ui,
  'system_tray_initialize',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiSystemTrayInitializeFailed = LogEvent(
  LogSubsystem.ui,
  'system_tray_initialize',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiSystemTrayPreferenceLoadTrace = LogEvent(
  LogSubsystem.ui,
  'system_tray_preference_load',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiSystemTrayPreferenceSetObserved = LogEvent(
  LogSubsystem.ui,
  'system_tray_preference_set',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiSystemTrayIconResolveTrace = LogEvent(
  LogSubsystem.ui,
  'system_tray_icon_resolve',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiSystemTrayIconRemoveTrace = LogEvent(
  LogSubsystem.ui,
  'system_tray_icon_remove',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiSystemTrayIconRemoveOk = LogEvent(
  LogSubsystem.ui,
  'system_tray_icon_remove',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiSystemTrayIconRemoveFailed = LogEvent(
  LogSubsystem.ui,
  'system_tray_icon_remove',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiSystemTrayCloseRequestObserved = LogEvent(
  LogSubsystem.ui,
  'system_tray_close_request',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiSystemTrayCloseRequestTrace = LogEvent(
  LogSubsystem.ui,
  'system_tray_close_request',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiSystemTrayWindowHideTrace = LogEvent(
  LogSubsystem.ui,
  'system_tray_window_hide',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiSystemTrayWindowHideOk = LogEvent(
  LogSubsystem.ui,
  'system_tray_window_hide',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiSystemTrayWindowHideFailed = LogEvent(
  LogSubsystem.ui,
  'system_tray_window_hide',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiSystemTrayWindowShowTrace = LogEvent(
  LogSubsystem.ui,
  'system_tray_window_show',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiSystemTrayWindowShowOk = LogEvent(
  LogSubsystem.ui,
  'system_tray_window_show',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiSystemTrayWindowShowFailed = LogEvent(
  LogSubsystem.ui,
  'system_tray_window_show',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiSystemTrayQuitStarted = LogEvent(
  LogSubsystem.ui,
  'system_tray_quit',
  LogOutcome.started,
  category: LogCategory.ui,
);
const uiSystemTrayQuitDegraded = LogEvent(
  LogSubsystem.ui,
  'system_tray_quit',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiSystemTrayIconShowTrace = LogEvent(
  LogSubsystem.ui,
  'system_tray_icon_show',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiSystemTrayIconShowOk = LogEvent(
  LogSubsystem.ui,
  'system_tray_icon_show',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiSystemTrayIconShowFailed = LogEvent(
  LogSubsystem.ui,
  'system_tray_icon_show',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiSystemTrayIconClickTrace = LogEvent(
  LogSubsystem.ui,
  'system_tray_icon_click',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiSystemTrayMenuActionObserved = LogEvent(
  LogSubsystem.ui,
  'system_tray_menu_action',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiRecordingStateStreamDegraded = LogEvent(
  LogSubsystem.ui,
  'recording_state_stream',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiRecordingInterruptionDegraded = LogEvent(
  LogSubsystem.ui,
  'recording_interruption',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiRecordingDiscardDegraded = LogEvent(
  LogSubsystem.ui,
  'recording_discard',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiRecordingStartTrace = LogEvent(
  LogSubsystem.ui,
  'recording_start',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiRecordingStartBlocked = LogEvent(
  LogSubsystem.ui,
  'recording_start',
  LogOutcome.blocked,
  category: LogCategory.ui,
);
const uiRecordingStarted = LogEvent(
  LogSubsystem.ui,
  'recording',
  LogOutcome.started,
  category: LogCategory.ui,
);
const uiRecordingObserved = LogEvent(
  LogSubsystem.ui,
  'recording',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiRecordingStartFailed = LogEvent(
  LogSubsystem.ui,
  'recording_start',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiRecordingStopTrace = LogEvent(
  LogSubsystem.ui,
  'recording_stop',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiRecordingStopOk = LogEvent(
  LogSubsystem.ui,
  'recording_stop',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiRecordingStopDegraded = LogEvent(
  LogSubsystem.ui,
  'recording_stop',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiRecordingStopFailed = LogEvent(
  LogSubsystem.ui,
  'recording_stop',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiRecordingCancelObserved = LogEvent(
  LogSubsystem.ui,
  'recording_cancel',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiRecordingCancelDegraded = LogEvent(
  LogSubsystem.ui,
  'recording_cancel',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiCloudSpeechGenerateObserved = LogEvent(
  LogSubsystem.ui,
  'cloud_speech_generate',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiCloudSpeechGenerateStarted = LogEvent(
  LogSubsystem.ui,
  'cloud_speech_generate',
  LogOutcome.started,
  category: LogCategory.ui,
);
const uiCloudSpeechGenerateBlocked = LogEvent(
  LogSubsystem.ui,
  'cloud_speech_generate',
  LogOutcome.blocked,
  category: LogCategory.ui,
);
const uiCloudSpeechGenerateDegraded = LogEvent(
  LogSubsystem.ui,
  'cloud_speech_generate',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiCloudSpeechGenerateOk = LogEvent(
  LogSubsystem.ui,
  'cloud_speech_generate',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiCloudSpeechGenerateFailed = LogEvent(
  LogSubsystem.ui,
  'cloud_speech_generate',
  LogOutcome.failed,
  category: LogCategory.ui,
);
const uiSpeechCacheObserved = LogEvent(
  LogSubsystem.ui,
  'speech_cache',
  LogOutcome.observed,
  category: LogCategory.ui,
);
const uiSpeechCacheTrace = LogEvent(
  LogSubsystem.ui,
  'speech_cache',
  LogOutcome.trace,
  category: LogCategory.ui,
);
const uiSpeechCacheStoreOk = LogEvent(
  LogSubsystem.ui,
  'speech_cache_store',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiSpeechCacheEvictOk = LogEvent(
  LogSubsystem.ui,
  'speech_cache_evict',
  LogOutcome.ok,
  category: LogCategory.ui,
);
const uiSpeechCacheEvictDegraded = LogEvent(
  LogSubsystem.ui,
  'speech_cache_evict',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiDeviceSpeechStarted = LogEvent(
  LogSubsystem.ui,
  'device_speech',
  LogOutcome.started,
  category: LogCategory.ui,
);
const uiDeviceSpeechDegraded = LogEvent(
  LogSubsystem.ui,
  'device_speech',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiDeviceSpeechInitDegraded = LogEvent(
  LogSubsystem.ui,
  'device_speech_init',
  LogOutcome.degraded,
  category: LogCategory.ui,
);

/// A diagram cache LRU touch could not be recorded.
const uiDiagramCacheTouchTrace = LogEvent(
  LogSubsystem.ui,
  'diagram_cache_touch',
  LogOutcome.trace,
  category: LogCategory.ui,
);

/// A recorder subscription, controller, or platform recorder resource could
/// not be released.
const uiRecordingResourceCleanupDegraded = LogEvent(
  LogSubsystem.ui,
  'recording_resource_cleanup',
  LogOutcome.degraded,
  category: LogCategory.ui,
);

/// A TTS cache LRU touch could not be recorded.
const uiSpeechCacheTouchTrace = LogEvent(
  LogSubsystem.ui,
  'speech_cache_touch',
  LogOutcome.trace,
  category: LogCategory.ui,
);

const uiNotificationPermissionStarted = LogEvent(
  LogSubsystem.ui,
  'notification_permission',
  LogOutcome.started,
  category: LogCategory.ui,
);
const uiNotificationPermissionDegraded = LogEvent(
  LogSubsystem.ui,
  'notification_permission',
  LogOutcome.degraded,
  category: LogCategory.ui,
);
const uiNotificationPermissionTimedOut = LogEvent(
  LogSubsystem.ui,
  'notification_permission',
  LogOutcome.timedOut,
  category: LogCategory.ui,
);

/// The OS notification permission state was resolved; fields carry the state,
/// not the prompt's content.
const uiNotificationPermissionObserved = LogEvent(
  LogSubsystem.ui,
  'notification_permission',
  LogOutcome.observed,
  category: LogCategory.ui,
);

/// The OS refused notification permission, so every later delivery is a no-op.
const uiNotificationPermissionBlocked = LogEvent(
  LogSubsystem.ui,
  'notification_permission',
  LogOutcome.blocked,
  category: LogCategory.ui,
);

/// A notification was handed to the OS successfully.
const uiNotificationDeliveryOk = LogEvent(
  LogSubsystem.ui,
  'notification_delivery',
  LogOutcome.ok,
  category: LogCategory.ui,
);

/// A notification could not be handed to the OS; fields carry the sanitized
/// reason, never the notification's content.
const uiNotificationDeliveryDegraded = LogEvent(
  LogSubsystem.ui,
  'notification_delivery',
  LogOutcome.degraded,
  category: LogCategory.ui,
);

const uiHermesTransientNoticeBlocked = LogEvent(
  LogSubsystem.ui,
  'hermes_transient_notice',
  LogOutcome.blocked,
  category: LogCategory.ui,
);

const uiNotificationStringsTrace = LogEvent(
  LogSubsystem.ui,
  'notification_strings',
  LogOutcome.trace,
  category: LogCategory.ui,
);

const uiNotificationStringsDegraded = LogEvent(
  LogSubsystem.ui,
  'notification_strings',
  LogOutcome.degraded,
  category: LogCategory.ui,
);

const uiHomePreferenceCleanupStarted = LogEvent(
  LogSubsystem.ui,
  'home_preference_cleanup',
  LogOutcome.started,
  category: LogCategory.ui,
);

const uiHomePreferenceCleanupOk = LogEvent(
  LogSubsystem.ui,
  'home_preference_cleanup',
  LogOutcome.ok,
  category: LogCategory.ui,
);

const uiHomePreferenceCleanupFailed = LogEvent(
  LogSubsystem.ui,
  'home_preference_cleanup',
  LogOutcome.failed,
  category: LogCategory.ui,
);

const uiHomePreferenceCleanupTimedOut = LogEvent(
  LogSubsystem.ui,
  'home_preference_cleanup',
  LogOutcome.timedOut,
  category: LogCategory.ui,
);

const uiHermesSetupCopyFailed = LogEvent(
  LogSubsystem.ui,
  'hermes_setup_copy',
  LogOutcome.failed,
  category: LogCategory.ui,
);

const uiOnboardingFinishStarted = LogEvent(
  LogSubsystem.ui,
  'onboarding_finish',
  LogOutcome.started,
  category: LogCategory.ui,
);

const uiOnboardingFinishOk = LogEvent(
  LogSubsystem.ui,
  'onboarding_finish',
  LogOutcome.ok,
  category: LogCategory.ui,
);

const uiOnboardingFinishTimedOut = LogEvent(
  LogSubsystem.ui,
  'onboarding_finish',
  LogOutcome.timedOut,
  category: LogCategory.ui,
);

/// Every event declared in this library, in declaration order.
const uiImageRenderDegraded = LogEvent(
  LogSubsystem.ui,
  'image_render',
  LogOutcome.degraded,
  category: LogCategory.ui,
);

const uiAsyncDependencyDegraded = LogEvent(
  LogSubsystem.ui,
  'async_dependency',
  LogOutcome.degraded,
  category: LogCategory.ui,
);

const uiSshStreamDegraded = LogEvent(
  LogSubsystem.ui,
  'ssh_stream',
  LogOutcome.degraded,
  category: LogCategory.ui,
);

const uiThemeCaptureDegraded = LogEvent(
  LogSubsystem.ui,
  'theme_capture',
  LogOutcome.degraded,
  category: LogCategory.ui,
);

const uiOnboardingStatusTimedOut = LogEvent(
  LogSubsystem.ui,
  'onboarding_status',
  LogOutcome.timedOut,
  category: LogCategory.ui,
);

const uiOnboardingChoiceObserved = LogEvent(
  LogSubsystem.ui,
  'onboarding_choice',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const uiOnboardingChoiceOk = LogEvent(
  LogSubsystem.ui,
  'onboarding_choice',
  LogOutcome.ok,
  category: LogCategory.ui,
);

const uiOnboardingChoiceCancelled = LogEvent(
  LogSubsystem.ui,
  'onboarding_choice',
  LogOutcome.cancelled,
  category: LogCategory.ui,
);

const uiOnboardingStartObserved = LogEvent(
  LogSubsystem.ui,
  'onboarding_start',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const uiOnboardingStartDegraded = LogEvent(
  LogSubsystem.ui,
  'onboarding_start',
  LogOutcome.degraded,
  category: LogCategory.ui,
);

const uiEvents = <LogEvent>[
  uiHermesMigrationRemovalObserved,
  uiHermesMigrationPreferenceStarted,
  uiHermesMigrationPreferenceOk,
  uiHermesMigrationPreferenceFailed,
  uiManualPairPasteBlocked,
  uiOnboardingChoiceObserved,
  uiOnboardingChoiceOk,
  uiOnboardingChoiceCancelled,
  uiOnboardingStartObserved,
  uiOnboardingStartDegraded,

  uiManualPairCopyObserved,
  uiManualPairCopyStarted,
  uiManualPairCopyOk,
  uiManualPairCopyFailed,
  uiManualPairCopyTimedOut,
  uiManualPairNewCommandObserved,

  uiHermesSimpleChoiceObserved,
  uiHermesHeaderModeObserved,
  uiHermesModeCardsObserved,
  uiHermesSimpleModeNoticeObserved,
  uiHermesSimpleModePreferenceFailed,
  uiImageRenderDegraded,
  uiAsyncDependencyDegraded,
  uiSshStreamDegraded,
  uiThemeCaptureDegraded,
  uiOnboardingStatusTimedOut,

  uiNotificationOpenStarted,
  uiNotificationOpenOk,
  uiNotificationOpenDegraded,
  uiNavigationStackObserved,
  uiNavigationLifecycleObserved,
  uiResumeFrameObserved,
  uiResumeFrameTimedOut,
  uiSectionUnavailable,
  uiActionFailed,
  uiActionTimedOut,
  uiActionAbandoned,
  uiWorkspaceRevisionCompareUnavailable,
  uiPendingIdentityActionRecorded,
  uiPendingIdentityActionResumed,
  uiPendingIdentityActionDropped,
  uiContactDeveloperSubmitTimedOut,
  uiContactDeveloperSubmitFailed,
  uiContactDeveloperLogsDegraded,
  uiContactDeveloperSubmitDegraded,
  uiAnonymousSetupStarted,
  uiAnonymousSetupObserved,
  uiAnonymousSetupFailed,
  uiAccountRecoveryOk,
  uiRecoveryPhraseConfirmationObserved,
  uiSyncSettingsObserved,
  uiSyncSettingsTrace,
  uiSyncPassphrasePromptStarted,
  uiSyncAuthStarted,
  uiSyncAuthObserved,
  uiSyncAuthOk,
  uiSystemPromptEditDegraded,
  uiSystemPromptEditObserved,
  uiSystemPromptEditOk,
  uiSystemPromptEditTrace,
  uiSystemPromptEditorLaunchDegraded,
  uiSystemPromptEditorRouteStarted,
  uiSystemPromptEditorLaunchFailed,
  uiNavigationRedirectDegraded,
  uiSystemTrayInitializeTrace,
  uiSystemTrayInitializeOk,
  uiSystemTrayInitializeFailed,
  uiSystemTrayPreferenceLoadTrace,
  uiSystemTrayPreferenceSetObserved,
  uiSystemTrayIconResolveTrace,
  uiSystemTrayIconRemoveTrace,
  uiSystemTrayIconRemoveOk,
  uiSystemTrayIconRemoveFailed,
  uiSystemTrayCloseRequestObserved,
  uiSystemTrayCloseRequestTrace,
  uiSystemTrayWindowHideTrace,
  uiSystemTrayWindowHideOk,
  uiSystemTrayWindowHideFailed,
  uiSystemTrayWindowShowTrace,
  uiSystemTrayWindowShowOk,
  uiSystemTrayWindowShowFailed,
  uiSystemTrayQuitStarted,
  uiSystemTrayQuitDegraded,
  uiSystemTrayIconShowTrace,
  uiSystemTrayIconShowOk,
  uiSystemTrayIconShowFailed,
  uiSystemTrayIconClickTrace,
  uiSystemTrayMenuActionObserved,
  uiRecordingStateStreamDegraded,
  uiRecordingInterruptionDegraded,
  uiRecordingDiscardDegraded,
  uiRecordingStartTrace,
  uiRecordingStartBlocked,
  uiRecordingStarted,
  uiRecordingObserved,
  uiRecordingStartFailed,
  uiRecordingStopTrace,
  uiRecordingStopOk,
  uiRecordingStopDegraded,
  uiRecordingStopFailed,
  uiRecordingCancelObserved,
  uiRecordingCancelDegraded,
  uiCloudSpeechGenerateObserved,
  uiCloudSpeechGenerateStarted,
  uiCloudSpeechGenerateBlocked,
  uiCloudSpeechGenerateDegraded,
  uiCloudSpeechGenerateOk,
  uiCloudSpeechGenerateFailed,
  uiSpeechCacheObserved,
  uiSpeechCacheTrace,
  uiSpeechCacheStoreOk,
  uiSpeechCacheEvictOk,
  uiSpeechCacheEvictDegraded,
  uiDeviceSpeechStarted,
  uiDeviceSpeechDegraded,
  uiDeviceSpeechInitDegraded,
  uiClipboardCopyFailed,
  uiRecoveryClipboardExpiryUnavailable,
  uiHelperSettingsTrace,
  uiHelperSettingsDegraded,
  uiHelperSettingsMigrationOk,
  uiPrivacySettingsObserved,
  uiPrivacySettingBlocked,
  uiAudioCueInitializationObserved,
  uiAudioCueInitializationFailed,
  uiAudioCueTrace,
  uiAudioCueSettingFailed,
  uiAudioCueCacheOk,
  uiAudioCueCacheTrace,
  uiBackgroundStreamingObserved,
  uiForegroundStreamingServiceOk,
  uiForegroundStreamingServiceFailed,
  uiCompletionNotificationTrace,
  uiCompletionNotificationBlocked,
  uiCompletionNotificationFailed,
  uiNotificationActionObserved,
  uiDeepLinkObserved,
  uiDeepLinkReceiveFailed,
  uiDeepLinkInitializationOk,
  uiDeepLinkInitializationFailed,
  uiDeepLinkSchemeRegistrationOk,
  uiDeepLinkSchemeRegistrationFailed,
  uiDiagramCacheTrace,
  uiDiagramCacheDegraded,
  uiDiagramCacheOk,
  uiDiagramRenderTrace,
  uiDiagramProcessingDegraded,
  uiUpdateCheckTrace,
  uiUpdateCheckStarted,
  uiUpdateCheckObserved,
  uiUpdateCheckFailed,
  uiUpdateDownloadStarted,
  uiUpdateDownloadOk,
  uiUpdateDownloadFailed,
  uiUpdateCleanupDegraded,
  uiUpdateInstallerStarted,
  uiUpdateInstallerFailed,
  uiStoreLaunchStarted,
  uiStoreLaunchFailed,
  uiUpdateVersionSkippedObserved,
  uiUpdateVersionComparisonDegraded,
  uiWindowInitializationTrace,
  uiWindowEffectOk,
  uiWindowEffectDegraded,
  uiWindowStateTrace,
  uiWindowStateObserved,
  uiWindowStateDegraded,
  uiWindowCloseStarted,
  uiWindowCloseTrace,
  uiWindowCloseObserved,
  uiWindowCloseFailed,
  uiFrameworkErrorFailed,
  uiPlatformErrorFailed,
  uiZoneErrorFailed,
  uiExpectedNonCrashDegraded,
  uiStartupUpdateCheckFailed,
  uiOnboardingStatusFailed,
  uiDiagramCacheTouchTrace,
  uiRecordingResourceCleanupDegraded,
  uiSpeechCacheTouchTrace,
  uiNotificationPermissionStarted,
  uiNotificationPermissionDegraded,
  uiNotificationPermissionTimedOut,
  uiNotificationPermissionObserved,
  uiNotificationPermissionBlocked,
  uiNotificationDeliveryOk,
  uiNotificationDeliveryDegraded,
  uiHermesTransientNoticeBlocked,
  uiNotificationStringsTrace,
  uiNotificationStringsDegraded,
  uiHomePreferenceCleanupStarted,
  uiHomePreferenceCleanupOk,
  uiHomePreferenceCleanupFailed,
  uiHomePreferenceCleanupTimedOut,
  uiHermesSetupCopyFailed,
  uiOnboardingFinishStarted,
  uiOnboardingFinishOk,
  uiOnboardingFinishTimedOut,
  uiByocErrorObserved,
  uiByocBootstrapFailed,
  uiByocBootstrapTimedOut,
  uiByocRecoveryObserved,
];
