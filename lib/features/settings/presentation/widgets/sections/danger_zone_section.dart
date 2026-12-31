// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/async/bounded.dart';
import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/interaction_budgets.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/errors/exceptions.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../../../services/subscription/subscription_providers.dart';
import '../../../../../services/sync/sync_providers.dart';
import '../../../../../shared/utils/app_overlays.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import '../../../../../shared/widgets/async_value_view.dart';
import '../../../../chat/presentation/providers/chat_providers.dart';
import '../../../../subscription/presentation/screens/subscription_screen.dart';
import '../../../data/providers/settings_sync_controller.dart';
import '../../../../../core/config/paywall_copy.dart';
import '../settings_card.dart';
import '../dialog_primitives.dart';
import '../settings_row.dart';

/// Mobile-shell wrapper for the "Danger zone" section: delete-all-chats
/// plus account-deletion (visible only when signed in).
class DangerZoneSection extends StatelessWidget {
  const DangerZoneSection({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(
            AppSpacing.l,
            18,
            AppSpacing.l,
            AppSpacing.s,
          ),
          child: Text(
            l10n.dangerZone.toUpperCase(),
            style: AppTypography.sectionHeader.copyWith(
              color: context.chroma.danger,
            ),
          ),
        ),
        SettingsCard(children: dangerZoneSectionTiles()),
      ],
    );
  }
}

/// Tile list for the Danger zone section. Shared by [DangerZoneSection]
/// (mobile) and `DesktopSettingsShell`'s per-category page.
List<Widget> dangerZoneSectionTiles() {
  return const [_DeleteAllConversationsTile(), _DeleteAccountTile()];
}

class _DeleteAllConversationsTile extends ConsumerWidget {
  const _DeleteAllConversationsTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsRow(
      icon: AppIcons.deleteForever,
      iconColor: context.chroma.danger,
      title: l10n.deleteAllConversations,
      titleColor: context.chroma.danger,
      subtitle: l10n.permanentlyRemoveAllChatHistory,
      showChevron: false,
      onTap: () => _confirm(context, ref),
    );
  }

  void _confirm(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    var confirmation = '';
    showAppDialog(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AppDialog(
          icon: AppIcons.deleteForever,
          iconColor: dialogContext.chroma.danger,
          title: l10n.deleteAllConversationsConfirm,
          body: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.deleteAllConversationsWarning),
              const SizedBox(height: 12),
              Text(
                l10n.deleteAccountTypeToConfirm,
                style: AppTypography.supporting.copyWith(
                  color: dialogContext.chroma.textSecondary,
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                key: const ValueKey('delete-all-confirmation'),
                textCapitalization: TextCapitalization.characters,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(),
                onChanged: (value) =>
                    setDialogState(() => confirmation = value),
              ),
            ],
          ),
          actions: [
            AppDialogButton(
              label: l10n.cancel,
              variant: AppDialogButtonVariant.ghost,
              onPressed: () => Navigator.pop(dialogContext),
            ),
            AppDialogButton(
              label: l10n.deleteAllConversations,
              variant: AppDialogButtonVariant.destructive,
              onPressed: confirmation.trim().toUpperCase() == 'DELETE'
                  ? () async {
                      Navigator.pop(dialogContext);
                      await _deleteAll(context, ref, l10n: l10n);
                    }
                  : null,
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _deleteAll(
    BuildContext context,
    WidgetRef ref, {
    required AppLocalizations l10n,
  }) async {
    try {
      await bounded<void>(
        ref.read(conversationRepositoryProvider).deleteAllConversations(),
        within: InteractionBudgets.storage,
        onTimeout: LogEvents.settingsDeleteAllConversationsFailed,
      );
      ref.invalidate(conversationsProvider);
      if (!context.mounted) return;
      AppFeedback.success(context, l10n.allConversationsDeleted);
    } on Object {
      if (!context.mounted) return;
      AppFeedback.error(context, l10n.failedToDeleteConversations);
    }
  }
}

class _DeleteAccountTile extends ConsumerWidget {
  const _DeleteAccountTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    // Account existence is independent of encryption/sync readiness and of
    // whether this widget subscribed before the last auth event.
    final bool signedIn;
    try {
      signedIn = ref.watch(isSyncAuthenticatedProvider);
      // log-hygiene: ignore AsyncValueView.view logs and renders this failure.
    } on Object catch (error, stackTrace) {
      return AsyncError<void>(error, stackTrace).view(
        data: (_) => const SizedBox.shrink(),
        event: LogEvents.uiSectionUnavailable,
        fields: {
          'entityKind': LogValue.token('settings_delete_account'),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
    }
    if (!signedIn) {
      AppLogger.instance.event(
        LogEvents.settingsAccountDeletionVisibilityObserved,
        fields: {'reason': LogValue.token('signed_out')},
      );
      return const SizedBox.shrink();
    }
    return SettingsRow(
      icon: AppIcons.deleteForever,
      iconColor: context.chroma.danger,
      title: l10n.deleteAccount,
      titleColor: context.chroma.danger,
      subtitle: l10n.deleteAccountSubtitle,
      showChevron: false,
      onTap: () => _confirm(context, ref),
    );
  }

  Future<void> _confirm(BuildContext context, WidgetRef ref) async {
    final l10n = AppLocalizations.of(context)!;
    final now = DateTime.now();
    var subscription = ref.read(subscriptionStatusProvider).value;
    try {
      subscription = await ref.read(subscriptionStatusProvider.future);
    } on Object catch (error) {
      // Preserve the last usable same-account status if refresh is unavailable.
      // This decides whether the user is warned to cancel an active store
      // subscription before deletion, so a failed refresh must not be silent.
      AppLogger.instance.event(
        LogEvents.subscriptionAccountDeletionStatusDegraded,
        error: error,
        localErrorDetail: true,
      );
    }
    if (!context.mounted) return;
    // Builds that sell no subscription must not show subscription copy or a
    // dead entry point into the (self-disabling) paywall screen. Hidden, not
    // removed — the dialog branch and the route both stay.
    final mustCancelSubscription =
        PaywallCopy.showPaidFeatureReminders &&
        subscription?.autoRenewEnabled == true &&
        subscription?.isActivePaidAt(now) == true;
    final controller = TextEditingController();
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setState) {
          final canDelete = controller.text.trim().toUpperCase() == 'DELETE';
          return AlertDialog(
            scrollable: true,
            icon: Icon(
              AppIcons.warningAmberRounded,
              color: dialogContext.chroma.danger,
              size: 48,
            ),
            title: Text(l10n.deleteAccountConfirmTitle),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(l10n.deleteAccountWarning),
                if (mustCancelSubscription) ...[
                  const SizedBox(height: 16),
                  AppCallout(
                    tone: CalloutTone.warning,
                    icon: AppIcons.warningAmberRounded,
                    message: l10n.deleteAccountStoreSubscriptionWarning,
                  ),
                ],
                const SizedBox(height: 16),
                TextField(
                  controller: controller,
                  textCapitalization: TextCapitalization.characters,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    hintText: l10n.deleteAccountTypeToConfirm,
                    border: const OutlineInputBorder(),
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ],
            ),
            actions: [
              if (mustCancelSubscription)
                TextButton(
                  onPressed: () {
                    Navigator.pop(dialogContext, false);
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const SubscriptionScreen(),
                      ),
                    );
                  },
                  child: Text(l10n.manageSubscription),
                ),
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: Text(l10n.cancel),
              ),
              FilledButton(
                style: AppButtonStyles.danger(dialogContext.chroma),
                onPressed: canDelete
                    ? () => Navigator.pop(dialogContext, true)
                    : null,
                child: Text(l10n.deleteAccount),
              ),
            ],
          );
        },
      ),
    );

    if (confirmed != true) return;
    if (!context.mounted) return;
    await _delete(context, ref);
  }

  Future<void> _delete(BuildContext context, WidgetRef ref) async {
    final navigator = Navigator.of(context);
    final l10n = AppLocalizations.of(context)!;
    final container = ref.container;
    final syncController = container.read(settingsSyncControllerProvider);
    void showFailure(String? code) {
      if (!context.mounted) return;
      AppFeedback.error(
        context,
        code == AppErrorCode.localAccountDeletionCutoverFailed
            ? l10n.syncAccountWipeHandlingFailed
            : l10n.failedToDeleteAccount,
      );
    }

    try {
      // Server deletion and complete local erasure are one coordinated
      // fail-closed cutover; success means Guest is already active.
      final result = await syncController.deleteAccount();
      if (!result.success) {
        AppLogger.instance.event(
          LogEvents.authAccountDeletionFailed,
          fields: {
            'errorCode': LogValue.errorCode(
              result.errorCode ?? AppErrorCode.accountDeletionFailed,
            ),
          },
          error: result.error,
          stackTrace: StackTrace.current,
        );
        showFailure(result.errorCode);
        return;
      }

      if (!context.mounted) return;
      AppFeedback.success(context, l10n.accountDeleted);
      navigator.popUntil((route) => route.isFirst);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.authAccountDeletionFailed,
        fields: {
          'errorCode': LogValue.errorCode(
            error is LoggableError
                ? error.errorCode
                : AppErrorCode.accountDeletionFailed,
          ),
        },
        error: error,
        stackTrace: stackTrace,
      );
      showFailure(error is LoggableError ? error.errorCode : null);
    }
  }
}
