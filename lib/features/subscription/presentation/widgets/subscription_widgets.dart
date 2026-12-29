// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../shared/widgets/open_rail/kit/kicker.dart';
import '../../../../services/subscription/subscription_providers.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Shared widgets used by the subscription screen and upgrade prompt.

/// One live plan quote, reduced to what the UI renders: an amount and the
/// currency it is quoted in.
typedef _PlanQuote = ({double amount, String currency});

/// Format [amount] in [currencyCode] for the widget's active locale.
///
/// The store's own currency decides the symbol — never a hard-coded `\$` —
/// which is how a euro-billed user came to be shown a dollar amount.
String formatPlanPrice(
  BuildContext context,
  double amount,
  String currencyCode,
) {
  final format = NumberFormat.simpleCurrency(
    locale: Localizations.localeOf(context).toString(),
    name: currencyCode,
    decimalDigits: amount == amount.roundToDouble() ? 0 : 2,
  );
  return format.format(amount);
}

// ============================================================
// Pro hero card — layered radial + linear gradient with crown tile.
// ============================================================

class ProHeroCard extends StatelessWidget {
  /// First line of the headline. Required.
  final String line1;

  /// Optional second line (e.g., "unbounded.").
  final String? line2;

  /// Supporting body line under the headline.
  final String subtitle;

  /// Small eyebrow above the headline; defaults to the plan label.
  final String? kickerText;

  /// Live plan amount as a large serif numeric, already formatted in the
  /// store's currency. Null when no price is known — see
  /// [priceUnavailableText].
  final String? priceText;

  /// e.g., " / month, billed yearly".
  final String? priceSuffix;

  /// Replaces the price row when the hero shows a status (Pro, promo).
  final Widget? statusPill;

  /// Neutral copy shown in the price slot when [priceText] is null because no
  /// live price could be read (`l10n.priceUnavailable`). The CTA stays live —
  /// checkout shows the authoritative amount.
  final String? priceUnavailableText;

  const ProHeroCard({
    super.key,
    required this.line1,
    this.line2,
    required this.subtitle,
    this.kickerText,
    this.priceText,
    this.priceSuffix,
    this.statusPill,
    this.priceUnavailableText,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Kicker(kickerText ?? l10n.proPlan),
        const SizedBox(height: 12),
        Text.rich(
          TextSpan(
            children: [
              TextSpan(text: line1),
              if (line2 case final text?)
                TextSpan(
                  text: ' $text',
                  style: TextStyle(
                    color: c.accentInk,
                    fontStyle: FontStyle.italic,
                  ),
                ),
            ],
          ),
          style: AppTypography.proHeroSerif.copyWith(color: c.textPrimary),
        ),
        const SizedBox(height: 10),
        Text(
          subtitle,
          style: AppTypography.supporting.copyWith(color: c.textTertiary),
        ),
        if (priceText case final price?) ...[
          const SizedBox(height: 10),
          Text.rich(
            TextSpan(
              children: [
                TextSpan(text: price),
                if (priceSuffix case final suffix?)
                  TextSpan(
                    text: ' $suffix',
                    style: AppTypography.supporting.copyWith(
                      color: c.textTertiary,
                    ),
                  ),
              ],
            ),
            style: AppTypography.proPriceSerif.copyWith(color: c.textPrimary),
          ),
        ] else if (priceUnavailableText case final unavailable?) ...[
          const SizedBox(height: 10),
          Text(
            unavailable,
            style: AppTypography.supporting.copyWith(color: c.textSecondary),
          ),
        ],
        if (statusPill case final status?) ...[
          const SizedBox(height: 12),
          status,
        ],
      ],
    );
  }
}

// ============================================================
// Section header — uppercase mono caption above each block.
// Now lives in `lib/core/widgets/section_header.dart`; the alias below is
// kept so existing callers compile without churn.
// ============================================================

class SubscriptionSectionHeader extends SectionHeader {
  const SubscriptionSectionHeader({super.key, required super.label});
}

// ============================================================
// Plan grid (Monthly + Yearly tiles with optional SAVE badge)
// ============================================================

class PlanGrid extends ConsumerWidget {
  final String selectedId;
  final ValueChanged<String> onSelect;
  final BillingPackage? monthly;
  final BillingPackage? yearly;

  const PlanGrid({
    super.key,
    required this.selectedId,
    required this.onSelect,
    required this.monthly,
    required this.yearly,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    // Desktop has no store SDK packages; its prices come from the Web Billing
    // offerings read. Mobile never touches that provider.
    final livePrices = PlatformUI.isDesktop
        ? ref.watch(desktopPlanPricesProvider).asData?.value
        : null;
    // Reduced to plain amount/currency pairs at the boundary: presentation
    // needs the numbers, not the service's types.
    final liveMonthly = _quote(
      livePrices?.monthly?.amount,
      livePrices?.monthly?.currencyCode,
    );
    final liveYearly = _quote(
      livePrices?.yearly?.amount,
      livePrices?.yearly?.currencyCode,
    );
    final saveBadge = _buildSaveBadge(context, liveMonthly, liveYearly);

    // Web Billing sells no monthly product today
    // (`RevenueCatProductCatalog` defines `pro_yearly_web` only), so on
    // desktop a monthly tile with no quote is hidden rather than priced.
    final showMonthly =
        monthly != null || liveMonthly != null || !PlatformUI.isDesktop;

    final yearlyTile = Stack(
      clipBehavior: Clip.none,
      // Passthrough so the tile inherits the row's tight width instead of
      // shrink-wrapping inside the badge Stack.
      fit: StackFit.passthrough,
      children: [
        PlanTile(
          label: l10n.yearly,
          price: _planPrice(context, l10n, yearly, liveYearly),
          priceUnavailable: yearly == null && liveYearly == null,
          sub: _yearlyMonthlyEquivalent(context, liveYearly),
          active: selectedId == 'yearly',
          onTap: () => onSelect('yearly'),
        ),
        if (saveBadge != null)
          PositionedDirectional(top: -8, end: 10, child: saveBadge),
      ],
    );

    if (!showMonthly) {
      // Sole tile still fills the row: a Stack alone would shrink-wrap.
      return IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [Expanded(child: yearlyTile)],
        ),
      );
    }

    // IntrinsicHeight gives the Row a finite cross-axis size to stretch into.
    // Without it, a Row > Expanded > Stack chain inside a ListView (unbounded
    // vertical space) cannot compute intrinsic height — Stack's Positioned
    // children don't contribute to intrinsics — and the tiles collapse to 0.
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: PlanTile(
              label: l10n.monthly,
              price: _planPrice(context, l10n, monthly, liveMonthly),
              priceUnavailable: monthly == null && liveMonthly == null,
              sub: l10n.planTilePerMonth,
              active: selectedId == 'monthly',
              onTap: () => onSelect('monthly'),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(child: yearlyTile),
        ],
      ),
    );
  }

  static _PlanQuote? _quote(double? amount, String? currencyCode) {
    if (amount == null || currencyCode == null) return null;
    return (amount: amount, currency: currencyCode);
  }

  /// Store price when the SDK knows one, else the live desktop quote, else
  /// the neutral fallback. There is deliberately no literal amount here.
  String _planPrice(
    BuildContext context,
    AppLocalizations l10n,
    BillingPackage? package,
    _PlanQuote? live,
  ) {
    if (package != null) return package.storeProduct.priceString;
    if (live != null) {
      return formatPlanPrice(context, live.amount, live.currency);
    }
    return l10n.priceUnavailable;
  }

  String _yearlyMonthlyEquivalent(
    BuildContext context,
    _PlanQuote? liveYearly,
  ) {
    final l10n = AppLocalizations.of(context)!;
    final amount = yearly?.storeProduct.price ?? liveYearly?.amount;
    final currency = yearly?.storeProduct.currencyCode ?? liveYearly?.currency;
    if (amount == null || currency == null || amount <= 0) {
      return l10n.planTilePerMonth;
    }
    return l10n.pricePerMonth(formatPlanPrice(context, amount / 12, currency));
  }

  Widget? _buildSaveBadge(
    BuildContext context,
    _PlanQuote? liveMonthly,
    _PlanQuote? liveYearly,
  ) {
    final m = monthly?.storeProduct.price ?? liveMonthly?.amount;
    final y = yearly?.storeProduct.price ?? liveYearly?.amount;
    if (m == null || y == null || m <= 0 || y <= 0) return null;
    final savings = ((m * 12 - y) / (m * 12) * 100).round();
    if (savings <= 0) return null;
    final l10n = AppLocalizations.of(context)!;
    return SaveBadge(text: l10n.saveBadge(savings));
  }
}

class PlanTile extends StatelessWidget {
  final String label;
  final String price;
  final String sub;
  final bool active;
  final VoidCallback onTap;

  /// Whether [price] is the neutral "price shown at checkout" copy rather
  /// than an amount. Sentences get body type, not the 28sp price serif.
  final bool priceUnavailable;

  const PlanTile({
    super.key,
    required this.label,
    required this.price,
    required this.sub,
    required this.active,
    required this.onTap,
    this.priceUnavailable = false,
  });

  @override
  Widget build(BuildContext context) {
    return Interactive(
      style: active ? InteractiveStyle.selectedPlan : InteractiveStyle.plan,
      active: active,
      onTap: onTap,
      semanticLabel: '$label, $price, $sub',
      semanticSelected: active,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 102),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: AppTypography.rowTitle.copyWith(
                color: context.chroma.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.xs + 2),
            Text(
              price,
              style: priceUnavailable
                  ? TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 13,
                      height: 1.3,
                      color: context.chroma.textPrimary,
                    )
                  : AppTypography.proPriceSerif.copyWith(
                      color: context.chroma.textPrimary,
                    ),
            ),
            const SizedBox(height: 2),
            Text(
              sub,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                color: context.chroma.textTertiary,
                height: 1.3,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class SaveBadge extends StatelessWidget {
  final String text;
  const SaveBadge({super.key, required this.text});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.s,
        vertical: 2,
      ),
      decoration: BoxDecoration(
        color: context.chroma.successContainer,
        borderRadius: AppRadius.rPill,
      ),
      child: Text(
        text,
        style: AppTypography.metaMono.copyWith(
          color: context.chroma.success,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

// ============================================================
// Feature row — hair-separated; optional tinted icon tile.
// ============================================================

enum FeatureTint { neutral, primary, teal, amber }

// ============================================================
// Restore-purchases link
// ============================================================

class RestoreLink extends StatelessWidget {
  final VoidCallback? onTap;
  const RestoreLink({super.key, this.onTap});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Interactive(
      style: InteractiveStyle.action,
      onTap: onTap,
      semanticLabel: l10n.restorePurchases,
      child: Text(
        l10n.restorePurchases,
        style: const TextStyle(
          fontFamily: AppTypography.fontFamily,
          fontSize: 12,
          fontWeight: FontWeight.w500,
          height: 1.3,
        ),
      ),
    );
  }
}

// ============================================================
// Status pill (Pro view header + Promo countdown)
// ============================================================

enum StatusTone { teal, amber, rose }

class StatusPill extends StatelessWidget {
  final String label;
  final StatusTone tone;
  final IconData? icon;

  const StatusPill({
    super.key,
    required this.label,
    required this.tone,
    this.icon,
  });

  @override
  Widget build(BuildContext context) {
    final ({Color bg, Color fg}) c;
    switch (tone) {
      case StatusTone.teal:
        c = (bg: context.chroma.successContainer, fg: context.chroma.success);
      case StatusTone.amber:
        c = (bg: context.chroma.warningContainer, fg: context.chroma.warning);
      case StatusTone.rose:
        c = (
          bg: context.chroma.danger.withValues(alpha: 0.20),
          fg: context.chroma.danger,
        );
    }
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.m,
        vertical: 6,
      ),
      decoration: BoxDecoration(color: c.bg, borderRadius: AppRadius.rPill),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 12, color: c.fg),
            const SizedBox(width: 6),
          ],
          Text(
            label,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 10,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.8,
              color: c.fg,
              height: 1.2,
            ),
          ),
        ],
      ),
    );
  }
}
