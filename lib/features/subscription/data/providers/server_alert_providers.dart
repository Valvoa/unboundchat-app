// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/errors/exceptions.dart';
import 'cloud_providers.dart';
import '../../../../core/config/paywall_copy.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/notifications/server_alert_settings.dart';

export '../../../../services/subscription/premium_features.dart'
    show PremiumFeature;

final serverAlertsPaidProvider = Provider<bool>(
  (ref) =>
      ref.watch(cloudPlanProvider).asData?.value.plan == CloudCurrentPlan.paid,
);

/// Server-down alerts stay hidden until paid grants and alert delivery work
/// end to end in production (relay `CLOUD_PLAN_ENFORCEMENT` is `off` for
/// 1.5.178). A setting that changes nothing would mislead paying users.
final cloudPlansLiveProvider = Provider<bool>((ref) => false);

final serverAlertsVisibleProvider = Provider<bool>((ref) {
  final live = ref.watch(cloudPlansLiveProvider);
  final paid = ref.watch(serverAlertsPaidProvider);
  final visible = live && (paid || PaywallCopy.showPaidFeatureReminders);
  AppLogger.instance.event(
    LogEvents.apiServerAlertStarted,
    fields: {
      'operation': LogValue.token('settings_visibility'),
      'live': LogValue.flag(live),
      'paid': LogValue.flag(paid),
      'visible': LogValue.flag(visible),
    },
  );
  return visible;
});

final serverAlertSettingsProvider = Provider<ServerAlertSettings>(
  (ref) => ServerAlertSettings(identity: ref.watch(localDataIdentityProvider)),
);

final serverAlertsEnabledProvider =
    AsyncNotifierProvider<ServerAlertsEnabled, bool>(ServerAlertsEnabled.new);

class ServerAlertsEnabled extends AsyncNotifier<bool> {
  @override
  Future<bool> build() async {
    final watch = Stopwatch()..start();
    _log('started');
    try {
      final settings = await ref.watch(serverAlertSettingsProvider).read();
      _log('ok', elapsed: watch.elapsed, enabled: settings.enabled);
      return settings.enabled;
    } on Object catch (error) {
      _log('failed', error: error, elapsed: watch.elapsed);
      rethrow;
    }
  }

  Future<void> setEnabled(bool enabled) async {
    if (state.isLoading) return;
    final previous = state;
    state = const AsyncLoading();
    final watch = Stopwatch()..start();
    _log('started', toggle: true);
    try {
      await ref.read(serverAlertSettingsProvider).setEnabled(enabled);
      if (!ref.mounted) return;
      state = AsyncData(enabled);
      _log('ok', toggle: true, elapsed: watch.elapsed);
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.apiServerAlertFailed,
        fields: {
          'operation': LogValue.token('settings_toggle'),
          'durationMs': LogValue.elapsed(watch.elapsed),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
      if (ref.mounted) state = previous;
    }
  }

  void _log(
    String outcome, {
    bool toggle = false,
    bool? enabled,
    Object? error,
    Duration? elapsed,
  }) => AppLogger.instance.event(
    outcome == 'started'
        ? LogEvents.apiServerAlertStarted
        : outcome == 'ok'
        ? LogEvents.apiServerAlertOk
        : LogEvents.apiServerAlertFailed,
    fields: {
      'operation': LogValue.token(toggle ? 'settings_toggle' : 'settings_load'),
      if (enabled != null) 'enabled': LogValue.flag(enabled),
      if (elapsed != null) 'durationMs': LogValue.elapsed(elapsed),
      if (error != null) ...{
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
      },
    },
  );
}
