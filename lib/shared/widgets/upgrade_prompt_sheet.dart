// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/async/bounded.dart';
import '../../core/config/paywall_copy.dart';
import '../../core/config/app_chroma.dart';
import '../../core/config/app_icons.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/config/play_store_config.dart';
import '../../core/config/platform_ui.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/widgets/interactive.dart';
import '../../features/subscription/presentation/widgets/subscription_widgets.dart';
import '../../features/subscription/presentation/widgets/upgrade_prompt_sections.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../../services/subscription/desktop_subscription_service.dart';
import '../../services/subscription/premium_features.dart';
import '../../services/subscription/subscription_providers.dart';
import '../../services/subscription/subscription_status.dart';
import '../providers/subscription_presentation_provider.dart';
import '../providers/pending_identity_action.dart';
import '../providers/account_checkout_provider.dart';
import '../utils/app_overlays.dart';
import 'app_feedback.dart';
import 'account_gate_flow.dart';
import 'account_gate_sheet.dart';
import 'open_rail/pixel_fx.dart';
import 'open_rail/kit/cta_button.dart';

/// Bottom sheet shown when a user taps a locked feature.
/// Mirrors the subscription screen's editorial
/// language: Pro hero card → plan grid → separated feature list → pinned CTA.
class UpgradePromptSheet extends ConsumerStatefulWidget {
  /// Feature that triggered this prompt — highlighted in the list when set.
  final PremiumFeature? feature;

  const UpgradePromptSheet({
    super.key,
    this.feature,
    this.selectedPlanId = 'yearly',
    this.resumeAction,
  });
  final String selectedPlanId;

  /// The one staged identity action this sheet may claim; null claims none.
  final PendingIdentityAction? resumeAction;

  @override
  ConsumerState<UpgradePromptSheet> createState() => _UpgradePromptSheetState();
}

class _UpgradePromptSheetState extends ConsumerState<UpgradePromptSheet> {
  bool _isLoading = false;
  bool _purchaseActionInProgress = false;
  bool _isPolling = false;
  String? _errorMessage;
  bool _preparingIdentity = false;
  bool _checkoutIdentityFailed = false;
  bool _accountGateReturned = false;
  bool _purchaseAfterGate = true;
  bool _accountGateOpen = false;

  /// 'monthly' or 'yearly'. Defaults to yearly to match the subscription
  /// screen and the design intent.
  String _selectedPlanId = 'yearly';

  @override
  void initState() {
    super.initState();
    _selectedPlanId = widget.selectedPlanId;
    // Defang wherever nothing is sold — there is no Pro tier to upgrade to.
    // Flip AppConfig.kSubscriptionsEnabled and the pitch returns.
    if (!PaywallCopy.showPaidFeatureReminders) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).maybePop();
      });
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        // A failed offerings read stays cached as "no packages"; one reload
        // per opening lets checkout recover once the store answers again.
        if (!PlatformUI.isDesktop) {
          ref
              .read(sharedSubscriptionControllerProvider)
              .reloadPackagesIfBothEmpty();
        }
        try {
          await _resumeIdentityAction();
        } catch (error) {
          if (widget.resumeAction case final action?) {
            AppLogger.instance.event(
              LogEvents.uiActionFailed,
              fields: {
                'operation': LogValue.name(action.kind),
                'errorRuntimeType': LogValue.errorType(error),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.pendingIdentityActionResumeFailed,
                ),
              },
            );
          }
        }
      });
    }
  }

  PendingIdentityAction _pendingIdentityAction(
    PendingIdentityActionKind kind, {
    String? packageIdentifier,
  }) {
    return PendingIdentityAction(
      kind: kind,
      requestedFromIdentity: ref.read(localDataIdentityProvider),
      requestedAt: DateTime.now(),
      feature: widget.feature,
      packageIdentifier: packageIdentifier,
    );
  }

  Future<void> _resumeIdentityAction() async {
    final action = widget.resumeAction;
    if (action == null) return;

    bool takeAction() {
      final staging = ref.read(resumingIdentityActionProvider.notifier);
      if (staging.take(action.kind, expected: action) != null) return true;
      ref
          .read(pendingIdentityActionProvider.notifier)
          .reportDropped(action, AppErrorCode.pendingIdentityActionSuperseded);
      return false;
    }

    if (action.accountGate) {
      if (!takeAction()) return;
      _selectedPlanId = action.packageIdentifier ?? 'yearly';
      if (action.kind == PendingIdentityActionKind.restorePurchases) {
        if (ref.read(accountUsesWebBillingProvider)) {
          await _restoreDesktopPurchases();
        } else {
          await _restorePurchases();
        }
      } else {
        _purchaseAfterGate = action.accountGateFromUpgrade;
        await _prepareGateCheckout();
      }
      return;
    }

    switch (action.kind) {
      case PendingIdentityActionKind.startTrial:
        final packages = await ref.read(
          sharedSubscriptionPackagesProvider.future,
        );
        BillingPackage? requestedPackage;
        for (final package in packages) {
          if (package.identifier == action.packageIdentifier) {
            requestedPackage = package;
            break;
          }
        }
        if (!mounted || !takeAction()) return;
        if (requestedPackage == null) {
          ref
              .read(pendingIdentityActionProvider.notifier)
              .reportDropped(
                action,
                AppErrorCode.pendingIdentityActionPackageUnavailable,
              );
          return;
        }
        await _startTrial(requestedPackage);
        return;
      case PendingIdentityActionKind.desktopPurchase:
        if (!takeAction()) return;
        await _purchaseDesktop();
        return;
      case PendingIdentityActionKind.restorePurchases:
        if (!takeAction()) return;
        await _restoreDesktopPurchases();
        return;
      case PendingIdentityActionKind.linkSubscription:
        if (!takeAction()) return;
        await _resumeSubscriptionLink();
        return;
      case PendingIdentityActionKind.purchase ||
          PendingIdentityActionKind.enableSync:
        return;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!PaywallCopy.showPaidFeatureReminders) {
      return const SizedBox.shrink();
    }
    return DraggableScrollableSheet(
      initialChildSize: 0.85,
      minChildSize: 0.45,
      maxChildSize: 0.95,
      expand: false,
      builder: (context, scrollController) {
        return Container(
          decoration: BoxDecoration(
            color: context.chroma.chrome,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
            border: Border(
              top: BorderSide(color: context.chroma.borderSubtle, width: 1),
            ),
          ),
          child: Column(
            children: [
              // Drag handle.
              Padding(
                padding: const EdgeInsets.only(
                  top: AppSpacing.m,
                  bottom: AppSpacing.s,
                ),
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: context.chroma.textDisabled,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              Expanded(child: _buildScrollContent(scrollController)),
              if (PaywallCopy.showPaidFeatureReminders) _buildBottomSection(),
            ],
          ),
        );
      },
    );
  }

  // ============================================================
  // Scrollable content (hero + plan grid + features)
  // ============================================================

  Widget _buildScrollContent(ScrollController controller) {
    final l10n = AppLocalizations.of(context)!;
    final monthlyAsync = ref.watch(sharedMonthlyPackageProvider);
    final yearlyAsync = ref.watch(sharedYearlyPackageProvider);
    final monthly = monthlyAsync.asData?.value;
    final yearly = yearlyAsync.asData?.value;
    final livePrices = _livePrices();

    return ListView(
      controller: controller,
      padding: EdgeInsets.zero,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.l,
            AppSpacing.s,
            AppSpacing.l,
            AppSpacing.l,
          ),
          child: ProHeroCard(
            line1: widget.feature?.displayName ?? l10n.proHeroHeadlineLine1,
            line2: widget.feature == null ? l10n.proHeroHeadlineLine2 : null,
            kickerText: widget.feature == null ? null : l10n.proFeature,
            subtitle: widget.feature?.description ?? l10n.proHeroSubtitle,
            priceText: _heroPriceText(monthly, yearly, livePrices),
            priceUnavailableText: l10n.priceUnavailable,
            priceSuffix: _selectedPlanId == 'yearly'
                ? l10n.proHeroPriceSuffixYearly
                : l10n.proHeroPriceSuffixMonthly,
          ),
        ),
        if (PaywallCopy.showPaidFeatureReminders && !PlatformUI.isDesktop) ...[
          SubscriptionSectionHeader(label: l10n.chooseYourPlan),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: PlanGrid(
              selectedId: _selectedPlanId,
              onSelect: (id) => setState(() => _selectedPlanId = id),
              monthly: monthly,
              yearly: yearly,
            ),
          ),
        ],
        if (widget.feature == null)
          SubscriptionSectionHeader(label: l10n.whatYouGet)
        else
          const SizedBox(height: AppSpacing.m),
        const PlanComparisonTable(),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.l,
            AppSpacing.m,
            AppSpacing.l,
            0,
          ),
          child: Text(
            l10n.subscriptionExcludesModelUsage,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 11,
              color: context.chroma.textDisabled,
              height: 1.4,
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.l),
      ],
    );
  }

  // ============================================================
  // Bottom CTA section (pinned)
  // ============================================================

  Widget _buildBottomSection() {
    final l10n = AppLocalizations.of(context)!;
    final bottomInset = MediaQuery.of(context).padding.bottom;
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: context.chroma.chrome,
        border: Border(
          top: BorderSide(color: context.chroma.borderSubtle, width: 1),
        ),
      ),
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          AppSpacing.l,
          AppSpacing.m,
          AppSpacing.l,
          AppSpacing.m + bottomInset,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_accountGateReturned) ...[
              AccountGateSignedInStrip(
                email: ref.watch(accountGateDisplayEmailProvider),
              ),
              const SizedBox(height: AppSpacing.m),
            ],
            if (_preparingIdentity || _checkoutIdentityFailed)
              Semantics(
                liveRegion: true,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_checkoutIdentityFailed) ...[
                      AccountGateCheckoutWarning(
                        text: l10n.cloudGateCheckoutConnectFailed,
                      ),
                      const SizedBox(height: AppSpacing.m),
                    ],
                    CtaButton(
                      label: l10n.retry,
                      busy: _preparingIdentity,
                      busyLabel: l10n.cloudGatePreparingCheckout,
                      onPressedAsync: _preparingIdentity
                          ? null
                          : _prepareGateCheckout,
                    ),
                  ],
                ),
              )
            else if (PlatformUI.isDesktop)
              _buildDesktopCta(l10n)
            else
              _buildMobileCta(l10n),
          ],
        ),
      ),
    );
  }

  // -------- Mobile CTA --------

  Widget _buildMobileCta(AppLocalizations l10n) {
    final monthlyAsync = ref.watch(sharedMonthlyPackageProvider);
    final yearlyAsync = ref.watch(sharedYearlyPackageProvider);
    final monthly = monthlyAsync.asData?.value;
    final yearly = yearlyAsync.asData?.value;
    final selectedPackage = _selectedPlanId == 'yearly' ? yearly : monthly;

    final hasUsedTrial = ref.watch(sharedSubscriptionHasUsedTrialProvider);
    final trialAvailable =
        ref.watch(sharedTrialAvailableProvider) && !hasUsedTrial;
    final hasPackages = monthly != null || yearly != null;

    // Subscribe-direct CTA copy reflects the plan-grid selection.
    final String subscribeCtaText;
    if (!hasPackages) {
      subscribeCtaText = l10n.viewPlansOnStore;
    } else if (selectedPackage == null) {
      final priceString = _selectedPriceString(monthly, yearly);
      // No price, no invented number: the price-free CTA still opens checkout,
      // which shows the authoritative amount.
      subscribeCtaText = priceString == null
          ? l10n.upgradeToProTitle
          : l10n.subscribe(priceString);
    } else {
      final priceString = selectedPackage.storeProduct.priceString;
      subscribeCtaText = _selectedPlanId == 'yearly'
          ? l10n.subscribeYearly(priceString)
          : l10n.subscribeMonthly(priceString);
    }

    final VoidCallback? subscribeOnTap = !hasPackages
        ? (_isLoading ? null : _openPlayStore)
        : (selectedPackage == null
              ? null
              : (_isLoading ? null : () => _purchase(selectedPackage)));

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_errorMessage != null) ...[
          UpgradePromptErrorBanner(message: _errorMessage!),
          const SizedBox(height: AppSpacing.s),
        ],
        if (trialAvailable &&
            selectedPackage != null &&
            selectedPackage.storeProduct.hasIntroductoryPrice) ...[
          SizedBox(
            width: double.infinity,
            child: CtaButton(
              label: l10n.startFreeTrial,
              busy: _isLoading,
              onPressed: _isLoading ? null : () => _startTrial(selectedPackage),
            ),
          ),
          const SizedBox(height: AppSpacing.s),
          // Secondary: subscribe directly to the selected plan.
          Interactive(
            style: InteractiveStyle.newChat,
            onTap: subscribeOnTap,
            enabled: subscribeOnTap != null,
            semanticLabel: subscribeCtaText,
            child: Text(
              subscribeCtaText,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.1,
                color: context.chroma.accent,
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.s),
          Text(
            l10n.cancelAnytimeFootnote,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 11,
              color: context.chroma.textDisabled,
              height: 1.4,
            ),
          ),
        ] else ...[
          SizedBox(
            width: double.infinity,
            child: CtaButton(
              label: subscribeCtaText,
              busy: _isLoading,
              onPressed: subscribeOnTap,
            ),
          ),
        ],
        const SizedBox(height: AppSpacing.s),
        Text(
          l10n.proCloudModelsNotIncludedFootnote,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 11,
            color: context.chroma.textDisabled,
            height: 1.4,
          ),
        ),
        const SizedBox(height: AppSpacing.s),
        RestoreLink(onTap: _isLoading ? null : _restorePurchases),
        const SizedBox(height: AppSpacing.s),
        Interactive(
          style: InteractiveStyle.action,
          onTap: _isLoading ? null : () => Navigator.of(context).maybePop(),
          semanticLabel: l10n.maybeLater,
          child: Text(l10n.maybeLater),
        ),
      ],
    );
  }

  // -------- Desktop CTA --------

  Widget _buildDesktopCta(AppLocalizations l10n) {
    final controller = ref.read(sharedSubscriptionControllerProvider);
    final isSignedIn = controller.isSignedIn;
    // `subscribeYearlyDesktop` is trial copy ("Start Free Trial"). Keep it
    // unless RevenueCat positively says the offered product has no trial —
    // then fall back to the existing neutral upgrade string. No new keys.
    final offersTrial = _livePrices()?.offersTrial;
    final subscribeText = offersTrial == false
        ? l10n.upgradeToProTitle
        : l10n.subscribeYearlyDesktop;
    final ctaText = subscribeText;
    final onTap = _isLoading
        ? null
        : (isSignedIn ? _purchaseDesktop : _gatePurchase);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_isPolling) ...[
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: context.chroma.accent,
                ),
              ),
              const SizedBox(width: AppSpacing.s),
              Text(
                l10n.waitingForPurchase,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 12,
                  color: context.chroma.textTertiary,
                  height: 1.4,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.s),
        ],
        if (_errorMessage != null) ...[
          UpgradePromptErrorBanner(message: _errorMessage!),
          const SizedBox(height: AppSpacing.s),
        ],
        SizedBox(
          width: double.infinity,
          child: CtaButton(label: ctaText, busy: _isLoading, onPressed: onTap),
        ),
        if (!_isPolling) ...[
          const SizedBox(height: AppSpacing.s),
          Text(
            l10n.checkoutOpensInBrowser,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 11,
              color: context.chroma.textDisabled,
              height: 1.4,
            ),
          ),
        ],
        const SizedBox(height: AppSpacing.s),
        Text(
          l10n.proCloudModelsNotIncludedFootnote,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 11,
            color: context.chroma.textDisabled,
            height: 1.4,
          ),
        ),
        const SizedBox(height: AppSpacing.s),
        RestoreLink(onTap: _isLoading ? null : _restoreDesktopPurchases),
        const SizedBox(height: AppSpacing.s),
        Interactive(
          style: InteractiveStyle.action,
          onTap: _isLoading ? null : () => Navigator.of(context).maybePop(),
          semanticLabel: l10n.maybeLater,
          child: Text(l10n.maybeLater),
        ),
      ],
    );
  }

  // ============================================================
  // Pricing helpers (drive hero + CTA copy)
  // ============================================================

  /// Live desktop quotes, or null on mobile / while the read is in flight.
  DesktopPlanPrices? _livePrices() {
    if (!PlatformUI.isDesktop) return null;
    return ref.watch(desktopPlanPricesProvider).asData?.value;
  }

  /// Hero amount, or null when no price is known — the hero then renders
  /// `l10n.priceUnavailable`. Never returns a hard-coded amount.
  String? _heroPriceText(
    BillingPackage? monthly,
    BillingPackage? yearly,
    DesktopPlanPrices? live,
  ) {
    if (_selectedPlanId == 'yearly') {
      if (yearly != null) return _formatMonthlyEquivalent(yearly.storeProduct);
      final liveYearly = live?.yearly;
      if (liveYearly != null && liveYearly.amount > 0) {
        return formatPlanPrice(
          context,
          liveYearly.amount / 12,
          liveYearly.currencyCode,
        );
      }
      return null;
    }
    if (monthly != null) return monthly.storeProduct.priceString;
    final liveMonthly = live?.monthly;
    if (liveMonthly != null) {
      return formatPlanPrice(
        context,
        liveMonthly.amount,
        liveMonthly.currencyCode,
      );
    }
    return null;
  }

  String? _selectedPriceString(
    BillingPackage? monthly,
    BillingPackage? yearly,
  ) {
    if (_selectedPlanId == 'yearly') {
      return yearly?.storeProduct.priceString;
    }
    return monthly?.storeProduct.priceString;
  }

  String _formatMonthlyEquivalent(BillingProduct product) {
    final yearly = product.price;
    if (yearly <= 0) return product.priceString;
    return formatPlanPrice(context, yearly / 12, product.currencyCode);
  }

  // ============================================================
  // Action methods (preserved from previous implementation)
  // ============================================================

  // The guard spans the human-controlled billing flow.
  // Billing services retain ownership of purchase start and terminal diagnostics.
  Future<void> _runPurchaseAction(Future<void> Function() action) async {
    if (_purchaseActionInProgress) {
      AppLogger.instance.event(
        LogEvents.subscriptionPurchaseCancelled,
        fields: {
          'phase': LogValue.token('sheetAction'),
          'reason': LogValue.token('actionInProgress'),
        },
      );
      return;
    }
    _purchaseActionInProgress = true;
    try {
      await action();
    } finally {
      _purchaseActionInProgress = false;
    }
  }

  /// Billing stops when the owner read as its flow began (in the same turn as
  /// a resumed action's claim) changed during a wait before dispatch.
  bool _ownerChanged(String? owner) {
    final controller = ref.read(sharedSubscriptionControllerProvider);
    if (controller.currentUserId == owner) return false;
    AppLogger.instance.event(
      LogEvents.subscriptionAccountGateObserved,
      fields: {
        'phase': LogValue.token('return'),
        'result': LogValue.token('identityMismatch'),
      },
    );
    setState(() => _accountGateReturned = false);
    return true;
  }

  Future<void> _startTrial(BillingPackage package) =>
      _purchase(package, isTrial: true);

  Future<void> _purchase(BillingPackage package, {bool isTrial = false}) async {
    final controller = ref.read(sharedSubscriptionControllerProvider);
    if (!controller.isSignedIn) {
      await _gatePurchase();
      return;
    }
    var needsAccountGate = false;
    await _runPurchaseAction(() async {
      final pendingAction = isTrial
          ? _pendingIdentityAction(
              PendingIdentityActionKind.startTrial,
              packageIdentifier: package.identifier,
            )
          : null;
      final pendingNotifier = ref.read(pendingIdentityActionProvider.notifier);
      if (pendingAction != null) pendingNotifier.record(pendingAction);
      try {
        final owner = controller.currentUserId;
        setState(() {
          _isLoading = true;
          _errorMessage = null;
        });
        if (isTrial &&
            !ref.read(sharedSubscriptionControllerProvider).isSignedIn) {
          needsAccountGate = true;
          return;
        }
        if (pendingAction != null) pendingNotifier.clear(pendingAction);
        if (_ownerChanged(owner)) return;
        await _completePurchase(package, isTrial: isTrial);
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          isTrial
              ? LogEvents.subscriptionTrialStartFailed
              : LogEvents.subscriptionPurchaseFailed,
          error: error,
          stackTrace: stackTrace,
        );
        if (mounted) {
          setState(
            () => _errorMessage = AppLocalizations.of(context)!.unknownError,
          );
        }
      } finally {
        if (pendingAction != null) pendingNotifier.clear(pendingAction);
        if (mounted) setState(() => _isLoading = false);
      }
    });
    if (needsAccountGate && mounted) await _gatePurchase();
  }

  Future<void> _completePurchase(
    BillingPackage package, {
    bool isTrial = false,
  }) async {
    late final SharedSubscriptionController controller;
    late final SharedSubscriptionActionResult result;
    try {
      // RevenueCat owns this human billing flow. Do not impose an app timeout.
      controller = ref.read(sharedSubscriptionControllerProvider);
      result = await controller.purchase(package);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.subscriptionPurchaseFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        setState(
          () => _errorMessage = AppLocalizations.of(context)!.unknownError,
        );
      }
      return;
    }

    if (!mounted) return;

    switch (result.type) {
      case SharedSubscriptionActionResultType.success:
        final navigator = Navigator.of(context);
        final dialogHostContext = navigator.context;
        final l10n = AppLocalizations.of(context)!;
        ref.invalidate(sharedSubscriptionLinkedProvider);
        final isLinked = ref.read(sharedSubscriptionLinkedProvider);
        navigator.pop(true);
        if (dialogHostContext.mounted) {
          if (isTrial) PixelFx.rain(dialogHostContext, PixelRain.proWelcome);
          _showSuccessFeedback(dialogHostContext, l10n);
          await _showLinkingPrompt(
            dialogHostContext,
            controller: controller,
            isLinked: isLinked,
          );
        }
      case SharedSubscriptionActionResultType.failure:
        AppLogger.instance.event(
          LogEvents.subscriptionPurchaseFailed,
          fields: {
            'errorCode': LogValue.token(result.errorCode ?? 'none'),
            'identityChanged': LogValue.flag(result.identityChanged),
          },
        );
        setState(() {
          _errorMessage = AppLocalizations.of(context)!.purchaseFailed;
        });
      case SharedSubscriptionActionResultType.cancelled:
        break;
    }
  }

  Future<void> _restorePurchases() async {
    final l10n = AppLocalizations.of(context)!;
    final signedOut = !ref
        .read(sharedSubscriptionControllerProvider)
        .isSignedIn;
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    late final SharedSubscriptionActionResult result;
    try {
      result = await bounded<SharedSubscriptionActionResult>(
        Future<SharedSubscriptionActionResult>.sync(
          () =>
              ref.read(sharedSubscriptionControllerProvider).restorePurchases(),
        ),
        within: InteractionBudgets.network,
        onTimeout: LogEvents.subscriptionRestoreFailed,
      );
    } catch (error) {
      if (mounted) {
        setState(() => _errorMessage = l10n.failedToLoadSubscription);
      }
      return;
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }

    if (!mounted) return;

    switch (result.type) {
      case SharedSubscriptionActionResultType.success:
        if (signedOut) {
          AppLogger.instance.event(
            LogEvents.subscriptionSignedOutRestoreObserved,
            fields: {'result': LogValue.token('storeFound')},
          );
        }
        final navigator = Navigator.of(context);
        final dialogHostContext = navigator.context;
        navigator.pop(true);
        if (dialogHostContext.mounted) {
          _showSuccessFeedback(dialogHostContext, l10n, isRestore: true);
        }
      case SharedSubscriptionActionResultType.failure:
        if (result.errorCode == PurchaseFailure.nothingToRestoreErrorCode) {
          if (signedOut) {
            AppLogger.instance.event(
              LogEvents.subscriptionSignedOutRestoreObserved,
              fields: {'result': LogValue.token('storeNone')},
            );
            await _gateRestore(
              storeNotFound:
                  Theme.of(context).platform == TargetPlatform.android
                  ? 'Google Play'
                  : 'App Store',
            );
          } else {
            AppFeedback.info(context, l10n.noPurchasesToRestore);
          }
          return;
        }
        AppLogger.instance.event(
          LogEvents.subscriptionRestoreFailed,
          fields: {
            'errorCode': LogValue.token(result.errorCode ?? 'none'),
            'identityChanged': LogValue.flag(result.identityChanged),
          },
        );
        setState(() {
          _errorMessage = l10n.failedToLoadSubscription;
        });
      case SharedSubscriptionActionResultType.cancelled:
        break;
    }
  }

  Future<void> _gatePurchase() async {
    if (_accountGateOpen) return;
    _accountGateOpen = true;
    try {
      _purchaseAfterGate = true;
      await showAccountGate(
        context: context,
        ref: ref,
        entryPoint: 'upgradeSheet',
        feature: widget.feature,
        selectedPlanId: _selectedPlanId,
        continueAction: _prepareGateCheckout,
      );
    } catch (error) {
      if (mounted) {
        setState(
          () => _errorMessage = AppLocalizations.of(context)!.unknownError,
        );
      }
    } finally {
      _accountGateOpen = false;
    }
  }

  Future<void> _prepareGateCheckout() async {
    if (!mounted || _preparingIdentity) return;
    final controller = ref.read(sharedSubscriptionControllerProvider);
    final userId = controller.currentUserId;
    setState(() {
      _accountGateReturned = true;
      _preparingIdentity = true;
      _checkoutIdentityFailed = false;
      _errorMessage = null;
    });
    final result = await prepareAccountCheckout(ref);
    if (!mounted) return;
    setState(() => _preparingIdentity = false);
    if (_ownerChanged(userId)) return;
    if (result == AccountCheckoutResult.unavailable) {
      setState(() => _checkoutIdentityFailed = true);
      return;
    }
    if (result == AccountCheckoutResult.alreadyPro) {
      final navigator = Navigator.of(context);
      final host = navigator.context;
      navigator.pop(true);
      if (host.mounted) {
        _showSuccessFeedback(host, AppLocalizations.of(host)!, isRestore: true);
      }
      return;
    }
    if (!_purchaseAfterGate) return;
    AppLogger.instance.event(
      LogEvents.subscriptionAccountGateObserved,
      fields: {
        'phase': LogValue.token('return'),
        'result': LogValue.token('continuedToCheckout'),
      },
    );
    if (ref.read(accountUsesWebBillingProvider)) {
      await _purchaseDesktop();
    } else {
      final package = await boundedOr<BillingPackage?>(
        ref.read(
          _selectedPlanId == 'yearly'
              ? sharedYearlyPackageProvider.future
              : sharedMonthlyPackageProvider.future,
        ),
        fallback: null,
        within: InteractionBudgets.network,
        onFailure: LogEvents.subscriptionPurchaseGateFailed,
      );
      if (!mounted || _ownerChanged(userId)) return;
      if (package == null) {
        AppLogger.instance.event(
          LogEvents.subscriptionPurchaseGateFailed,
          fields: {
            'errorCode': LogValue.errorCode(
              AppErrorCode.pendingIdentityActionPackageUnavailable,
            ),
          },
        );
        setState(
          () => _errorMessage = AppLocalizations.of(context)!.priceUnavailable,
        );
        return;
      }
      await _purchase(package);
    }
  }

  Future<void> _gateRestore({String? storeNotFound}) async {
    if (_accountGateOpen) return;
    _accountGateOpen = true;
    try {
      await showAccountGate(
        context: context,
        ref: ref,
        entryPoint: 'upgradeSheet',
        restoring: true,
        storeNotFound: storeNotFound,
        continueAction: () => ref.read(accountUsesWebBillingProvider)
            ? _restoreDesktopPurchases()
            : _restorePurchases(),
      );
    } catch (error) {
      if (mounted) {
        setState(
          () => _errorMessage = AppLocalizations.of(
            context,
          )!.failedToLoadSubscription,
        );
      }
    } finally {
      _accountGateOpen = false;
    }
  }

  Future<void> _purchaseDesktop() async {
    await _runPurchaseAction(() async {
      late final SharedSubscriptionController controller;
      late final String? userId;
      try {
        controller = ref.read(sharedSubscriptionControllerProvider);
        userId = controller.currentUserId;
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.subscriptionDesktopCheckoutFailed,
          error: error,
          stackTrace: stackTrace,
        );
        if (mounted) {
          setState(
            () => _errorMessage = AppLocalizations.of(context)!.unknownError,
          );
        }
        return;
      }
      if (!mounted || _ownerChanged(userId)) return;
      if (userId == null) {
        if (mounted) {
          setState(
            () =>
                _errorMessage = AppLocalizations.of(context)!.signInToSubscribe,
          );
        }
        return;
      }
      final checkoutUserId = userId;

      final l10n = AppLocalizations.of(context)!;
      setState(() {
        _isLoading = true;
        _errorMessage = null;
      });

      try {
        final email = controller.currentUserEmail;
        late final bool launched;
        try {
          launched = await bounded<bool>(
            Future<bool>.sync(
              () =>
                  controller.openDesktopCheckout(checkoutUserId, email: email),
            ),
            within: InteractionBudgets.network,
            onTimeout: LogEvents.subscriptionDesktopCheckoutFailed,
          );
        } catch (error) {
          if (mounted) {
            setState(() => _errorMessage = l10n.couldNotOpenCheckout);
          }
          return;
        }

        if (!mounted) return;
        if (!launched) {
          AppLogger.instance.event(LogEvents.subscriptionDesktopCheckoutFailed);
          setState(() => _errorMessage = l10n.couldNotOpenCheckout);
          return;
        }

        setState(() => _isPolling = true);

        late final bool isPro;
        try {
          // DesktopSubscriptionService already owns the two-minute poll budget.
          isPro = await controller.pollForDesktopPurchase(checkoutUserId);
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.subscriptionDesktopPurchasePollFailed,
            error: error,
            stackTrace: stackTrace,
          );
          if (mounted) {
            setState(() => _errorMessage = l10n.unknownError);
          }
          return;
        }

        if (!mounted) return;

        if (isPro) {
          final navigator = Navigator.of(context);
          final dialogHostContext = navigator.context;
          controller.invalidateStatus();
          navigator.pop(true);
          if (dialogHostContext.mounted) {
            _showSuccessFeedback(dialogHostContext, l10n);
          }
        } else {
          AppLogger.instance.event(
            LogEvents.subscriptionDesktopPurchasePollTimedOut,
          );
          setState(() => _errorMessage = l10n.purchaseNotDetectedYet);
        }
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.subscriptionDesktopCheckoutFailed,
          error: error,
          stackTrace: stackTrace,
        );
        if (mounted) {
          setState(() => _errorMessage = l10n.unknownError);
        }
      } finally {
        if (mounted) {
          setState(() {
            _isLoading = false;
            _isPolling = false;
          });
        }
      }
    });
  }

  Future<void> _restoreDesktopPurchases() async {
    final l10n = AppLocalizations.of(context)!;
    late final SharedSubscriptionController controller;
    late final String? userId;
    try {
      controller = ref.read(sharedSubscriptionControllerProvider);
      userId = controller.currentUserId;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.subscriptionRestoreFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        setState(() => _errorMessage = l10n.failedToLoadSubscription);
      }
      return;
    }
    if (userId == null) {
      AppLogger.instance.event(
        LogEvents.subscriptionSignedOutRestoreObserved,
        fields: {'result': LogValue.token('webBillingNoDevicePurchase')},
      );
      await _gateRestore();
      return;
    }

    final currentUserId = controller.currentUserId;
    if (currentUserId == null || !mounted) return;

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    late final SharedDesktopRestoreResult result;
    try {
      result = await bounded<SharedDesktopRestoreResult>(
        Future<SharedDesktopRestoreResult>.sync(
          () => controller.checkDesktopEntitlement(currentUserId),
        ),
        within: InteractionBudgets.network,
        onTimeout: LogEvents.subscriptionRestoreFailed,
      );
    } catch (error) {
      if (mounted) {
        setState(() => _errorMessage = l10n.failedToLoadSubscription);
      }
      return;
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }

    if (!mounted) return;

    if (result == SharedDesktopRestoreResult.restored) {
      final navigator = Navigator.of(context);
      final dialogHostContext = navigator.context;
      controller.invalidateStatus();
      navigator.pop(true);
      if (dialogHostContext.mounted) {
        _showSuccessFeedback(dialogHostContext, l10n, isRestore: true);
      }
    } else if (result == SharedDesktopRestoreResult.empty) {
      AppFeedback.info(context, l10n.noPurchasesToRestore);
    } else {
      AppLogger.instance.event(LogEvents.subscriptionRestoreFailed);
      setState(() => _errorMessage = l10n.failedToLoadSubscription);
    }
  }

  Future<void> _openPlayStore() async {
    final uri = PlayStoreConfig.storeUri;
    final l10n = AppLocalizations.of(context)!;

    late final bool canLaunch;
    try {
      canLaunch = await bounded<bool>(
        Future<bool>.sync(() => canLaunchUrl(uri)),
        within: InteractionBudgets.provider,
        onTimeout: LogEvents.subscriptionStoreOpenFailed,
      );
    } catch (error) {
      if (mounted) {
        setState(() => _errorMessage = l10n.couldNotOpenUrl(l10n.unknownError));
      }
      return;
    }

    if (!canLaunch) {
      AppLogger.instance.event(LogEvents.subscriptionStoreOpenFailed);
      if (mounted) {
        setState(() => _errorMessage = l10n.couldNotOpenUrl(l10n.unknownError));
      }
      return;
    }

    late final bool launched;
    try {
      launched = await bounded<bool>(
        Future<bool>.sync(
          () => launchUrl(uri, mode: LaunchMode.externalApplication),
        ),
        within: InteractionBudgets.provider,
        onTimeout: LogEvents.subscriptionStoreOpenFailed,
      );
    } catch (error) {
      if (mounted) {
        setState(() => _errorMessage = l10n.couldNotOpenUrl(l10n.unknownError));
      }
      return;
    }

    if (!launched) {
      AppLogger.instance.event(LogEvents.subscriptionStoreOpenFailed);
      if (mounted) {
        setState(() => _errorMessage = l10n.couldNotOpenUrl(l10n.unknownError));
      }
    }
  }

  void _showSuccessFeedback(
    BuildContext context,
    AppLocalizations l10n, {
    bool isRestore = false,
  }) {
    AppFeedback.success(
      context,
      isRestore ? l10n.purchasesRestored : l10n.welcomeToPro,
    );
  }

  Future<void> _showLinkingPrompt(
    BuildContext context, {
    required SharedSubscriptionController controller,
    required bool isLinked,
  }) async {
    if (isLinked) return;

    await Future.delayed(const Duration(milliseconds: 500));

    if (!context.mounted) return;

    final theme = Theme.of(context);
    final isLoggedIn = controller.isSignedIn;
    final l10n = AppLocalizations.of(context)!;
    var isLinking = false;

    try {
      // The prompt and optional sign-in wait on a person; neither is bounded.
      await showAppDialog(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (dialogContext, setDialogState) => AlertDialog(
            icon: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: theme.colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(
                AppIcons.devices,
                color: theme.colorScheme.primary,
                size: 32,
              ),
            ),
            title: Text(l10n.syncAcrossDevicesQuestion),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  l10n.linkSubscriptionDescription,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Column(
                    children: [
                      _buildLinkBenefit(
                        theme,
                        AppIcons.devices,
                        l10n.useProOnAllDevices,
                      ),
                      const SizedBox(height: 8),
                      _buildLinkBenefit(
                        theme,
                        AppIcons.cardGiftcard,
                        l10n.receivePromoOffers,
                      ),
                      const SizedBox(height: 8),
                      _buildLinkBenefit(
                        theme,
                        AppIcons.shieldOutlined,
                        l10n.privateAndSecure,
                      ),
                    ],
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: isLinking
                    ? null
                    : () => Navigator.of(dialogContext).pop(),
                child: Text(l10n.maybeLater),
              ),
              FilledButton(
                onPressed: isLinking
                    ? null
                    : () async {
                        final navigator = Navigator.of(dialogContext);
                        final successMessage = l10n.subscriptionLinkedSuccess;
                        final failureMessage = l10n.failedToLinkSubscription;
                        setDialogState(() => isLinking = true);

                        if (!controller.isSignedIn) {
                          try {
                            final authSuccess = await signInThenContinue(
                              context: dialogContext,
                              ref: ref,
                              action: _pendingIdentityAction(
                                PendingIdentityActionKind.linkSubscription,
                              ),
                              showAuthDialog: ref.read(
                                identityDialogLauncherProvider,
                              ),
                              continueAction: () {},
                            );
                            if (authSuccess != true) {
                              if (dialogContext.mounted) {
                                setDialogState(() => isLinking = false);
                              }
                              return;
                            }
                          } catch (error, stackTrace) {
                            AppLogger.instance.event(
                              LogEvents.subscriptionLinkFailed,
                              error: error,
                              stackTrace: stackTrace,
                            );
                            if (context.mounted) {
                              AppFeedback.error(context, failureMessage);
                            }
                            if (dialogContext.mounted) {
                              setDialogState(() => isLinking = false);
                            }
                            return;
                          }
                        }

                        late final bool linked;
                        try {
                          linked = await _linkCurrentSubscription(controller);
                        } catch (error) {
                          if (dialogContext.mounted) {
                            navigator.pop();
                          }
                          if (context.mounted) {
                            AppFeedback.error(context, failureMessage);
                          }
                          return;
                        }

                        if (!dialogContext.mounted) return;
                        navigator.pop();
                        if (linked) {
                          AppLogger.instance.event(
                            LogEvents.subscriptionLinkOk,
                          );
                          AppFeedback.success(context, successMessage);
                        } else {
                          AppLogger.instance.event(
                            LogEvents.subscriptionLinkFailed,
                          );
                          AppFeedback.error(context, failureMessage);
                        }
                      },
                child: isLinking
                    ? const _CtaSpinner()
                    : Text(isLoggedIn ? l10n.linkNow : l10n.createAccount),
              ),
            ],
          ),
        ),
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.subscriptionLinkFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (!context.mounted) return;
      AppFeedback.error(context, l10n.failedToLinkSubscription);
    }
  }

  Future<bool> _linkCurrentSubscription(
    SharedSubscriptionController controller,
  ) {
    return bounded<bool>(
      Future<bool>.sync(controller.linkCurrentRevenueCatAccount),
      within: InteractionBudgets.network,
      onTimeout: LogEvents.subscriptionLinkFailed,
    );
  }

  Future<void> _resumeSubscriptionLink() async {
    final controller = ref.read(sharedSubscriptionControllerProvider);
    final l10n = AppLocalizations.of(context)!;
    late final bool linked;
    try {
      linked = await _linkCurrentSubscription(controller);
    } catch (error) {
      if (mounted) {
        AppFeedback.error(context, l10n.failedToLinkSubscription);
      }
      return;
    }
    if (!mounted) return;

    if (linked) {
      AppLogger.instance.event(LogEvents.subscriptionLinkOk);
      AppFeedback.success(context, l10n.subscriptionLinkedSuccess);
    } else {
      AppLogger.instance.event(LogEvents.subscriptionLinkFailed);
      AppFeedback.error(context, l10n.failedToLinkSubscription);
    }
  }

  Widget _buildLinkBenefit(ThemeData theme, IconData icon, String text) {
    return Row(
      children: [
        Icon(icon, size: 16, color: theme.colorScheme.primary),
        const SizedBox(width: 8),
        Text(text, style: theme.textTheme.bodySmall),
      ],
    );
  }
}

class _CtaSpinner extends StatelessWidget {
  const _CtaSpinner();

  @override
  Widget build(BuildContext context) {
    return const SizedBox(
      width: 22,
      height: 22,
      child: CircularProgressIndicator(strokeWidth: 2.4, color: Colors.white),
    );
  }
}
