// SPDX-License-Identifier: MIT
import 'core/config/backend_build_profile.dart';
import 'services/logging/app_logger.dart';
import 'services/logging/log_events.dart';
import 'services/logging/log_fields.dart';

/// Owns the logged outcome of the subscription refresh (for promo access and
/// cross-device sync) at start and on resume. A build without a backend has no
/// subscription to refresh, so it neither asks nor reports a success.
Future<void> syncHomeShellSubscriptionStatus(
  Future<void> Function() syncStatus,
) async {
  if (!BackendBuildProfile.selected.isConfigured) return;
  try {
    await syncStatus();
    AppLogger.instance.event(
      LogEvents.subscriptionStatusSyncOk,
      fields: {
        'operation': LogValue.token('startup_sync'),
        'entityKind': LogValue.token('subscription_status'),
      },
    );
  } catch (e, stackTrace) {
    AppLogger.instance.event(
      LogEvents.subscriptionStatusSyncFailed,
      fields: {
        'operation': LogValue.token('startup_sync'),
        'entityKind': LogValue.token('subscription_status'),
      },
      error: e,
      stackTrace: stackTrace,
      localErrorDetail: true,
    );
  }
}
