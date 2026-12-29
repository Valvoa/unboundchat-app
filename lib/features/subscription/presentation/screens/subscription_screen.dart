// SPDX-License-Identifier: MIT
import 'dart:ui' as ui show TextDirection;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/paywall_copy.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/supabase_providers.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/widgets/desktop_page_constraint.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/subscription/subscription_providers.dart';
import '../../../../services/subscription/subscription_status.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/providers/pending_identity_action.dart';
import '../../../../shared/providers/account_checkout_provider.dart';
import '../../../../shared/providers/cloud_account_link_provider.dart';
import '../../../../shared/widgets/cloud_account_card.dart';
import '../../../../shared/widgets/account_gate_flow.dart';
import '../../../../shared/widgets/account_gate_sheet.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/app_canvas.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../widgets/subscription_widgets.dart';
import '../widgets/subscription_account_sync_footer.dart';
import '../widgets/upgrade_prompt_sections.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import '../../../../shared/widgets/upgrade_gate.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';

/// The Pro / subscription screen — an editorial Phase 5 surface.
///
/// Two branches share the same hero card visual:
/// - Upsell (free user, no promo): plan grid + features + trial CTA
/// - Pro (active subscriber): subscription details + manage CTA
class SubscriptionScreen extends ConsumerStatefulWidget {
  const SubscriptionScreen({super.key, this.resumeAction});

  /// The one staged subscription link this screen may claim (the root
  /// resumer hands it); a screen opened without one never claims one.
  final PendingIdentityAction? resumeAction;

  @override
  ConsumerState<SubscriptionScreen> createState() => _SubscriptionScreenState();
}

class _SubscriptionScreenState extends ConsumerState<SubscriptionScreen> {
  bool _isLoading = false;
  bool _isLinking = false;
  bool _cloudOfferObserved = false;
  bool _checkoutConnected = false;
  bool _checkoutConnectFailed = false;
  bool _accountGateOpen = false;

  /// Drives which plan tile is "active" and which price the hero card shows.
  /// Default 'yearly' to mirror the design.
  String _selectedPlanId = 'yearly';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final handed = widget.resumeAction;
      if (!mounted || handed == null) return;
      final action = ref
          .read(resumingIdentityActionProvider.notifier)
          .take(PendingIdentityActionKind.linkSubscription, expected: handed);
      if (action != null) await _confirmCloudAccountLink();
    });
    // Builds that sell no subscription have no tier to show — defang any
    // deep link or stale navigation that lands here. Flip
    // AppConfig.kSubscriptionsEnabled and the screen returns.
    if (!PaywallCopy.showPaidFeatureReminders) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).maybePop();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!PaywallCopy.showPaidFeatureReminders) {
      return const AppCanvas(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          body: SizedBox.shrink(),
        ),
      );
    }

    final presentationAsync = ref.watch(subscriptionPresentationProvider);
    final cloudLink = ref.watch(cloudAccountLinkProvider);
    final retained = cloudLink.deviceStatus;
    final retainDevicePro =
        retained != null &&
        retained.isActivePaidAt(ref.watch(entitlementClockProvider)) &&
        cloudLink.phase != CloudAccountPhase.done;

    return AppCanvas(
      tone: AppCanvasTone.atmospheric,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          child: DesktopPageConstraint(
            maxWidth: 880,
            child: presentationAsync.view(
              data: (presentation) => retainDevicePro
                  ? _buildContent(
                      SubscriptionPresentationState(
                        access: EntitlementDecision.granted,
                        status: retained,
                      ),
                    )
                  : presentation.access == EntitlementDecision.unknown &&
                        ref.watch(currentUserProvider) != null &&
                        !_checkoutConnected
                  ? _buildUnavailableView()
                  : _buildContent(presentation),
              loading: _buildLoadingView,
              event: LogEvents.subscriptionStatusLoadFailed,
              degradedInstead: _buildErrorView,
              degradedBecause:
                  'subscription_status_uses_specific_localized_failure_copy',
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLoadingView() {
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      liveRegion: true,
      label: l10n.loading,
      child: Center(
        child: SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(
            strokeWidth: 2.5,
            color: context.chroma.accent,
          ),
        ),
      ),
    );
  }

  Widget _buildUnavailableView() {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      children: [
        _TopBar(
          title: l10n.subscription,
          onBack: () => Navigator.of(context).maybePop(),
          onClose: null,
        ),
        Expanded(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(AppSpacing.xl),
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: AppLayout.emptyChatMax,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      l10n.subscriptionBillingUnknown,
                      textAlign: TextAlign.center,
                      style: AppTypography.chatBody.copyWith(
                        color: context.chroma.textSecondary,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.l),
                    CtaButton(
                      label: l10n.retry,
                      onPressedAsync: () async {
                        if (mounted) ref.invalidate(subscriptionStatusProvider);
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildContent(SubscriptionPresentationState presentation) {
    final l10n = AppLocalizations.of(context)!;
    final status = presentation.status;
    final hasProAccess = presentation.access == EntitlementDecision.granted;
    return Column(
      children: [
        _TopBar(
          title: l10n.subscription,
          onBack: () => Navigator.of(context).maybePop(),
          onClose: null,
        ),
        Expanded(
          child: hasProAccess
              ? _buildProView(status)
              : _buildUpsellView(status),
        ),
      ],
    );
  }

  // ============================================================
  // Branch: upsell (free user, no promo)
  // ============================================================

  Widget _buildUpsellView(SubscriptionStatus status) {
    final l10n = AppLocalizations.of(context)!;
    final signedOut = ref.watch(currentUserProvider) == null;
    final monthlyAsync = ref.watch(monthlyPackageProvider);
    final yearlyAsync = ref.watch(yearlyPackageProvider);
    final monthly = monthlyAsync.asData?.value;
    final yearly = yearlyAsync.asData?.value;

    final ctaText = _resolveCtaText(monthly, yearly);
    // Desktop has no store packages; its prices come from the Web Billing
    // offerings read, reduced here to plain amount/currency pairs.
    final livePrices = PlatformUI.isDesktop
        ? ref.watch(desktopPlanPricesProvider).asData?.value
        : null;
    final liveMonthly = _quote(
      livePrices?.monthly?.amount,
      livePrices?.monthly?.currencyCode,
    );
    final liveYearly = _quote(
      livePrices?.yearly?.amount,
      livePrices?.yearly?.currencyCode,
    );

    return ListView(
      key: const ValueKey('subscriptionUpsell'),
      padding: EdgeInsets.zero,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.l,
            AppSpacing.m,
            AppSpacing.l,
            AppSpacing.l,
          ),
          child: ProHeroCard(
            line1: l10n.proHeroHeadlineLine1,
            line2: l10n.proHeroHeadlineLine2,
            subtitle: l10n.proHeroSubtitle,
            priceText: _heroPriceText(monthly, yearly, liveMonthly, liveYearly),
            priceUnavailableText: l10n.priceUnavailable,
            priceSuffix: _selectedPlanId == 'yearly'
                ? l10n.proHeroPriceSuffixYearly
                : l10n.proHeroPriceSuffixMonthly,
          ),
        ),
        SubscriptionSectionHeader(label: l10n.chooseYourPlan),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
          child: PlanGrid(
            selectedId: _selectedPlanId,
            onSelect: (id) {
              if (!_isLoading) setState(() => _selectedPlanId = id);
            },
            monthly: monthly,
            yearly: yearly,
          ),
        ),
        SubscriptionSectionHeader(label: l10n.whatYouGet),
        const PlanComparisonTable(),
        const _ExcludesModelUsageCaption(),
        if (PaywallCopy.showPaidFeatureReminders) ...[
          const SizedBox(height: AppSpacing.l),
          if (signedOut || _checkoutConnected) ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: signedOut
                  ? AccountGateNote(text: l10n.cloudGateAccountNote)
                  : AccountGateSignedInStrip(
                      email: ref.watch(accountGateDisplayEmailProvider),
                    ),
            ),
            const SizedBox(height: AppSpacing.m),
          ],
          if (_checkoutConnectFailed && !signedOut) ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: AccountGateCheckoutWarning(
                text: l10n.cloudGateCheckoutConnectFailed,
              ),
            ),
            const SizedBox(height: AppSpacing.m),
          ],
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: Semantics(
              liveRegion: _checkoutConnected,
              child: CtaButton(
                label: _checkoutConnectFailed && !signedOut
                    ? l10n.retry
                    : ctaText,
                busy: _isLoading,
                busyLabel: _checkoutConnected
                    ? l10n.cloudGatePreparingCheckout
                    : null,
                onPressed: _isLoading ? null : () => _showUpgradeSheet(context),
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.l),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.l,
              0,
              AppSpacing.l,
              14,
            ),
            child: Text(
              l10n.cancelAnytimeFootnote,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 11,
                color: context.chroma.textDisabled,
                height: 1.4,
              ),
            ),
          ),
          Center(
            child: RestoreLink(onTap: _isLoading ? null : _restorePurchases),
          ),
        ],
        const SizedBox(height: AppSpacing.l),
        SubscriptionAccountSyncFooter(
          isLinking: _isLinking,
          onLink: _linkSubscription,
          onLogin: _showLoginDialog,
        ),
        const SizedBox(height: AppSpacing.xl),
      ],
    );
  }

  // ============================================================
  // Branch: Pro (active subscriber)
  // ============================================================

  Widget _buildProView(SubscriptionStatus status) {
    final l10n = AppLocalizations.of(context)!;
    final dateFormat = DateFormat.yMMMd();
    final cloudLink = ref.watch(cloudAccountLinkProvider);
    final showCloudCard =
        (ref.watch(currentUserProvider) == null &&
            status.verification == EntitlementVerification.store &&
            status.originalPlatform == 'play_store') ||
        (cloudLink.deviceStatus?.isActivePaidAt(
                  ref.watch(entitlementClockProvider),
                ) ==
                true &&
            cloudLink.phase != CloudAccountPhase.done);
    if (showCloudCard && !_cloudOfferObserved) {
      _cloudOfferObserved = true;
      AppLogger.instance.event(
        LogEvents.subscriptionCloudAccountObserved,
        fields: {'state': LogValue.token('offer')},
      );
    }

    return ListView(
      key: const ValueKey('subscriptionPro'),
      padding: EdgeInsets.zero,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.l,
            AppSpacing.m,
            AppSpacing.l,
            AppSpacing.l,
          ),
          child: ProHeroCard(
            line1: l10n.proPlan,
            subtitle: _planName(status),
            statusPill: StatusPill(
              label: status.statusDisplayName,
              tone: _statusTone(status),
            ),
          ),
        ),
        if (showCloudCard)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: CloudAccountCard(
              phase: cloudLink.phase,
              onCreateAnonymous: () =>
                  _startCloudAccountLink(status, anonymous: true),
              onSignIn: () => _startCloudAccountLink(status),
              onRetry: () => ref.read(currentUserProvider) == null
                  ? _startCloudAccountLink(status)
                  : _confirmCloudAccountLink(),
              onUseAnother: () =>
                  _startCloudAccountLink(status, capture: false),
            ),
          ),
        SubscriptionSectionHeader(label: l10n.subscription),
        _DetailsBlock(rows: _proDetailsRows(status, dateFormat)),
        SubscriptionSectionHeader(label: l10n.yourProFeatures),
        const PlanComparisonTable(proOnly: true),
        const SizedBox(height: AppSpacing.l),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
          child: CtaButton(
            label: l10n.manageSubscription,
            variant: showCloudCard ? CtaVariant.secondary : CtaVariant.primary,
            onPressed: _openSubscriptionManagement,
          ),
        ),
        const SizedBox(height: AppSpacing.l),
        Center(
          child: RestoreLink(onTap: _isLoading ? null : _restorePurchases),
        ),
        if (status.isCancelled && status.expiresAt != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.l,
              AppSpacing.m,
              AppSpacing.l,
              0,
            ),
            child: _NoticeCard(
              icon: AppIcons.infoOutline,
              tone: _NoticeTone.warning,
              text: l10n.subscriptionCancelledNotice(
                dateFormat.format(status.expiresAt!),
              ),
            ),
          ),
        const SizedBox(height: AppSpacing.l),
        if (!showCloudCard)
          SubscriptionAccountSyncFooter(
            isLinking: _isLinking,
            onLink: _linkSubscription,
            onLogin: _showLoginDialog,
          ),
        const SizedBox(height: AppSpacing.xl),
      ],
    );
  }

  // ============================================================
  // Error
  // ============================================================

  Widget _buildErrorView() {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.xl),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(AppIcons.errorOutline, size: 48, color: context.chroma.danger),
            const SizedBox(height: AppSpacing.l),
            Text(
              l10n.failedToLoadSubscription,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: context.chroma.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.xl),
            SizedBox(
              width: 200,
              child: CtaButton(
                label: l10n.retry,
                onPressed: () => ref.refresh(subscriptionStatusProvider),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ============================================================
  // Helpers — features, pricing, status
  // ============================================================

  static ({double amount, String currency})? _quote(
    double? amount,
    String? currencyCode,
  ) {
    if (amount == null || currencyCode == null) return null;
    return (amount: amount, currency: currencyCode);
  }

  /// Hero amount, or null when no price is known — the hero then renders
  /// `l10n.priceUnavailable`. Never returns a hard-coded amount.
  String? _heroPriceText(
    BillingPackage? monthly,
    BillingPackage? yearly,
    ({double amount, String currency})? liveMonthly,
    ({double amount, String currency})? liveYearly,
  ) {
    if (_selectedPlanId == 'yearly') {
      if (yearly != null) {
        return _formatMonthlyEquivalent(yearly.storeProduct);
      }
      if (liveYearly != null && liveYearly.amount > 0) {
        return formatPlanPrice(
          context,
          liveYearly.amount / 12,
          liveYearly.currency,
        );
      }
      return null;
    }
    if (monthly != null) {
      return monthly.storeProduct.priceString;
    }
    if (liveMonthly != null) {
      return formatPlanPrice(context, liveMonthly.amount, liveMonthly.currency);
    }
    return null;
  }

  /// Monthly equivalent of a yearly product, in the store's own currency.
  String _formatMonthlyEquivalent(BillingProduct product) {
    final yearly = product.price;
    if (yearly <= 0) return product.priceString;
    return formatPlanPrice(context, yearly / 12, product.currencyCode);
  }

  String _resolveCtaText(BillingPackage? monthly, BillingPackage? yearly) {
    final l10n = AppLocalizations.of(context)!;
    if (PlatformUI.isDesktop) {
      return l10n.startFreeTrial;
    }
    final hasTrial =
        (monthly?.storeProduct.hasIntroductoryPrice ?? false) ||
        (yearly?.storeProduct.hasIntroductoryPrice ?? false);
    return hasTrial ? l10n.startFreeTrial : l10n.upgradeToProTitle;
  }

  StatusTone _statusTone(SubscriptionStatus status) {
    if (status.isInGeneralGracePeriod || status.isInSyncGracePeriod) {
      return StatusTone.amber;
    }
    if (status.isCancelled || status.isExpired) {
      return StatusTone.rose;
    }
    return StatusTone.teal;
  }

  List<_DetailRowData> _proDetailsRows(
    SubscriptionStatus status,
    DateFormat dateFormat,
  ) {
    final l10n = AppLocalizations.of(context)!;
    final source = SubscriptionActionSource.fromStatus(status);
    // A canonical promo ends only at its own expiry (null = open-ended); a
    // billing expiry beside it is an older paid term, not the grant's end.
    final expiry = status.planId == 'promo'
        ? status.promoAccessExpiresAt
        : source == SubscriptionActionSource.grant
        ? status.promoAccessExpiresAt ?? status.expiresAt
        : source == SubscriptionActionSource.accountTrial
        ? status.trialExpiresAt
        : status.expiresAt;
    // Cache rows omit auto-renew, and legacy server rows can leave it null.
    // Keep active paid wording until a fresh store result confirms it stops.
    return [
      _DetailRowData(label: l10n.status, value: status.statusDisplayName),
      if (source != SubscriptionActionSource.grant)
        _DetailRowData(label: l10n.plan, value: _planName(status)),
      if (expiry != null)
        _DetailRowData(
          label:
              source == SubscriptionActionSource.grant ||
                  source == SubscriptionActionSource.accountTrial ||
                  status.isCancelled ||
                  status.isExpired ||
                  (!status.autoRenewEnabled &&
                      status.verification.hasFreshStore)
              ? l10n.expires
              : l10n.renews,
          value: dateFormat.format(expiry),
          valueColor: status.isExpiringSoon ? context.chroma.warning : null,
        ),
      if (status.startedAt != null)
        _DetailRowData(
          label: l10n.memberSince,
          value: dateFormat.format(status.startedAt!),
        ),
      if (status.isInGeneralGracePeriod &&
          status.generalGracePeriodRemaining != null)
        _DetailRowData(
          label: l10n.gracePeriodWarning(status.generalGracePeriodRemaining!),
          value: '',
          isWarning: true,
        ),
      if (status.isInSyncGracePeriod && status.syncGracePeriodRemaining != null)
        _DetailRowData(
          label: l10n.syncGracePeriodWarning(status.syncGracePeriodRemaining!),
          value: '',
          isWarning: true,
        ),
    ];
  }

  // ============================================================
  // Subscription actions
  // ============================================================

  String _planName(SubscriptionStatus status) =>
      SubscriptionActionSource.fromStatus(status) ==
          SubscriptionActionSource.grant
      ? AppLocalizations.of(context)!.proGrantedByUnboundChat
      : status.planDisplayName;

  bool get _usesWebBilling => ref.read(accountUsesWebBillingProvider);

  // Read the current snapshot at tap time: a grant can change while this
  // route is open. Missing metadata must not be guessed from the paid plan ID.
  Future<bool> _explainSubscriptionAction(
    String title, {
    bool restoring = false,
  }) async {
    final status = ref.read(subscriptionPresentationProvider).asData?.value;
    if (status == null || status.access == EntitlementDecision.unknown) {
      AppFeedback.info(
        context,
        AppLocalizations.of(context)!.subscriptionBillingUnknown,
      );
      return true;
    }
    final source = SubscriptionActionSource.fromStatus(status.status);
    // Account access does not rule out a store purchase that needs attaching.
    if (restoring &&
        (source == SubscriptionActionSource.grant ||
            source == SubscriptionActionSource.accountTrial)) {
      return false;
    }
    final l10n = AppLocalizations.of(context)!;
    final message = switch (source) {
      SubscriptionActionSource.grant => l10n.subscriptionGrantActions,
      SubscriptionActionSource.accountTrial => l10n.subscriptionTrialActions,
      SubscriptionActionSource.googlePlay
          when _usesWebBilling ||
              defaultTargetPlatform != TargetPlatform.android =>
        l10n.subscriptionOtherStoreActions('Google Play'),
      SubscriptionActionSource.appStore
          when _usesWebBilling ||
              (defaultTargetPlatform != TargetPlatform.iOS &&
                  defaultTargetPlatform != TargetPlatform.macOS) =>
        l10n.subscriptionOtherStoreActions('App Store'),
      SubscriptionActionSource.web when !_usesWebBilling =>
        l10n.subscriptionWebActions,
      _ => null,
    };
    if (message == null) return false;
    // These explanations are longer than a toast. Keep them readable until
    // the person dismisses them, including with large text or a screen reader.
    await showAppDialog<void>(
      context: context,
      builder: (dialogContext) => AppDialog(
        title: title,
        body: Text(message),
        actions: [
          AppDialogButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            label: l10n.ok,
          ),
        ],
      ),
    );
    return true;
  }

  Future<void> _showEmptyRestore() async {
    final l10n = AppLocalizations.of(context)!;
    final status = ref.read(subscriptionPresentationProvider).asData?.value;
    final source = status == null
        ? SubscriptionActionSource.unknown
        : SubscriptionActionSource.fromStatus(status.status);
    if (source == SubscriptionActionSource.grant ||
        source == SubscriptionActionSource.accountTrial) {
      await _explainSubscriptionAction(l10n.restorePurchases);
    } else {
      AppFeedback.info(context, l10n.noPurchasesToRestore);
    }
  }

  void _showUpgradeSheet(BuildContext context) {
    _beginCheckout();
  }

  Future<void> _beginCheckout() async {
    if (_accountGateOpen) return;
    if (ref.read(currentUserProvider) == null) {
      _accountGateOpen = true;
      try {
        await showAccountGate(
          context: context,
          ref: ref,
          entryPoint: 'screen',
          selectedPlanId: _selectedPlanId,
          continueAction: _continueCheckout,
        );
      } catch (error) {
        if (mounted) {
          AppFeedback.error(
            context,
            AppLocalizations.of(context)!.unknownError,
          );
        }
      } finally {
        _accountGateOpen = false;
      }
      return;
    }
    if (_checkoutConnectFailed) {
      await _continueCheckout();
    } else {
      await UpgradeGate.show(context, selectedPlanId: _selectedPlanId);
    }
  }

  Future<void> _continueCheckout() async {
    if (!mounted || _isLoading) return;
    final userId = ref.read(currentUserProvider)?.id;
    setState(() {
      _checkoutConnected = true;
      _checkoutConnectFailed = false;
      _isLoading = true;
    });
    final result = await prepareAccountCheckout(ref);
    if (!mounted) return;
    setState(() => _isLoading = false);
    if (ref.read(currentUserProvider)?.id != userId) {
      AppLogger.instance.event(
        LogEvents.subscriptionAccountGateObserved,
        fields: {
          'phase': LogValue.token('return'),
          'result': LogValue.token('identityMismatch'),
        },
      );
      setState(() => _checkoutConnected = false);
      return;
    }
    switch (result) {
      case AccountCheckoutResult.unavailable:
        setState(() => _checkoutConnectFailed = true);
      case AccountCheckoutResult.alreadyPro:
        AppFeedback.success(
          context,
          AppLocalizations.of(context)!.purchasesRestored,
        );
      case AccountCheckoutResult.ready:
        AppLogger.instance.event(
          LogEvents.subscriptionAccountGateObserved,
          fields: {
            'phase': LogValue.token('return'),
            'result': LogValue.token('continuedToCheckout'),
          },
        );
        await UpgradeGate.show(context, selectedPlanId: _selectedPlanId);
    }
  }

  Future<void> _showLoginDialog() async {
    await signInThenContinue(
      context: context,
      ref: ref,
      action: PendingIdentityAction(
        kind: PendingIdentityActionKind.purchase,
        requestedFromIdentity: ref.read(localDataIdentityProvider),
        requestedAt: DateTime.now(),
      ),
      showAuthDialog: ref.read(identityDialogLauncherProvider),
      continueAction: () {
        if (mounted) setState(() {});
      },
    );
  }

  Future<void> _startCloudAccountLink(
    SubscriptionStatus status, {
    bool anonymous = false,
    bool capture = true,
  }) async {
    if (_accountGateOpen) return;
    _accountGateOpen = true;
    final controller = ref.read(cloudAccountLinkProvider.notifier);
    try {
      if (capture && !await controller.capture(status)) return;
      if (!mounted) return;
      await signInThenContinue(
        context: context,
        ref: ref,
        action: PendingIdentityAction(
          kind: PendingIdentityActionKind.linkSubscription,
          requestedFromIdentity: ref.read(localDataIdentityProvider),
          requestedAt: DateTime.now(),
          accountGate: true,
          allowPurchaseAccountSwitch: !capture,
        ),
        showAuthDialog: anonymous
            ? ref.read(accountGateAnonymousLauncherProvider)
            : ref.read(identityDialogLauncherProvider),
        continueAction: _confirmCloudAccountLink,
      );
      // log-hygiene: ignore routeFailed records the typed failure and error.
    } catch (error) {
      controller.routeFailed(error);
    } finally {
      _accountGateOpen = false;
    }
  }

  Future<void> _confirmCloudAccountLink() async {
    final result = await ref.read(cloudAccountLinkProvider.notifier).link();
    if (!mounted) return;
    if (result == PurchaseLinkResult.done) {
      AppFeedback.success(
        context,
        AppLocalizations.of(context)!.subscriptionLinkedSuccess,
      );
    }
  }

  Future<void> _linkSubscription() async {
    final l10n = AppLocalizations.of(context)!;
    final success = await runGuardedAction<({bool signedIn, bool linked})>(
      context,
      event: LogEvents.subscriptionLinkFailed,
      within: InteractionBudgets.network,
      setBusy: (busy) => setState(() => _isLinking = busy),
      failureMessage: (l10n) => l10n.failedToLinkSubscription,
      action: () async {
        if (PlatformUI.isDesktop) {
          final userId = ref.read(currentUserProvider)?.id;
          if (userId == null) return (signedIn: false, linked: false);
          final desktopService = ref.read(desktopSubscriptionServiceProvider);
          final status = await desktopService.checkEntitlement(userId);
          return (signedIn: true, linked: status.isPro);
        }

        final revenueCat = ref.read(revenueCatServiceProvider);
        final linked = await revenueCat.linkToAccount();
        return (signedIn: true, linked: linked);
      },
    );
    if (success == null || !mounted) return;

    if (!success.signedIn) {
      AppFeedback.warning(context, l10n.signInToSubscribe);
    } else if (success.linked) {
      ref.invalidate(subscriptionStatusProvider);
      ref.invalidate(subscriptionLinkedProvider);
      AppFeedback.success(context, l10n.subscriptionLinkedSuccess);
    } else {
      AppFeedback.error(context, l10n.failedToLinkSubscription);
    }
  }

  Future<void> _restorePurchases({bool fromAccountGate = false}) async {
    final l10n = AppLocalizations.of(context)!;
    final signedOut = ref.read(currentUserProvider) == null;
    if (signedOut && _usesWebBilling) {
      AppLogger.instance.event(
        LogEvents.subscriptionSignedOutRestoreObserved,
        fields: {'result': LogValue.token('webBillingNoDevicePurchase')},
      );
      await _restoreAccountGate();
      return;
    }
    if ((!signedOut &&
            !fromAccountGate &&
            await _explainSubscriptionAction(
              l10n.restorePurchases,
              restoring: true,
            )) ||
        !mounted) {
      return;
    }

    if (_usesWebBilling) {
      final restore = await runGuardedAction<({SubscriptionStatus? status})>(
        context,
        event: LogEvents.subscriptionRestoreFailed,
        within: InteractionBudgets.network,
        setBusy: (busy) => setState(() => _isLoading = busy),
        failureMessage: (l10n) => l10n.failedToLoadSubscription,
        action: () async {
          final userId = ref.read(currentUserProvider)?.id;
          if (userId == null) {
            return (status: null);
          }
          final desktopService = ref.read(desktopSubscriptionServiceProvider);
          final status = await desktopService.checkEntitlement(userId);
          return (status: status);
        },
      );
      if (restore == null || !mounted) return;

      final status = restore.status;
      if (status == null) {
        AppFeedback.warning(context, l10n.signInToSubscribe);
        return;
      }

      if (status.isPro) {
        ref.invalidate(subscriptionStatusProvider);
        AppFeedback.success(context, l10n.purchasesRestored);
      } else if (status.verification.hasFreshStore) {
        await _showEmptyRestore();
      } else {
        AppFeedback.error(context, l10n.failedToLoadSubscription);
      }
      return;
    }

    final notifier = ref.read(subscriptionNotifierProvider.notifier);
    final result = await runGuardedAction<AppPurchaseResult>(
      context,
      event: LogEvents.subscriptionRestoreFailed,
      within: InteractionBudgets.network,
      setBusy: (busy) => setState(() => _isLoading = busy),
      failureMessage: (l10n) => l10n.failedToLoadSubscription,
      action: notifier.restorePurchases,
    );
    if (result == null || !mounted) return;

    switch (result) {
      case PurchaseSuccess():
        if (signedOut) {
          AppLogger.instance.event(
            LogEvents.subscriptionSignedOutRestoreObserved,
            fields: {'result': LogValue.token('storeFound')},
          );
        }
        AppFeedback.success(context, l10n.purchasesRestored);
      case PurchaseFailure(
        errorCode: PurchaseFailure.nothingToRestoreErrorCode,
      ):
        if (signedOut) {
          AppLogger.instance.event(
            LogEvents.subscriptionSignedOutRestoreObserved,
            fields: {'result': LogValue.token('storeNone')},
          );
          await _restoreAccountGate(
            storeNotFound: defaultTargetPlatform == TargetPlatform.android
                ? 'Google Play'
                : 'App Store',
          );
        } else {
          await _showEmptyRestore();
        }
      case PurchaseFailure(errorCode: final errorCode):
        AppLogger.instance.event(
          LogEvents.subscriptionRestoreFailed,
          fields: {'errorCode': LogValue.token(errorCode ?? 'none')},
        );
        AppFeedback.error(context, l10n.purchaseFailed);
      case PurchaseCancelled():
        break;
    }
  }

  Future<void> _restoreAccountGate({String? storeNotFound}) async {
    if (_accountGateOpen) return;
    _accountGateOpen = true;
    try {
      await showAccountGate(
        context: context,
        ref: ref,
        entryPoint: 'screen',
        restoring: true,
        storeNotFound: storeNotFound,
        continueAction: () => _restorePurchases(fromAccountGate: true),
      );
    } catch (error) {
      if (mounted) {
        AppFeedback.error(
          context,
          AppLocalizations.of(context)!.failedToLoadSubscription,
        );
      }
    } finally {
      _accountGateOpen = false;
    }
  }

  Future<void> _openSubscriptionManagement() async {
    final l10n = AppLocalizations.of(context)!;
    if (await _explainSubscriptionAction(l10n.manageSubscription) || !mounted) {
      return;
    }
    final opened = await boundedOr<bool?>(
      Future<bool>.sync(() async {
        String? url;

        if (_usesWebBilling) {
          final userId = ref.read(currentUserProvider)?.id;
          if (userId != null) {
            final desktopService = ref.read(desktopSubscriptionServiceProvider);
            url = await desktopService.getManagementUrl(userId);
          }
        } else {
          url = await ref.read(subscriptionManagementUrlProvider.future);
        }

        if (url == null) return false;
        final uri = Uri.parse(url);
        if (!await canLaunchUrl(uri)) return false;
        return launchUrl(uri, mode: LaunchMode.externalApplication);
      }),
      fallback: null,
      within: InteractionBudgets.network,
      onFailure: LogEvents.subscriptionManagementUnavailable,
    );
    if (opened == true || !mounted) return;
    if (opened == false) {
      AppLogger.instance.event(LogEvents.subscriptionManagementUnavailable);
    }

    final status = ref.read(subscriptionPresentationProvider).asData?.value;
    if (status == null ||
        SubscriptionActionSource.fromStatus(status.status) ==
            SubscriptionActionSource.unknown) {
      AppFeedback.info(context, l10n.subscriptionBillingUnknown);
    } else {
      AppFeedback.error(context, l10n.couldNotOpenManagement);
    }
  }
}

// ============================================================
// Top bar
// ============================================================

class _TopBar extends StatelessWidget {
  final String title;
  final VoidCallback onBack;
  final VoidCallback? onClose;

  const _TopBar({required this.title, required this.onBack, this.onClose});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: context.chroma.borderSubtle, width: 1),
        ),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(8, 10, 12, 10),
        child: Row(
          children: [
            Interactive(
              style: InteractiveStyle.iconGhost,
              onTap: onBack,
              semanticLabel: l10n.back,
              child: Transform.flip(
                flipX: Directionality.of(context) == ui.TextDirection.rtl,
                child: const Icon(AppIcons.arrowBack, size: 22),
              ),
            ),
            const SizedBox(width: AppSpacing.s),
            Expanded(
              child: Text(
                title,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: context.chroma.textPrimary,
                  letterSpacing: -0.1,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (onClose != null)
              Interactive(
                style: InteractiveStyle.iconGhost,
                onTap: onClose,
                semanticLabel: l10n.close,
                child: const Icon(AppIcons.close, size: 20),
              ),
          ],
        ),
      ),
    );
  }
}

// ============================================================
// Subscription details block — hair-separated label/value rows.
// ============================================================

class _DetailRowData {
  final String label;
  final String value;
  final Color? valueColor;
  final bool isWarning;

  _DetailRowData({
    required this.label,
    required this.value,
    this.valueColor,
    this.isWarning = false,
  });
}

class _DetailsBlock extends StatelessWidget {
  final List<_DetailRowData> rows;
  const _DetailsBlock({required this.rows});

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        for (var i = 0; i < rows.length; i++)
          _DetailsRow(data: rows[i], showTopBorder: i == 0),
      ],
    );
  }
}

class _DetailsRow extends StatelessWidget {
  final _DetailRowData data;
  final bool showTopBorder;
  const _DetailsRow({required this.data, this.showTopBorder = false});

  @override
  Widget build(BuildContext context) {
    if (data.isWarning) {
      return DecoratedBox(
        decoration: BoxDecoration(
          border: Border(
            top: showTopBorder
                ? BorderSide(color: context.chroma.borderSubtle, width: 1)
                : BorderSide.none,
            bottom: BorderSide(color: context.chroma.borderSubtle, width: 1),
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.l,
            vertical: AppSpacing.m,
          ),
          child: Row(
            children: [
              Icon(AppIcons.warning, size: 16, color: context.chroma.warning),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Text(
                  data.label,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12,
                    color: context.chroma.warning,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(
          top: showTopBorder
              ? BorderSide(color: context.chroma.borderSubtle, width: 1)
              : BorderSide.none,
          bottom: BorderSide(color: context.chroma.borderSubtle, width: 1),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.l,
          vertical: AppSpacing.m,
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                data.label,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 13,
                  color: context.chroma.textTertiary,
                  height: 1.4,
                ),
              ),
            ),
            Expanded(
              flex: 2,
              child: Text(
                data.value,
                textAlign: TextAlign.end,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: data.valueColor ?? context.chroma.textPrimary,
                  height: 1.4,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ============================================================
// "App features only" caption — clarifies the subscription does not
// include AI model usage, which is billed through the user's own API key.
// ============================================================

class _ExcludesModelUsageCaption extends StatelessWidget {
  const _ExcludesModelUsageCaption();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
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
    );
  }
}

// ============================================================
// Notice card (cancelled subscription warning).
// ============================================================

enum _NoticeTone { warning }

class _NoticeCard extends StatelessWidget {
  final IconData icon;
  final _NoticeTone tone;
  final String text;

  const _NoticeCard({
    required this.icon,
    required this.tone,
    required this.text,
  });

  @override
  Widget build(BuildContext context) {
    final color = tone == _NoticeTone.warning
        ? context.chroma.warning
        : context.chroma.accent;
    final bg = tone == _NoticeTone.warning
        ? context.chroma.warningContainer
        : context.chroma.accentContainer;
    return Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: AppRadius.rM,
        border: Border.all(color: color.withValues(alpha: 0.4), width: 1),
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                color: color,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
