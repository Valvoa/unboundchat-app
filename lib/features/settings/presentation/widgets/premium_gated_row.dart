// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/paywall_copy.dart';
import '../../../../services/subscription/premium_features.dart';
import '../../../../services/subscription/subscription_providers.dart';
import '../../../subscription/presentation/widgets/subscription_widgets.dart';
import 'settings_row.dart';
import '../../../../shared/widgets/upgrade_gate.dart';

/// Renders a [SettingsRow] that swaps to an upgrade-prompt sheet when the
/// feature is not unlocked (P116: routes through UpgradeGate).
/// so the row visuals match the new design language.
class PremiumGatedRow extends ConsumerWidget {
  final PremiumFeature feature;
  final IconData icon;
  final String title;
  final String? subtitle;
  final VoidCallback onTapWhenUnlocked;

  const PremiumGatedRow({
    super.key,
    required this.feature,
    required this.icon,
    required this.title,
    required this.onTapWhenUnlocked,
    this.subtitle,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isUnlocked = ref.watch(featureUnlockedProvider(feature));
    // No tier is sold on some builds, so a "PRO" pill would name a plan the
    // user cannot buy. Hidden, never removed: flip
    // AppConfig.kSubscriptionsEnabled and the pill returns.
    final showPill = !isUnlocked && PaywallCopy.showPaidFeatureReminders;
    return SettingsRow(
      icon: icon,
      title: title,
      subtitle: subtitle,
      trailing: showPill
          ? const StatusPill(label: 'PRO', tone: StatusTone.amber)
          : null,
      onTap: () {
        if (isUnlocked) {
          onTapWhenUnlocked();
        } else {
          UpgradeGate.show(context, feature: feature);
        }
      },
    );
  }
}
