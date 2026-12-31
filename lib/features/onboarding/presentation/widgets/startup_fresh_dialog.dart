// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/typography.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';

/// Consent explains both the preserved files and the limits of recovery.
class StartupFreshDialog extends StatelessWidget {
  const StartupFreshDialog({required this.isGuest, this.reason, super.key});
  final bool isGuest;
  final String? reason;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final c = context.chroma;
    Widget item(String text, {bool lost = false}) => Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            lost ? AppIcons.cancel : AppIcons.checkCircle,
            size: 18,
            color: lost ? c.danger : c.success,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              text,
              style: AppTypography.stubBody.copyWith(color: c.textSecondary),
            ),
          ),
        ],
      ),
    );
    Widget heading(String text) => Text(
      text,
      style: AppTypography.rowTitle.copyWith(color: c.textPrimary),
    );
    return AppDialog(
      title: l.startupStartFreshTitle,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            [?reason, l.startupStartFreshBody].join(' '),
            style: AppTypography.stubBody.copyWith(color: c.textSecondary),
          ),
          const SizedBox(height: 16),
          heading(l.startupStartFreshComesBack),
          item(
            isGuest
                ? l.startupStartFreshSyncedGuest
                : l.startupStartFreshSyncedAccount,
          ),
          item(l.startupStartFreshBackup(l.settings, l.backupAndRestore)),
          const SizedBox(height: 24),
          heading(l.startupStartFreshLost),
          item(l.startupStartFreshLostLocal, lost: true),
        ],
      ),
      actions: [
        AppDialogButton(
          label: l.cancel,
          autofocus: true,
          variant: AppDialogButtonVariant.ghost,
          onPressed: () => Navigator.pop(context, false),
        ),
        AppDialogButton(
          label: l.startupStartFreshConfirm,
          variant: AppDialogButtonVariant.destructive,
          onPressed: () => Navigator.pop(context, true),
        ),
      ],
    );
  }
}
