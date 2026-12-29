// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'subscription_providers.dart';

/// Handles graceful feature degradation when a user's Pro access ends.
///
/// Triggered when [entitlementAccessProvider] transitions from a verified
/// grant to a verified denial (subscription expiry, trial end, etc.).
///
/// Only cloud sync remains paid. Its access provider owns the grace period;
/// local security, backups and custom prompts survive subscription loss.
class DowngradeHandler {
  final Ref _ref;

  DowngradeHandler(this._ref);

  /// Run all downgrade actions after a verified entitlement loss.
  Future<void> handleDowngrade() async {
    final decision = _ref.read(entitlementAccessProvider).pro;
    if (decision != EntitlementDecision.denied) {
      AppLogger.instance.event(
        LogEvents.subscriptionDowngradeTrace,
        fields: {'phase': LogValue.token('transition_deferred')},
      );
      return;
    }

    AppLogger.instance.event(LogEvents.subscriptionDowngradeStarted);

    // Cloud sync: no forced action — syncAccessProvider has its own
    // 7-day grace period, then naturally stops syncing.

    // Notify the UI so a dialog can be shown to the user
    _ref.read(downgradeNotificationProvider.notifier).state = true;

    AppLogger.instance.event(LogEvents.subscriptionDowngradeOk);
  }

  /// Audit the current entitlement state and run downgrade actions if needed.
  ///
  /// Safe to call repeatedly during startup/resume. Loading, cached-free, and
  /// single-source failures remain unknown and cannot trigger mutations.
  Future<void> auditCurrentEntitlement() async {
    final decision = _ref.read(entitlementAccessProvider).pro;
    if (decision != EntitlementDecision.denied) {
      AppLogger.instance.event(
        LogEvents.subscriptionDowngradeTrace,
        fields: {
          'phase': LogValue.token('audit_deferred'),
          'decision': LogValue.name(decision),
        },
      );
      return;
    }

    AppLogger.instance.event(
      LogEvents.subscriptionDowngradeStarted,
      fields: {'phase': LogValue.token('audit')},
    );
    AppLogger.instance.event(
      LogEvents.subscriptionDowngradeOk,
      fields: {'phase': LogValue.token('audit')},
    );
  }
}

/// Provider for DowngradeHandler
final downgradeHandlerProvider = Provider<DowngradeHandler>((ref) {
  return DowngradeHandler(ref);
});
