// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/widgets/interactive.dart';
import '../../../../../services/subscription/subscription_providers.dart';
import '../../../../../core/config/paywall_copy.dart';

class SyncGracePeriodBanner extends ConsumerWidget {
  final VoidCallback onUpgrade;
  const SyncGracePeriodBanner({super.key, required this.onUpgrade});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Builds that sell no subscription have no grace period to warn about and
    // no upgrade destination to send anyone to. The banner is hidden, not
    // removed: flip AppConfig.kSubscriptionsEnabled and it returns.
    if (!PaywallCopy.showPaidFeatureReminders) {
      return const SizedBox.shrink();
    }

    final l10n = AppLocalizations.of(context)!;
    final syncDays = ref.watch(syncGracePeriodRemainingProvider);
    final syncTimeRemaining = ref.watch(syncGracePeriodTimeRemainingProvider);
    final generalDays = ref.watch(generalGracePeriodRemainingProvider);
    final isPro = ref.watch(effectiveProProvider);

    if (isPro && syncDays == null) return const SizedBox.shrink();

    String message;
    if (syncDays != null && syncDays > 0) {
      message = l10n.syncGracePeriodWarning(syncDays);
    } else if (syncDays != null && syncDays == 0 && syncTimeRemaining != null) {
      final hours = syncTimeRemaining.inHours.clamp(1, 24);
      message = l10n.syncGracePeriodHoursWarning(hours);
    } else if (generalDays != null && generalDays > 0) {
      message = l10n.gracePeriodWarning(generalDays);
    } else if (!isPro && syncDays == null) {
      message = l10n.syncRequiresSubscription;
    } else {
      return const SizedBox.shrink();
    }

    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.l,
        vertical: AppSpacing.s,
      ),
      child: Container(
        padding: const EdgeInsets.all(AppSpacing.m),
        decoration: BoxDecoration(
          color: context.chroma.warningContainer,
          borderRadius: AppRadius.rM,
          border: Border.all(
            color: context.chroma.warning.withValues(alpha: 0.45),
            width: 1,
          ),
        ),
        child: Row(
          children: [
            Icon(AppIcons.warning, color: context.chroma.warning, size: 18),
            const SizedBox(width: AppSpacing.s),
            Expanded(
              child: Text(
                message,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 12.5,
                  color: context.chroma.textPrimary,
                  height: 1.4,
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.s),
            Interactive(
              style: InteractiveStyle.action,
              onTap: onUpgrade,
              semanticLabel: l10n.upgradeToProTitle,
              child: Text(
                l10n.upgradeToProTitle,
                style: const TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
