// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/capability_tag.dart';
import '../../../../shared/widgets/upgrade_gate.dart';
import '../../../settings/presentation/widgets/settings_row.dart';
import '../../../settings/presentation/widgets/settings_toggle_row.dart';
import '../../../subscription/data/providers/server_alert_providers.dart';
import '../../../e2e/data/agent_credentials_provider.dart';

/// Behaviour for the approved server-alerts row; its existing row widgets own
/// all layout, typography and touch semantics.
class HermesServerAlertsRow extends ConsumerWidget {
  const HermesServerAlertsRow({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(serverAlertsVisibleProvider)) return const SizedBox.shrink();
    final l = AppLocalizations.of(context)!;
    if (ref.watch(serverAlertsPaidProvider)) {
      final alerts = ref.watch(serverAlertsEnabledProvider);
      return SettingsToggleRow(
        key: const ValueKey('hermes-server-alerts'),
        icon: AppIcons.notifications,
        title: l.serverAlertSettingTitle,
        subtitle: l.serverAlertSettingSubtitle,
        value: alerts.value ?? false,
        onChanged: alerts.hasValue && !alerts.isLoading
            ? (value) => unawaited(
                ref
                    .read(serverAlertsEnabledProvider.notifier)
                    .setEnabled(value),
              )
            : null,
      );
    }
    return SettingsRow(
      key: const ValueKey('hermes-server-alerts-upgrade'),
      icon: AppIcons.notifications,
      title: l.serverAlertSettingTitle,
      subtitle: l.serverAlertSettingSubtitle,
      trailing: CapabilityTag(
        label: l.planColumnPro.toUpperCase(),
        variant: CapabilityTagVariant.accent,
      ),
      onTap: () {
        ref.read(agentCredentialsDiagnosticProvider)(
          LogEvents.apiServerAlertStarted,
          fields: {
            'operation': LogValue.token('upgrade_open'),
            'source': LogValue.token('hermes_server_alerts'),
          },
        );
        unawaited(
          UpgradeGate.show(context, feature: PremiumFeature.serverAlerts),
        );
      },
    );
  }
}
