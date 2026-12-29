// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../core/config/app_icons.dart';
import '../../core/config/paywall_copy.dart';
import '../../core/config/motion.dart';
import '../../core/navigation/app_routes.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';
import '../../core/widgets/interactive.dart';
import '../providers/subscription_presentation_provider.dart';
import '../../services/subscription/premium_features.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import '../utils/premium_feature_l10n.dart';
import 'open_rail/open_corner.dart';

/// Inline, dismissible card at the top of the conversations list.
class UpgradeNudgeBanner extends ConsumerStatefulWidget {
  const UpgradeNudgeBanner({super.key});

  @override
  ConsumerState<UpgradeNudgeBanner> createState() => _UpgradeNudgeBannerState();
}

class _UpgradeNudgeBannerState extends ConsumerState<UpgradeNudgeBanner>
    with SingleTickerProviderStateMixin {
  bool _dismissed = false;
  late final AnimationController _animController;
  late final Animation<double> _slideAnimation;
  late final Animation<double> _fadeAnimation;

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      duration: AppMotion.slow,
      vsync: this,
    );
    _slideAnimation = Tween<double>(begin: -1.0, end: 0.0).animate(
      CurvedAnimation(parent: _animController, curve: AppMotion.easeOut),
    );
    _fadeAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(parent: _animController, curve: AppMotion.easeOut),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppMotion.syncToggle(context, _animController, active: true);
  }

  @override
  void dispose() {
    _animController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Nothing is sold on these builds, so there is no upgrade to nudge
    // towards. Hidden, never removed: flip AppConfig.kSubscriptionsEnabled
    // and the banner returns.
    if (!PaywallCopy.showPaidFeatureReminders) return const SizedBox.shrink();
    if (_dismissed) return const SizedBox.shrink();

    final showBanner =
        ref.watch(sharedShowNudgeBannerProvider).whenOrNull(data: (v) => v) ??
        false;
    if (!showBanner) return const SizedBox.shrink();

    final feature =
        ref.watch(sharedHighlightFeatureProvider).whenOrNull(data: (v) => v) ??
        PremiumFeature.cloudSync;
    final l10n = AppLocalizations.of(context)!;
    final featureName = feature.localizedName(l10n);
    final trialAvailable = ref.watch(sharedTrialAvailableProvider);

    return AnimatedBuilder(
      animation: _animController,
      builder: (context, child) {
        return Transform.translate(
          offset: Offset(0, _slideAnimation.value * 60),
          child: Opacity(opacity: _fadeAnimation.value, child: child),
        );
      },
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.l,
          AppSpacing.s,
          AppSpacing.l,
          4,
        ),
        child: Interactive(
          style: InteractiveStyle.row,
          onTap: () => _openSubscriptionScreen(context),
          semanticLabel: featureName,
          child: OpenCornerBox(
            background: context.chroma.surface,
            borderColor: context.chroma.borderSubtle,
            pixelColor: context.chroma.warning,
            radius: AppRadius.m,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.m,
              vertical: AppSpacing.m,
            ),
            child: Row(
              children: [
                Icon(
                  AppIcons.sparkles,
                  size: 20,
                  color: context.chroma.warning,
                ),
                const SizedBox(width: AppSpacing.m),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        featureName,
                        style: TextStyle(
                          fontFamily: AppTypography.fontFamily,
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: context.chroma.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        trialAvailable
                            ? l10n.tryProFreeFor30Days
                            : l10n.unlockAllFeatures,
                        style: TextStyle(
                          fontFamily: AppTypography.fontFamily,
                          fontSize: 12,
                          color: context.chroma.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                _LearnMoreButton(
                  label: l10n.learnMore,
                  onTap: () => _openSubscriptionScreen(context),
                ),
                const SizedBox(width: 4),
                Interactive(
                  style: InteractiveStyle.iconGhost,
                  onTap: _dismiss,
                  semanticLabel: AppLocalizations.of(context)!.delete,
                  child: SizedBox(
                    width: 32,
                    height: 32,
                    child: Icon(
                      AppIcons.close,
                      size: 16,
                      color: context.chroma.textTertiary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _dismiss() async {
    await ref.read(sharedSubscriptionControllerProvider).recordNudgeDismissed();
    if (!mounted) return;
    if (AppMotion.reduce(context)) {
      _animController.value = 0;
    } else {
      await _animController.reverse();
    }
    if (mounted) {
      setState(() => _dismissed = true);
    }
  }

  void _openSubscriptionScreen(BuildContext context) {
    context.pushRoute(const SubscriptionRoute());
  }
}

class _LearnMoreButton extends StatefulWidget {
  final String label;
  final VoidCallback onTap;

  const _LearnMoreButton({required this.label, required this.onTap});

  @override
  State<_LearnMoreButton> createState() => _LearnMoreButtonState();
}

class _LearnMoreButtonState extends State<_LearnMoreButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: widget.onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.s + 2,
            vertical: 6,
          ),
          decoration: BoxDecoration(
            color: _hovered ? context.chroma.surfaceRaised : Colors.transparent,
            borderRadius: BorderRadius.circular(AppRadius.s),
          ),
          child: Text(
            widget.label,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: context.chroma.accent,
            ),
          ),
        ),
      ),
    );
  }
}
