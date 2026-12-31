// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/widgets/interactive.dart';
import '../../../../../services/sync/sync_providers.dart';
import '../../../../../shared/utils/app_overlays.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import '../../../data/providers/settings_sync_controller.dart';
import '../../../data/providers/settings_privacy_controller.dart';
import '../settings_card.dart';
import '../settings_toggle_row.dart';

class DeviceManagementSection extends ConsumerStatefulWidget {
  final String userEmail;
  final VoidCallback onSignOut;
  final bool showAttachmentToggle;

  const DeviceManagementSection({
    super.key,
    required this.userEmail,
    required this.onSignOut,
    this.showAttachmentToggle = false,
  });

  @override
  ConsumerState<DeviceManagementSection> createState() =>
      _DeviceManagementSectionState();
}

class _DeviceManagementSectionState
    extends ConsumerState<DeviceManagementSection> {
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
          child: _AccountCard(
            userEmail: widget.userEmail,
            accountLabel: l10n.syncAccount,
            signOutLabel: l10n.signOut,
            onSignOut: widget.onSignOut,
          ),
        ),
        if (widget.showAttachmentToggle)
          SettingsCard(
            children: [
              SettingsToggleRow(
                icon: AppIcons.attachFile,
                title: l10n.syncAttachments,
                subtitle: l10n.syncAttachmentsDescription,
                subtitleMaxLines: null,
                value: ref.watch(attachmentSyncEnabledProvider),
                onChanged: ref.watch(settingsPrivacyControllerProvider)
                    ? null
                    : _handleAttachmentSyncChanged,
              ),
            ],
          ),
      ],
    );
  }

  Future<void> _handleAttachmentSyncChanged(bool value) async {
    final l10n = AppLocalizations.of(context)!;
    final controller = ref.read(settingsPrivacyControllerProvider.notifier);
    if (!value) {
      final confirmed = await _showDeleteAttachmentsConfirmation();
      if (!confirmed || !mounted) return;
      if (mounted) {
        final messenger = ScaffoldMessenger.of(context);
        messenger.showSnackBar(
          SnackBar(
            content: Row(
              children: [
                SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: context.chroma.accent,
                  ),
                ),
                const SizedBox(width: AppSpacing.m),
                Text(l10n.deletingAttachments),
              ],
            ),
            duration: const Duration(seconds: 30),
          ),
        );
      }

      late final SettingsAttachmentDeleteResult result;
      try {
        result = await Future<SettingsAttachmentDeleteResult>.sync(
          () => controller.setAttachmentSyncEnabled(false),
        );
      } on Object {
        // The account controller reports deletion and persistence failures.
        if (mounted) {
          AppFeedback.error(context, l10n.syncError);
        }
        return;
      }

      if (!result.success) {
        if (mounted) {
          AppFeedback.error(context, l10n.syncAttachmentsDeleteFailed);
        }
        return;
      }
      if (mounted) {
        AppFeedback.success(
          context,
          l10n.attachmentsDeleted(result.deletedCount),
        );
      }
      return;
    }

    try {
      await controller.setAttachmentSyncEnabled(true);
    } on Object {
      // The controller owns diagnostics for preference persistence failures.
      if (mounted) AppFeedback.error(context, l10n.syncError);
    }
  }

  Future<bool> _showDeleteAttachmentsConfirmation() async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        icon: Icon(
          AppIcons.deleteForever,
          color: context.chroma.danger,
          size: 48,
        ),
        title: Text(l10n.deleteAttachmentsTitle),
        content: Text(l10n.deleteAttachmentsWarning),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            style: AppButtonStyles.danger(context.chroma),
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.delete),
          ),
        ],
      ),
    );
    return confirmed == true;
  }
}

class _AccountCard extends StatelessWidget {
  final String userEmail;
  final String accountLabel;
  final String signOutLabel;
  final VoidCallback onSignOut;

  const _AccountCard({
    required this.userEmail,
    required this.accountLabel,
    required this.signOutLabel,
    required this.onSignOut,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: context.chroma.surface,
        borderRadius: AppRadius.rM,
        border: Border.all(color: context.chroma.borderSubtle, width: 1),
      ),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: context.chroma.accentContainer,
              shape: BoxShape.circle,
              border: Border.all(color: context.chroma.accentBorder, width: 1),
            ),
            alignment: Alignment.center,
            child: Icon(
              AppIcons.person,
              size: 18,
              color: context.chroma.accent,
            ),
          ),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  userEmail,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: context.chroma.textPrimary,
                    height: 1.3,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 2),
                Text(
                  accountLabel,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12,
                    color: context.chroma.textTertiary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.s),
          Interactive(
            key: const ValueKey('sync-account-email-copy'),
            style: InteractiveStyle.iconGhost,
            size: const Size.square(44),
            onTapAsync: () => _copyEmail(context, l10n),
            semanticLabel: l10n.anonEmailCopyButton,
            child: const Icon(AppIcons.copy, size: 18),
          ),
          const SizedBox(width: AppSpacing.xs),
          Interactive(
            style: InteractiveStyle.action,
            onTap: onSignOut,
            semanticLabel: signOutLabel,
            child: Text(
              signOutLabel,
              style: const TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _copyEmail(BuildContext context, AppLocalizations l10n) async {
    await Clipboard.setData(ClipboardData(text: userEmail));
    if (!context.mounted) return;
    AppFeedback.success(context, l10n.anonEmailCopiedSnackbar);
  }
}
