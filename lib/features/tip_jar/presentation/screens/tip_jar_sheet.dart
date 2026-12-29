// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_config.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/open_rail/animated_ub_logo.dart';
import '../../../../shared/widgets/open_rail/pixel_fx.dart';
import '../../data/tip_jar_repository.dart';
import '../../data/tip_product.dart';
import '../providers/tip_jar_providers.dart';

String _tierLabel(AppLocalizations l10n, TipTier tier) => switch (tier) {
  TipTier.small => l10n.tipJarTierSmall,
  TipTier.medium => l10n.tipJarTierMedium,
  TipTier.large => l10n.tipJarTierLarge,
};

class TipJarSheet extends ConsumerStatefulWidget {
  const TipJarSheet({super.key});

  @override
  ConsumerState<TipJarSheet> createState() => _TipJarSheetState();
}

class _TipJarSheetState extends ConsumerState<TipJarSheet> {
  bool _purchasing = false;
  bool _showThanks = false;
  final _tipKeys = {for (final tier in TipTier.values) tier: GlobalKey()};

  Future<void> _onTap(TipProduct product) async {
    if (AppConfig.kIsFoss || _purchasing) return;
    setState(() => _purchasing = true);

    final l10n = AppLocalizations.of(context)!;
    final repo = ref.read(tipJarRepositoryProvider);
    late final TipPurchaseResult result;
    try {
      // The native store sheet waits for the person using it and must not be
      // bounded by an app-side deadline.
      result = await Future<TipPurchaseResult>.sync(
        () => repo.purchase(product),
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.subscriptionTipPurchaseFailed,
        fields: {'tier': LogValue.name(product.tier)},
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        setState(() => _purchasing = false);
        ScaffoldMessenger.maybeOf(
          context,
        )?.showSnackBar(SnackBar(content: Text(l10n.tipJarPurchaseFailed)));
      }
      return;
    }

    if (!mounted) return;
    setState(() => _purchasing = false);

    switch (result) {
      case TipPurchaseResult.success:
        final cardContext = _tipKeys[product.tier]?.currentContext;
        if (cardContext != null && cardContext.mounted) {
          PixelFx.burstAt(context, target: cardContext, spec: PixelBurst.tip);
        }
        setState(() => _showThanks = true);
      case TipPurchaseResult.cancelled:
        return;
      case TipPurchaseResult.unavailable:
      case TipPurchaseResult.failure:
        AppLogger.instance.event(
          LogEvents.subscriptionTipPurchaseFailed,
          fields: {'tier': LogValue.name(product.tier)},
        );
        final messenger = ScaffoldMessenger.maybeOf(context);
        messenger?.showSnackBar(
          SnackBar(content: Text(l10n.tipJarPurchaseFailed)),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (AppConfig.kIsFoss) return const SizedBox.shrink();
    final chroma = context.chroma;
    return Container(
      decoration: BoxDecoration(
        color: chroma.chrome,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
        border: Border(top: BorderSide(color: chroma.borderSubtle, width: 1)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.l,
            AppSpacing.m,
            AppSpacing.l,
            AppSpacing.l,
          ),
          child: _showThanks ? _buildThanks(context) : _buildContent(context),
        ),
      ),
    );
  }

  Widget _buildContent(BuildContext context) {
    final productsAsync = ref.watch(tipProductsProvider);
    final chroma = context.chroma;
    final l10n = AppLocalizations.of(context)!;

    final unavailableError = productsAsync.whenOrNull(
      error: (e, _) {
        AppLogger.instance.event(
          LogEvents.uiSectionUnavailable,
          fields: {
            'entityKind': LogValue.token('tip_jar_sheet'),
            'errorRuntimeType': LogValue.errorType(e),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: e,
        );
        return e is TipJarUnavailableException ? e : null;
      },
    );
    if (unavailableError != null) {
      return _buildUnavailable(context);
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _DragHandle(),
        const SizedBox(height: AppSpacing.s),
        Text(
          l10n.tipJarTitle,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 22,
            fontWeight: FontWeight.w700,
            color: chroma.textPrimary,
            height: 1.2,
          ),
        ),
        const SizedBox(height: AppSpacing.s),
        Text(
          l10n.tipJarSubtitle,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 14,
            color: chroma.textTertiary,
            height: 1.45,
          ),
        ),
        const SizedBox(height: AppSpacing.l),
        productsAsync.when(
          data: (products) => products.isEmpty
              // Defense in depth: the repository now throws
              // `TipJarUnavailableException` when the product list is empty,
              // but if a future code path returns an empty list directly we
              // still want to show the graceful unavailable copy rather than
              // a "Could not load tips" error.
              ? _buildUnavailable(context)
              : IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final product in products) ...[
                        if (product != products.first)
                          const SizedBox(width: AppSpacing.s),
                        Expanded(
                          child: _TipCard(
                            key: _tipKeys[product.tier],
                            product: product,
                            loading: _purchasing,
                            onTap: () => _onTap(product),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
          loading: () => Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.xl),
            child: Center(
              child: SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(
                  strokeWidth: 2.5,
                  color: chroma.accent,
                ),
              ),
            ),
          ),
          error: (error, _) {
            AppLogger.instance.event(
              LogEvents.uiSectionUnavailable,
              fields: {
                'entityKind': LogValue.token('tip_jar_sheet'),
                'errorRuntimeType': LogValue.errorType(error),
                'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
              },
              error: error,
            );
            return _buildError(context, ref, retryable: true);
          },
        ),
      ],
    );
  }

  Widget _buildUnavailable(BuildContext context) {
    final chroma = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _DragHandle(),
        const SizedBox(height: AppSpacing.l),
        Icon(AppIcons.errorOutline, size: 36, color: chroma.textTertiary),
        const SizedBox(height: AppSpacing.m),
        Text(
          l10n.tipJarUnavailableTitle,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 18,
            fontWeight: FontWeight.w700,
            color: chroma.textPrimary,
          ),
        ),
        const SizedBox(height: AppSpacing.s),
        Text(
          l10n.tipJarUnavailableBody,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 14,
            color: chroma.textTertiary,
            height: 1.45,
          ),
        ),
        const SizedBox(height: AppSpacing.l),
        Interactive(
          style: InteractiveStyle.cta,
          onTap: () => Navigator.of(context).maybePop(),
          semanticLabel: l10n.close,
          child: Text(
            l10n.close,
            style: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.15,
              color: Colors.white,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildError(
    BuildContext context,
    WidgetRef ref, {
    required bool retryable,
  }) {
    final chroma = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.l),
      child: Column(
        children: [
          Text(
            l10n.tipJarLoadFailed,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 14,
              color: chroma.textSecondary,
            ),
          ),
          if (retryable) ...[
            const SizedBox(height: AppSpacing.m),
            Interactive(
              style: InteractiveStyle.action,
              onTap: () => ref.invalidate(tipProductsProvider),
              semanticLabel: l10n.retry,
              child: Text(
                l10n.retry,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: chroma.accent,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildThanks(BuildContext context) {
    final chroma = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _DragHandle(),
        const SizedBox(height: AppSpacing.l),
        const Center(
          child: AnimatedUbLogo(dimension: 80, intro: true, alive: true),
        ),
        const SizedBox(height: AppSpacing.m),
        Text(
          l10n.tipJarThanksTitle,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 22,
            fontWeight: FontWeight.w700,
            color: chroma.textPrimary,
          ),
        ),
        const SizedBox(height: AppSpacing.s),
        Text(
          l10n.tipJarThanksBody,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 14,
            color: chroma.textTertiary,
            height: 1.45,
          ),
        ),
        const SizedBox(height: AppSpacing.l),
        Interactive(
          style: InteractiveStyle.cta,
          onTap: () => Navigator.of(context).maybePop(),
          semanticLabel: l10n.close,
          child: Text(
            l10n.close,
            style: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.15,
              color: Colors.white,
            ),
          ),
        ),
      ],
    );
  }
}

class _DragHandle extends StatelessWidget {
  const _DragHandle();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        width: 36,
        height: 4,
        decoration: BoxDecoration(
          color: context.chroma.textDisabled,
          borderRadius: BorderRadius.circular(2),
        ),
      ),
    );
  }
}

class _TipCard extends StatelessWidget {
  final TipProduct product;
  final bool loading;
  final VoidCallback onTap;

  const _TipCard({
    super.key,
    required this.product,
    required this.loading,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    return Interactive(
      style: InteractiveStyle.plan,
      onTap: loading ? null : onTap,
      semanticLabel:
          '${_tierLabel(l10n, product.tier)}, ${product.displayPrice}',
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 92),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                product.displayPrice,
                style: AppTypography.tipAmount.copyWith(
                  color: chroma.textPrimary,
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.s),
            Text(
              _tierLabel(l10n, product.tier),
              maxLines: 2,
              textAlign: TextAlign.center,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.supporting.copyWith(
                color: chroma.textTertiary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
