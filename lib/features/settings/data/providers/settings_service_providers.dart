// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../services/analytics/analytics_providers.dart' as analytics;
import '../../../../services/analytics/sentry_service.dart' as sentry;
import '../../../../services/audio/audio_cue_service.dart' as audio;
import '../../../../services/clipboard/rich_clipboard_service.dart'
    as clipboard;
import '../../../../services/logging/log_cleanup_service.dart' as log_cleanup;
import '../../../../services/logging/performance_monitor_service.dart'
    as performance;
import '../../../../services/local_data/legacy_guest_workspace_service.dart'
    as legacy_guest;
import '../../../../services/retention/chat_retention_service.dart'
    as retention;
import '../../../../services/security/app_lock_service.dart' as app_lock;
import '../../../../services/system_tray/system_tray_service.dart' as tray;

export '../../../../services/local_data/legacy_guest_workspace_service.dart'
    show
        LegacyGuestImportOutcome,
        LegacyGuestImportResult,
        LegacyGuestWorkspaceAutomaticImporter,
        LegacyGuestWorkspaceOwnedMirrorResumer,
        LegacyGuestWorkspaceSyncConfirmer,
        LegacyGuestSyncConfirmationOutcome,
        LegacyGuestSyncConfirmationResult,
        LegacyGuestWorkspaceChoice,
        LegacyGuestWorkspaceDetection;

export '../../../../services/logging/log_cleanup_service.dart' show LogStats;
export '../../../../services/clipboard/rich_clipboard_service.dart'
    show RecoveryClipboardCopy;
export '../../../../services/security/app_lock_service.dart'
    show
        AppLockMode,
        AppLockPinUpdateOutcomeUnknownException,
        AppLockPinChangeProof,
        AppLockService,
        AppLockSettings,
        AppLockState;
export '../../../../services/subscription/debug_pro_service.dart'
    show
        AlreadyActiveResult,
        ProGrantedResult,
        TapsRemainingResult,
        VersionTapResult;

/// Feature-local access points for service-backed settings actions.
final appLockServiceProvider = app_lock.appLockServiceProvider;
final recoveryPhraseClipboardProvider = clipboard.richClipboardServiceProvider;
final appLockSettingsProvider = app_lock.appLockSettingsProvider;
final audioCueServiceProvider = audio.audioCueServiceProvider;
final analyticsServiceProvider = analytics.analyticsServiceProvider;
final analyticsEnabledProvider = analytics.analyticsEnabledProvider;
final sentryServiceProvider = sentry.sentryServiceProvider;
final logCleanupServiceProvider = log_cleanup.logCleanupServiceProvider;
final performanceMonitorServiceProvider =
    performance.performanceMonitorServiceProvider;
final legacyGuestWorkspaceDetectionProvider =
    legacy_guest.legacyGuestWorkspaceDetectionProvider;
final legacyGuestWorkspaceCompletedChoiceProvider =
    legacy_guest.legacyGuestWorkspaceCompletedChoiceProvider;
final legacyGuestWorkspaceServiceProvider =
    legacy_guest.legacyGuestWorkspaceServiceProvider;
final legacyGuestWorkspaceAutomaticImporterProvider =
    legacy_guest.legacyGuestWorkspaceAutomaticImporterProvider;
final legacyGuestWorkspaceSyncConfirmerProvider =
    legacy_guest.legacyGuestWorkspaceSyncConfirmerProvider;
final legacyGuestWorkspaceOwnedMirrorResumerProvider =
    legacy_guest.legacyGuestWorkspaceOwnedMirrorResumerProvider;
final chatRetentionServiceProvider = retention.chatRetentionServiceProvider;
final systemTrayServiceProvider = tray.systemTrayServiceProvider;

final settingsSentryLifecycleProvider = Provider<SettingsSentryLifecycle>(
  (_) => const SettingsSentryLifecycle(),
);

/// Thin adapter for the static Sentry shutdown path used after restore.
class SettingsSentryLifecycle {
  const SettingsSentryLifecycle();

  Future<void> flushAndExit() => sentry.SentryService.flushAndExit();
}
