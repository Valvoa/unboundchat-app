// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/errors/exceptions.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../core/config/app_config.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/layout_class.dart';
import '../../../../../core/config/page_transitions.dart';
import '../../../../../core/navigation/app_routes.dart';
import '../../../../../core/widgets/section_header.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../../../services/sync/sync_providers.dart';
import '../../../../../services/subscription/subscription_providers.dart';
import '../../../../../shared/utils/app_overlays.dart';
import '../../../../../shared/widgets/async_value_view.dart';
import '../../screens/email_auth_screen.dart';
import '../../../../subscription/data/providers/device_management_provider.dart';
import '../../../../subscription/presentation/screens/device_management_screen.dart';
import '../settings_card.dart';
import '../settings_row.dart';
import '../settings_tag.dart';

/// Mobile-shell wrapper for the "Account" section: renders the section
/// header plus a [SettingsCard] containing the account tiles. The desktop
/// shell calls [accountSectionTiles] directly so it
/// can provide its own chrome.
class AccountSection extends ConsumerWidget {
  const AccountSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: l10n.account),
        SettingsCard(
          children: accountSectionTiles(
            showDevices: ref.watch(isSyncAuthenticatedProvider),
          ),
        ),
      ],
    );
  }
}

/// Tile list for the Account section. Shared by [AccountSection] (mobile)
/// and `DesktopSettingsShell`'s per-category page.
List<Widget> accountSectionTiles({required bool showDevices}) {
  return [
    if (AppConfig.kSubscriptionsEnabled) const _SubscriptionTile(),
    if (showDevices) const _DevicesTile(),
    const _AnonymousAccountTile(),
  ];
}

class _DevicesTile extends ConsumerWidget {
  const _DevicesTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(isSyncAuthenticatedProvider)) {
      return const SizedBox.shrink();
    }
    final l10n = AppLocalizations.of(context)!;
    final subtitle = ref
        .watch(userDevicesProvider)
        .when(
          data: (devices) => AppConfig.kSubscriptionsEnabled
              ? l10n.signedInDeviceCount(devices.length)
              : '${l10n.signedInDevices}: ${devices.length}',
          loading: () => l10n.loading,
          error: (error, _) {
            AppLogger.instance.event(
              LogEvents.uiSectionUnavailable,
              fields: {
                'entityKind': LogValue.token('account_section'),
                'errorRuntimeType': LogValue.errorType(error),
                'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
              },
              error: error,
            );
            return l10n.failedToLoadDevices;
          },
        );
    return SettingsRow(
      icon: AppIcons.devices,
      title: l10n.devices,
      subtitle: subtitle,
      semanticLabel: '${l10n.devices}. $subtitle',
      onTap: () {
        // Split settings own a pane navigator; keep the category rail mounted.
        if (AppLayoutClass.of(context).isSplit) {
          Navigator.push(
            context,
            platformPageRoute(
              settings: const RouteSettings(name: DevicesRoute.path),
              builder: (_) => const DeviceManagementScreen(),
            ),
          );
        } else {
          context.pushRoute(const DevicesRoute());
        }
      },
    );
  }
}

class _AnonymousAccountTile extends ConsumerWidget {
  const _AnonymousAccountTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(isAnonymousSyncAccountProvider)) {
      return const SizedBox.shrink();
    }
    final l10n = AppLocalizations.of(context)!;
    return SettingsRow(
      icon: AppIcons.shieldOutlined,
      title: l10n.anonymousAccount,
      subtitle: l10n.anonymousEmailCreatesSeparateAccount,
      semanticLabel:
          '${l10n.anonymousAccount}. '
          '${l10n.anonymousEmailCreatesSeparateAccount}',
      onTap: () => _confirmSeparateAccount(context, l10n),
    );
  }

  Future<void> _confirmSeparateAccount(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    final navigator = Navigator.of(context);
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(l10n.yourRecoveryPhrase),
        content: Text(
          '${l10n.anonymousEmailCreatesSeparateAccount}\n\n'
          '${l10n.recoveryPhraseWarning}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.saveRecoveryPhrase),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    await navigator.push<bool>(
      platformPageRoute(
        builder: (_) => const EmailAuthScreen(initiallySignUp: true),
      ),
    );
  }
}

class _SubscriptionTile extends ConsumerWidget {
  const _SubscriptionTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final presentationAsync = ref.watch(subscriptionPresentationProvider);
    final l10n = AppLocalizations.of(context)!;

    return presentationAsync.view(
      data: (presentation) => presentation.access == EntitlementDecision.unknown
          ? _buildUnknown(context, ref, l10n)
          : _build(context, ref, presentation, l10n),
      loading: () => _buildLoading(l10n),
      event: LogEvents.uiSectionUnavailable,
      fields: {'section': LogValue.token('settings_subscription_tile')},
      degradedInstead: () => SettingsRow(
        icon: AppIcons.cardMembership,
        title: l10n.subscription,
        subtitle: l10n.errorCheckingStatus,
        onTap: () => _open(context),
      ),
      degradedBecause: 'plan_unknown_must_not_claim_free_plan',
    );
  }

  Widget _buildUnknown(
    BuildContext context,
    WidgetRef ref,
    AppLocalizations l10n,
  ) {
    final subtitle = ref.watch(isSyncAuthenticatedProvider)
        ? l10n.subscriptionBillingUnknown
        : l10n.signInToSubscribe;
    return SettingsRow(
      icon: AppIcons.cardMembership,
      title: l10n.subscription,
      subtitle: subtitle,
      semanticLabel: '${l10n.subscription}. $subtitle',
      onTap: () => _open(context),
    );
  }

  Widget _buildLoading(AppLocalizations l10n) {
    return SettingsRow(
      icon: AppIcons.cardMembership,
      title: l10n.subscription,
      subtitle: l10n.loading,
      showChevron: false,
      trailing: const SizedBox(
        width: 16,
        height: 16,
        child: CircularProgressIndicator(strokeWidth: 2),
      ),
    );
  }

  Widget _build(
    BuildContext context,
    WidgetRef ref,
    SubscriptionPresentationState presentation,
    AppLocalizations l10n,
  ) {
    final status = presentation.status;
    final isInGrace = ref.watch(isInGracePeriodProvider);
    final hasProAccess = presentation.access == EntitlementDecision.granted;

    if (isInGrace) {
      return SettingsRow(
        icon: AppIcons.warning,
        title: l10n.subscription,
        subtitle: l10n.renewToKeepProFeatures,
        trailing: const SettingsTag('PRO'),
        showChevron: false,
        onTap: () => _open(context),
      );
    }

    if (hasProAccess && status.planId == 'trial') {
      final now = ref.watch(entitlementClockProvider);
      final daysLeft = status.trialDaysRemainingAt(now) ?? 0;
      return SettingsRow(
        icon: AppIcons.workspacePremium,
        title: l10n.proFreeTrial,
        subtitle: l10n.trialDaysRemaining(daysLeft),
        trailing: const SettingsTag('PRO'),
        showChevron: false,
        onTap: () => _open(context),
      );
    }

    if (hasProAccess) {
      return SettingsRow(
        icon: AppIcons.workspacePremium,
        title: l10n.subscription,
        subtitle: status.planDisplayName,
        trailing: const SettingsTag('PRO'),
        showChevron: false,
        onTap: () => _open(context),
      );
    }

    final trialAvailable = ref.watch(trialAvailableProvider);
    if (trialAvailable) {
      return SettingsRow(
        icon: AppIcons.workspacePremium,
        title: l10n.upgradeToPro,
        subtitle: l10n.try30DaysFree,
        trailing: SettingsTag(l10n.tryFreeTag),
        showChevron: false,
        onTap: () => _open(context),
      );
    }

    return SettingsRow(
      icon: AppIcons.workspacePremium,
      title: l10n.upgradeToPro,
      subtitle: l10n.unlockAllFeatures,
      onTap: () => _open(context),
    );
  }

  void _open(BuildContext context) =>
      context.pushRoute(const SubscriptionRoute());
}
