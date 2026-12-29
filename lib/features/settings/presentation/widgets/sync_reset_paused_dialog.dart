// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import 'dialog_primitives.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Where a person met the identity-reset pause; the `entry` of its log line.
enum SyncResetPauseEntry {
  wipeCloud,
  changePassphrase,
  forgot,
  lockedOut,
  oldRoute,
  initialSetup,
  reconciliation,
}

/// Records that a person reached a wipe or passphrase reset while it is
/// paused. Call once per check; the controller refusal logs separately.
void logSyncResetPaused(SyncResetPauseEntry entry) {
  AppLogger.instance.event(
    LogEvents.syncRemoteWipeBlocked,
    fields: {
      // The same reason as the controller's identityResetPaused refusal.
      'reason': LogValue.token('identity_reset_paused'),
      'entry': LogValue.name(entry),
    },
  );
}

/// Calm stand-in for a cloud wipe the app cannot finish right now.
///
/// It explains the pause, never offers a destructive action, and its single
/// button only closes it. Shown wherever a wipe or passphrase reset would
/// start while `syncIdentityResetOfferedProvider` is `false`. Its title is
/// the first node of the dialog route, so it is read once when it opens.
class SyncResetPausedDialog extends StatelessWidget {
  const SyncResetPausedDialog({
    super.key,
    required this.title,
    required this.message,
    this.note,
    required this.actionLabel,
    required this.onAction,
  });

  final String title;
  final String message;

  /// Reassurance shown as an info callout below [message].
  final String? note;

  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    return AppDialog(
      icon: AppIcons.pause,
      title: title,
      titleAlign: TextAlign.center,
      maxWidth: 400,
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            message,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 14,
              color: context.chroma.textSecondary,
              height: 1.5,
            ),
          ),
          if (note case final note?) ...[
            const SizedBox(height: AppSpacing.l),
            AppCallout(
              tone: CalloutTone.info,
              icon: AppIcons.smartphone,
              message: note,
            ),
          ],
        ],
      ),
      actions: [
        AppDialogButton(
          label: actionLabel,
          autofocus: true,
          onPressed: onAction,
        ),
      ],
    );
  }
}

/// Settings › Sync › Wipe Cloud Data while wiping is paused. Sync itself is
/// not waiting here, so there is no local-safe note.
Future<void> showWipeCloudPausedDialog(BuildContext context) {
  final l10n = AppLocalizations.of(context)!;
  return _showPaused(
    context,
    entry: SyncResetPauseEntry.wipeCloud,
    title: l10n.syncWipeCloudPausedTitle,
    message: l10n.syncWipeCloudPausedBody,
    actionLabel: l10n.close,
  );
}

/// Settings › Sync › Change Passphrase while a passphrase reset is paused.
Future<void> showChangePassphrasePausedDialog(BuildContext context) {
  final l10n = AppLocalizations.of(context)!;
  return _showPaused(
    context,
    entry: SyncResetPauseEntry.changePassphrase,
    title: l10n.syncChangePassphrasePausedTitle,
    message: l10n.syncChangePassphrasePausedBody,
    actionLabel: l10n.close,
  );
}

/// "Forgot passphrase?" inside the passphrase prompt while starting fresh is
/// paused. Its button leads back to the passphrase field; it never wipes.
Future<void> showForgotPassphrasePausedDialog(BuildContext context) {
  final l10n = AppLocalizations.of(context)!;
  return _showPaused(
    context,
    entry: SyncResetPauseEntry.forgot,
    title: l10n.forgotPassphraseTitle,
    message: l10n.syncForgotPassphrasePausedBody,
    note: l10n.syncResetPausedLocalSafe,
    actionLabel: l10n.syncBackToPassphrase,
  );
}

/// The forgot-passphrase pause reached with no passphrase field behind it,
/// such as a reset route confirmed before the pause. Its button just closes.
Future<void> showPassphraseResetPausedDialog(
  BuildContext context, {
  required SyncResetPauseEntry entry,
}) {
  final l10n = AppLocalizations.of(context)!;
  return _showPaused(
    context,
    entry: entry,
    title: l10n.forgotPassphraseTitle,
    message: l10n.syncForgotPassphrasePausedBody,
    note: l10n.syncResetPausedLocalSafe,
    actionLabel: l10n.close,
  );
}

Future<void> _showPaused(
  BuildContext context, {
  required SyncResetPauseEntry entry,
  required String title,
  required String message,
  String? note,
  required String actionLabel,
}) {
  logSyncResetPaused(entry);
  return showAppDialog<void>(
    context: context,
    builder: (dialogContext) => SyncResetPausedDialog(
      title: title,
      message: message,
      note: note,
      actionLabel: actionLabel,
      onAction: () => Navigator.pop(dialogContext),
    ),
  );
}
