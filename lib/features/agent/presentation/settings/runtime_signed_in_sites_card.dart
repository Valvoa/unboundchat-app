// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../../settings/presentation/widgets/settings_card.dart';
import '../../../settings/presentation/widgets/settings_row.dart';
import '../../data/providers/agent_browser_controls_provider.dart';
import 'runtime_settings_card_note.dart';

/// Settings → Agent: the sites the agent's private browser is signed in to,
/// each with Forget, plus a confirmed Forget all.
///
/// Replaces the legacy "Stay signed in" switch (refinement §2c): the list is
/// the control.
class RuntimeSignedInSitesCard extends ConsumerStatefulWidget {
  /// Creates the card. [description] leads the card when given.
  const RuntimeSignedInSitesCard({super.key, this.description});

  /// Optional explanation shown at the top of the card.
  final String? description;

  /// Key prefix of each site's Forget button; the site follows a dot.
  static const forgetKeyPrefix = 'runtimeSettings.sites.forget';

  /// Key of the Forget all row.
  static const forgetAllKey = ValueKey('runtimeSettings.sites.forgetAll');

  @override
  ConsumerState<RuntimeSignedInSitesCard> createState() =>
      _RuntimeSignedInSitesCardState();
}

class _RuntimeSignedInSitesCardState
    extends ConsumerState<RuntimeSignedInSitesCard> {
  bool _busy = false;

  void _setBusy(bool value) {
    if (mounted) setState(() => _busy = value);
  }

  Future<void> _forget(String site) async {
    final l10n = AppLocalizations.of(context)!;
    final done = await runGuardedAction<bool>(
      context,
      event: LogEvents.agentBrowserSitesFailed,
      within: InteractionBudgets.network,
      setBusy: _setBusy,
      action: () async {
        await ref.read(agentBrowserControlsProvider).forgetSite(site);
        return true;
      },
      failureMessage: (l10n) => l10n.agentBrowserForgetFailed,
    );
    ref.invalidate(agentBrowserSignedInSitesProvider);
    if (done == true && mounted) {
      AppFeedback.success(context, l10n.agentBrowserSiteForgotten(site));
    }
  }

  Future<void> _forgetAll() async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => AppDialog(
        icon: AppIcons.deleteOutline,
        iconColor: dialogContext.chroma.danger,
        title: l10n.agentBrowserForgetAllTitle,
        body: Text(
          l10n.agentBrowserForgetAllBody,
          style: AppTypography.supporting.copyWith(
            color: dialogContext.chroma.textSecondary,
          ),
        ),
        actions: [
          AppDialogButton(
            label: l10n.cancel,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => Navigator.pop(dialogContext, false),
          ),
          AppDialogButton(
            label: l10n.agentBrowserForgetAllConfirm,
            variant: AppDialogButtonVariant.destructive,
            onPressed: () => Navigator.pop(dialogContext, true),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final done = await runGuardedAction<bool>(
      context,
      event: LogEvents.agentBrowserSitesFailed,
      within: InteractionBudgets.network,
      setBusy: _setBusy,
      action: () async {
        await ref.read(agentBrowserControlsProvider).forgetAllSites();
        return true;
      },
      failureMessage: (l10n) => l10n.agentBrowserForgetFailed,
    );
    ref.invalidate(agentBrowserSignedInSitesProvider);
    if (done == true && mounted) {
      AppFeedback.success(context, l10n.agentBrowserAllSitesForgotten);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final sites = ref.watch(agentBrowserSignedInSitesProvider);
    final chroma = context.chroma;
    final description = widget.description;
    return SettingsCard(
      children: [
        if (description != null)
          RuntimeSettingsCardNote(description, divider: true),
        ...sites.when(
          skipLoadingOnRefresh: false,
          skipLoadingOnReload: false,
          data: (list) => list.isEmpty
              ? [_CardMessage(text: l10n.agentBrowserSitesEmpty)]
              : [
                  for (final site in list)
                    SettingsRow(
                      icon: AppIcons.language,
                      title: site,
                      showChevron: false,
                      trailing: _ForgetButton(
                        site: site,
                        enabled: !_busy,
                        onPressed: () => _forget(site),
                      ),
                    ),
                  SettingsRow(
                    key: RuntimeSignedInSitesCard.forgetAllKey,
                    icon: AppIcons.deleteOutline,
                    title: l10n.agentBrowserForgetAllSites,
                    iconColor: chroma.danger,
                    titleColor: chroma.danger,
                    showChevron: false,
                    onTap: _busy ? null : _forgetAll,
                  ),
                ],
          loading: () => [_CardMessage(text: l10n.loading)],
          error: (error, _) {
            AppLogger.instance.event(
              LogEvents.uiSectionUnavailable,
              fields: {
                'entityKind': LogValue.token('runtime_signed_in_sites_card'),
                'errorRuntimeType': LogValue.errorType(error),
                'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
              },
              error: error,
            );
            return [_CardMessage(text: l10n.agentBrowserSitesLoadFailed)];
          },
        ),
      ],
    );
  }
}

class _ForgetButton extends StatelessWidget {
  const _ForgetButton({
    required this.site,
    required this.enabled,
    required this.onPressed,
  });

  final String site;
  final bool enabled;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    return Semantics(
      button: true,
      enabled: enabled,
      label: l10n.agentBrowserForgetSiteSemantic(site),
      excludeSemantics: true,
      child: TextButton(
        key: ValueKey('${RuntimeSignedInSitesCard.forgetKeyPrefix}.$site'),
        onPressed: enabled ? onPressed : null,
        style: TextButton.styleFrom(
          foregroundColor: chroma.textSecondary,
          minimumSize: const Size(44, 44),
          visualDensity: VisualDensity.standard,
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.m),
          textStyle: AppTypography.controlValue.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        child: Text(l10n.agentBrowserForgetSite),
      ),
    );
  }
}

class _CardMessage extends StatelessWidget {
  const _CardMessage({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.l),
      child: Text(
        text,
        style: AppTypography.supporting.copyWith(
          color: context.chroma.textTertiary,
        ),
      ),
    );
  }
}
