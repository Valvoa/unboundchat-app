// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/paywall_copy.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../services/storage/secure_storage_service.dart';
import '../../../settings/presentation/screens/api_key_setup_screen.dart';

/// Shown when a user tries to purchase or start a trial of the subscription
/// without any API key configured. The subscription only unlocks app
/// features — AI models run on the user's own key — so we block the purchase
/// until at least one key (or self-hosted endpoint) exists.
///
/// Mirrors [ApiKeyRequiredSheet] but carries subscription-specific copy.
/// Pops with `true` after the user successfully adds an API key, `null`
/// otherwise.
class SubscriptionApiKeyRequiredSheet extends StatelessWidget {
  const SubscriptionApiKeyRequiredSheet({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(
          AppSpacing.l,
          AppSpacing.m,
          AppSpacing.l,
          AppSpacing.l,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l10n.apiKeyRequired,
              style: AppTypography.sheetTitle.copyWith(
                color: chroma.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.s),
            Text(
              // Builds that sell no subscription have nothing to attribute the
              // unlocked features to, so the sheet reads as a plain "add your
              // API key" instruction. Flip AppConfig.kSubscriptionsEnabled and
              // the subscription wording returns.
              PaywallCopy.showPaidFeatureReminders
                  ? l10n.subscriptionRequiresApiKeyDescription
                  : l10n.apiKeyRequiredDescription,
              style: AppTypography.supporting.copyWith(
                color: chroma.textTertiary,
              ),
            ),
            const SizedBox(height: AppSpacing.l),
            CtaButton(
              label: l10n.setUpApiKey,
              onPressed: () => _openSetup(context),
            ),
            const SizedBox(height: AppSpacing.s),
            Center(
              child: Interactive(
                style: InteractiveStyle.action,
                onTap: () => Navigator.of(context).pop(),
                semanticLabel: l10n.maybeLater,
                child: Text(
                  l10n.maybeLater,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: chroma.textTertiary,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openSetup(BuildContext context) async {
    final navigator = Navigator.of(context);
    final result = await navigator.push<bool>(
      platformPageRoute(
        builder: (_) =>
            const ApiKeySetupScreen(provider: ApiProvider.openRouter),
      ),
    );
    if (result == true) {
      navigator.pop(true);
    }
  }
}
