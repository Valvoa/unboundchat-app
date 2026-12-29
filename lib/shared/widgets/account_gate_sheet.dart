// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../core/config/app_chroma.dart';
import '../../core/config/app_icons.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';
import '../../core/widgets/interactive.dart';
import '../../l10n/app_localizations.dart';
import 'open_rail/kit/cta_button.dart';

enum AccountGateChoice { createAnonymous, signIn, recoverPhrase }

/// Shared purchase/restore gate; its caller owns the pending identity action.
class AccountGateSheet extends StatelessWidget {
  const AccountGateSheet({
    super.key,
    this.restoring = false,
    this.storeNotFound,
    this.selectedPlanId = 'yearly',
  });

  final bool restoring;
  final String? storeNotFound;
  final String selectedPlanId;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    void choose(AccountGateChoice choice) => Navigator.of(context).pop(choice);
    return SingleChildScrollView(
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.l,
        AppSpacing.m,
        AppSpacing.l,
        AppSpacing.l,
      ),
      child: FocusTraversalGroup(
        policy: OrderedTraversalPolicy(),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: c.accentContainer,
                    border: Border.all(color: c.accentBorder),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(
                    restoring ? AppIcons.restore : AppIcons.shieldOutlined,
                    size: 20,
                    color: c.accent,
                  ),
                ),
                const Spacer(),
                FocusTraversalOrder(
                  order: const NumericFocusOrder(0),
                  child: SizedBox(
                    width: 44,
                    height: 44,
                    child: Interactive(
                      style: InteractiveStyle.iconGhost,
                      semanticLabel: l10n.close,
                      onTap: () => Navigator.of(context).pop(),
                      child: const Icon(AppIcons.close, size: 20),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.l),
            Semantics(
              header: true,
              child: Text(
                restoring ? l10n.cloudRestoreTitle : l10n.cloudGateTitle,
                style: AppTypography.sheetTitle.copyWith(color: c.textPrimary),
              ),
            ),
            if (restoring && storeNotFound != null) ...[
              const SizedBox(height: AppSpacing.m),
              AccountGateNote(
                text: l10n.cloudRestoreNotFound(storeNotFound!),
                icon: AppIcons.infoOutline,
              ),
            ],
            const SizedBox(height: AppSpacing.s),
            Text(
              restoring ? l10n.cloudRestoreBody : l10n.cloudGateBody,
              style: AppTypography.supporting.copyWith(color: c.textTertiary),
            ),
            if (!restoring) ...[
              const SizedBox(height: AppSpacing.m),
              for (final fact in [
                l10n.cloudGateFactNoEmail,
                l10n.cloudGateFactPhrase,
                l10n.cloudGateFactAgents,
              ])
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(AppIcons.check, size: 16, color: c.success),
                      const SizedBox(width: AppSpacing.s),
                      Expanded(
                        child: Text(
                          fact,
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
            ],
            const SizedBox(height: AppSpacing.l),
            FocusTraversalOrder(
              order: const NumericFocusOrder(1),
              child: CtaButton(
                label: restoring ? l10n.signIn : l10n.createAnonymousAccount,
                autofocus: true,
                onPressed: () => choose(
                  restoring
                      ? AccountGateChoice.signIn
                      : AccountGateChoice.createAnonymous,
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.s),
            FocusTraversalOrder(
              order: const NumericFocusOrder(2),
              child: CtaButton(
                label: restoring ? l10n.recoverExistingAccount : l10n.signIn,
                variant: CtaVariant.secondary,
                onPressed: () => choose(
                  restoring
                      ? AccountGateChoice.recoverPhrase
                      : AccountGateChoice.signIn,
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.m),
            Text(
              restoring ? l10n.cloudRestoreFootnote : l10n.cloudGateHasPro,
              textAlign: TextAlign.center,
              style: AppTypography.note.copyWith(color: c.textTertiary),
            ),
            if (!restoring) ...[
              const SizedBox(height: AppSpacing.m),
              Divider(height: 1, thickness: 1, color: c.borderSubtle),
              const SizedBox(height: AppSpacing.m),
              Text(
                l10n.cloudGateSelectedPlan(
                  selectedPlanId == 'yearly' ? l10n.yearly : l10n.monthly,
                ),
                textAlign: TextAlign.center,
                style: AppTypography.note.copyWith(color: c.textTertiary),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class AccountGateNote extends StatelessWidget {
  const AccountGateNote({
    super.key,
    required this.text,
    this.icon = AppIcons.shieldOutlined,
  });
  final String text;
  final IconData icon;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(AppSpacing.m),
    decoration: BoxDecoration(
      color: context.chroma.surface,
      border: Border.all(color: context.chroma.borderSubtle),
      borderRadius: AppRadius.rS,
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 14, color: context.chroma.textTertiary),
        const SizedBox(width: AppSpacing.s),
        Expanded(
          child: Text(
            text,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 12,
              height: 1.5,
              color: context.chroma.textSecondary,
            ),
          ),
        ),
      ],
    ),
  );
}

/// The return strip is retained for the checkout retry state as well.
class AccountGateSignedInStrip extends StatelessWidget {
  const AccountGateSignedInStrip({super.key, required this.email});
  final String? email;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: context.chroma.successContainer,
          borderRadius: AppRadius.rM,
        ),
        child: Row(
          children: [
            Icon(AppIcons.checkCircle, size: 16, color: context.chroma.success),
            const SizedBox(width: AppSpacing.s),
            Expanded(
              child: Text(
                email == null
                    ? l10n.cloudGateSignedInAnonymous
                    : l10n.cloudGateSignedInAs(email!),
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: context.chroma.textPrimary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class AccountGateCheckoutWarning extends StatelessWidget {
  const AccountGateCheckoutWarning({super.key, required this.text});
  final String text;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: context.chroma.warningContainer,
        borderRadius: AppRadius.rM,
        border: Border.all(
          color: context.chroma.warning.withValues(alpha: 0.4),
        ),
      ),
      child: Row(
        children: [
          Icon(AppIcons.warning, size: 18, color: context.chroma.warning),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                height: 1.4,
                color: context.chroma.textPrimary,
              ),
            ),
          ),
        ],
      ),
    ),
  );
}
