// SPDX-License-Identifier: MIT
import 'agent_configuration_snapshot.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/config/theme_provider.dart';
import '../../core/config/theme_preference_format.dart';
import '../../core/local_data/local_data_identity.dart';
import '../backup/backup_scheduler.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../security/app_lock_service.dart';
import '../storage/secure_storage_provider.dart';
import '../subscription/subscription_providers.dart';
import '../sync/sync_providers.dart';
import 'analytics_service.dart';
import 'sentry_service.dart';

/// Emits the once-per-session configuration snapshot and the Sentry plan tag.
///
/// This lives in its own file rather than inline in `main.dart` because
/// assembling it means reading a dozen preference keys and provider values,
/// and the startup sequence should not carry that. It is called from a
/// detached startup step, so nothing here blocks the first frame.
///
/// Every value reaching the log is a boolean or a fixed token by construction —
/// [settingsSnapshotFields] accepts nothing else. No identifier, endpoint,
/// path, model id or content count is read here, and none may be added: the
/// point of the snapshot is to say what *configuration* produced a field
/// report, not what the user has.
///
/// The defaults below mirror the ones the corresponding settings screens use.
/// That duplication is deliberate but load-bearing: if a default changes in one
/// of those screens and not here, the snapshot starts lying about a user it
/// never asked. Keeping it in one function is what makes that checkable.
Future<void> emitSettingsSnapshot({
  required ProviderContainer container,
  required SharedPreferences preferences,
  required LocalDataIdentity identity,
  required AnalyticsService analytics,
  required SentryService sentry,
}) async {
  final status = await container.read(subscriptionStatusProvider.future);
  final plan = planCohortValue(status.planId);
  final syncEnabled = await container.read(syncAuthProvider).isSyncEnabled();
  final backupConfigured = await container
      .read(secureStorageProvider)
      .hasAnyBackupEncryptionConfiguration();
  // This family yields a Future directly, not an AsyncValue, so there is no
  // .future to await on the provider itself.
  final localPreferences = await container.read(
    localDataPreferencesProvider(identity),
  );

  final agentConfiguration = await agentConfigurationSnapshot(container);
  final appLockMode = _readAppLockMode(preferences);
  final themeMode = readSnapshotThemeMode(preferences);

  // Set on Sentry as well as the event: the tag is what makes a crash
  // filterable by cohort, and _safeTagValue re-checks the allowlist there.
  sentry.setTag('plan', plan);

  AppLogger.instance.event(
    LogEvents.settingsSnapshotObserved,
    fields: settingsSnapshotFields(
      sshTargetsConfigured: agentConfiguration['sshTargetsConfigured']!,
      googleConnectorLinked: agentConfiguration['googleConnectorLinked']!,
      mcpServersConfigured: agentConfiguration['mcpServersConfigured']!,
      schedulesActive: agentConfiguration['schedulesActive']!,
      userSkillsPresent: agentConfiguration['userSkillsPresent']!,
      memoryNotesPresent: agentConfiguration['memoryNotesPresent']!,
      browserSignedInSites: agentConfiguration['browserSignedInSites']!,
      tasksOpen: agentConfiguration['tasksOpen']!,
      projectsPresent: agentConfiguration['projectsPresent']!,

      syncEnabled: syncEnabled,
      appLockEnabled: appLockMode != AppLockMode.disabled,
      appLockMode: appLockMode.name,
      lockOnBackground: preferences.getBool('app_lock_on_background') ?? true,
      analyticsEnabled: analytics.isEnabled,
      backupConfigured:
          backupConfigured ||
          hasScheduledBackupConfiguration(preferences, identity),
      scheduledBackupEnabled: readScheduledBackupSettingsForIdentity(
        preferences,
        identity,
      ).enabled,
      agentNotificationsEnabled:
          preferences.getBool('agent_run_notifications_enabled') ?? true,
      agentSemanticMemoryEnabled:
          localPreferences.getBool('agent_semantic_memory_enabled') ?? false,
      themeMode: themeMode.name,
      dynamicColorEnabled:
          preferences.getBool('theme_use_dynamic_color') ?? true,
      plan: plan,
    ),
  );
}

AppLockMode _readAppLockMode(SharedPreferences preferences) {
  final index =
      preferences.getInt('app_lock_mode') ?? AppLockMode.disabled.index;
  return AppLockMode.values[index.clamp(0, AppLockMode.values.length - 1)];
}

/// Resolves the theme with the same codec as the theme provider. A malformed
/// preference is reported as dark in the diagnostic snapshot.
@visibleForTesting
AppThemeMode readSnapshotThemeMode(SharedPreferences preferences) {
  try {
    return AppThemeMode.values.byName(
      ThemePreferenceFormat.read(
        preferences.get(ThemePreferenceFormat.key),
        preferences.get(ThemePreferenceFormat.legacyKey),
        preferences.get(ThemePreferenceFormat.legacyMarker),
      ),
    );
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.settingsPersistFailed,
      fields: {'phase': LogValue.token('snapshot_theme_read')},
      error: error,
      stackTrace: stackTrace,
    );
    return AppThemeMode.dark;
  }
}
