// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/paywall_copy.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../services/subscription/subscription_providers.dart';
import '../../../../shared/widgets/open_rail/animated_ub_logo.dart';

/// Top bar of the conversations list page: logo + app title + tier pill.
class ConversationsPageHead extends ConsumerWidget {
  const ConversationsPageHead({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    // effectiveProProvider includes account grants, grace periods
    // and debug overrides — that matches what gates Pro features. The pill
    // should reflect the user's *effective* tier, not just paid status.
    final isPro = ref.watch(effectiveProProvider);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.l,
        14,
        AppSpacing.l,
        10,
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              l10n.appTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.listHeaderTitle.copyWith(
                color: context.chroma.textPrimary,
              ),
            ),
          ),
          const SizedBox(width: 10),
          // Tier pill is hidden wherever no subscription is sold — there's
          // no Pro tier to communicate, so a "PRO" / "FREE" badge would
          // confuse. Flip AppConfig.kSubscriptionsEnabled and it returns.
          if (PaywallCopy.showPaidFeatureReminders) _TierPill(isPro: isPro),
          if (PaywallCopy.showPaidFeatureReminders) const SizedBox(width: 8),
          AnimatedUbLogo(
            dimension: 48,
            intro: true,
            introOnceKey: 'list-header',
            interactive: true,
            semanticLabel: l10n.appTitle,
          ),
        ],
      ),
    );
  }
}

class _TierPill extends StatelessWidget {
  final bool isPro;
  const _TierPill({required this.isPro});

  @override
  Widget build(BuildContext context) {
    final bg = isPro
        ? context.chroma.warningContainer
        : context.chroma.surfaceRaised.withValues(alpha: 0.6);
    final fg = isPro ? context.chroma.warning : context.chroma.textTertiary;
    final l10n = AppLocalizations.of(context)!;
    final label = isPro ? l10n.tierPillPro : l10n.tierPillFree;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: isPro
            ? null
            : Border.all(color: context.chroma.borderSubtle, width: 1),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: fg,
          fontFamily: AppTypography.fontFamily,
          fontSize: 10,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.8,
        ),
      ),
    );
  }
}
