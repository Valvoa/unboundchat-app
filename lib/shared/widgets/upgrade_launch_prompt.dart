// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/app_config.dart';
import '../providers/subscription_presentation_provider.dart';
import 'upgrade_gate.dart';

/// Post-launch upgrade nudge (P116: scheduling only).
///
/// The old bespoke dialog is gone — when the nudge cadence fires, the one
/// paywall sheet opens via [UpgradeGate]. Cadence/dismissal bookkeeping
/// stays in [SharedSubscriptionController.shouldShowLaunchPrompt].
///
/// The nudge never opens over a paywall sheet that is already open or
/// opening (for example one a resumed trial opened); a skipped nudge keeps
/// its cadence, because the cadence is recorded only after the gate pushed
/// the nudge's own sheet.
class UpgradeLaunchPrompt {
  UpgradeLaunchPrompt._();

  static Future<void> maybeShow(BuildContext context, WidgetRef ref) async {
    if (!AppConfig.kSubscriptionsEnabled) return;

    final isPro = ref.read(sharedEffectiveProProvider);
    if (isPro) return;

    final controller = ref.read(sharedSubscriptionControllerProvider);
    final shouldShow = await controller.shouldShowLaunchPrompt(isPro: isPro);

    if (!shouldShow) return;
    if (!context.mounted) return;
    final sheet = UpgradeGate.showUnlessOpen(context);
    if (sheet == null) return;

    await controller.recordLaunchPromptShown();
    await sheet;
  }
}
