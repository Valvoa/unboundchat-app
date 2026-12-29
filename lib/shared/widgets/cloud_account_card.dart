// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../core/config/app_chroma.dart';
import '../../core/config/app_icons.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';
import '../../l10n/app_localizations.dart';
import '../providers/cloud_account_link_provider.dart';
import 'open_rail/open_corner.dart';
import 'open_rail/kit/cta_button.dart';

/// The B1–B4 state card from the approved Cloud account gate design.
class CloudAccountCard extends StatelessWidget {
  const CloudAccountCard({
    super.key,
    required this.phase,
    required this.onCreateAnonymous,
    required this.onSignIn,
    required this.onRetry,
    required this.onUseAnother,
  });
  final CloudAccountPhase phase;
  final VoidCallback onCreateAnonymous;
  final VoidCallback onSignIn;
  final VoidCallback onRetry;
  final VoidCallback onUseAnother;

  @override
  Widget build(BuildContext context) {
    if (phase == CloudAccountPhase.done) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    return Semantics(
      liveRegion: phase != CloudAccountPhase.offer,
      child: OpenCornerBox(
        background: c.surface,
        padding: const EdgeInsets.all(AppSpacing.l),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: c.accentContainer,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(
                    AppIcons.cloudOutlined,
                    size: 16,
                    color: c.accent,
                  ),
                ),
                const SizedBox(width: AppSpacing.m),
                Expanded(
                  child: Semantics(
                    header: true,
                    child: Text(
                      l10n.cloudAccountCardTitle,
                      style: AppTypography.settingsTitle.copyWith(
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.m),
            Text(
              l10n.cloudAccountCardBody,
              style: AppTypography.supporting.copyWith(color: c.textSecondary),
            ),
            const SizedBox(height: AppSpacing.s),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(AppIcons.check, size: 16, color: c.success),
                  const SizedBox(width: AppSpacing.s),
                  Expanded(
                    child: Text(
                      l10n.cloudAccountCardNoCharge,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 13,
                        height: 1.4,
                        color: c.textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: AppSpacing.l),
            if (phase == CloudAccountPhase.offer) ...[
              CtaButton(
                label: l10n.createAnonymousAccount,
                onPressed: onCreateAnonymous,
              ),
              const SizedBox(height: AppSpacing.s),
              CtaButton(
                label: l10n.signIn,
                variant: CtaVariant.secondary,
                onPressed: onSignIn,
              ),
            ] else if (phase == CloudAccountPhase.working) ...[
              CtaButton(
                label: l10n.cloudAccountAddingPro,
                busy: true,
                busyLabel: l10n.cloudAccountAddingPro,
              ),
            ] else if (phase == CloudAccountPhase.unknown) ...[
              Text(
                l10n.cloudAccountAddingPro,
                style: AppTypography.supporting.copyWith(
                  color: c.textSecondary,
                ),
              ),
              const SizedBox(height: AppSpacing.s),
              CtaButton(label: l10n.retry, onPressed: onRetry),
            ] else ...[
              Container(
                padding: const EdgeInsets.all(AppSpacing.m),
                decoration: BoxDecoration(
                  color: c.warningContainer,
                  borderRadius: AppRadius.rM,
                  border: Border.all(color: c.warning.withValues(alpha: 0.4)),
                ),
                child: Row(
                  children: [
                    Icon(AppIcons.warningAmber, size: 18, color: c.warning),
                    const SizedBox(width: AppSpacing.m),
                    Expanded(
                      child: Text(
                        phase == CloudAccountPhase.otherAccount
                            ? l10n.cloudAccountOtherAccount
                            : l10n.cloudAccountAddFailed,
                        style: TextStyle(
                          fontFamily: AppTypography.fontFamily,
                          fontSize: 12,
                          height: 1.4,
                          color: c.warning,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: AppSpacing.m),
              CtaButton(
                label: phase == CloudAccountPhase.otherAccount
                    ? l10n.cloudAccountUseAnother
                    : l10n.retry,
                variant: phase == CloudAccountPhase.otherAccount
                    ? CtaVariant.secondary
                    : CtaVariant.primary,
                onPressed: phase == CloudAccountPhase.otherAccount
                    ? onUseAnother
                    : onRetry,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
