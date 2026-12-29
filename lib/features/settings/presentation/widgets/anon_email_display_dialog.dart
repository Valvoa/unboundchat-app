// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import 'dialog_primitives.dart';

/// Shown immediately after anonymous-account creation succeeds.
///
/// The synthetic email (`<uuid>@configured anonymous domain`) is deterministically
/// derived from the recovery phrase, so it's not strictly required for
/// recovery — the phrase alone reproduces it. But the user only sees this
/// email this once, and copying it makes future re-sign-in trivial. Without
/// this dialog the user is dropped into the app with no easy way to know
/// what they're signed in as.
class AnonEmailDisplayDialog extends StatefulWidget {
  final String email;

  const AnonEmailDisplayDialog({super.key, required this.email});

  static Future<void> show(BuildContext context, String email) {
    return showAppDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AnonEmailDisplayDialog(email: email),
    );
  }

  @override
  State<AnonEmailDisplayDialog> createState() => _AnonEmailDisplayDialogState();
}

class _AnonEmailDisplayDialogState extends State<AnonEmailDisplayDialog> {
  bool _hasCopied = false;

  Future<void> _copy(AppLocalizations l10n) async {
    await Clipboard.setData(ClipboardData(text: widget.email));
    if (!mounted) return;
    setState(() => _hasCopied = true);
    AppFeedback.success(context, l10n.anonEmailCopiedSnackbar);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return AppDialog(
      icon: AppIcons.shieldOutlined,
      title: l10n.anonEmailTitle,
      titleAlign: TextAlign.center,
      maxWidth: 440,
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.anonEmailDescription,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 13.5,
              color: context.chroma.textSecondary,
              height: 1.5,
            ),
          ),
          const SizedBox(height: AppSpacing.l),
          Container(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.m,
              vertical: AppSpacing.m,
            ),
            decoration: BoxDecoration(
              color: context.chroma.surfaceRaised,
              borderRadius: BorderRadius.circular(AppRadius.s),
              border: Border.all(color: context.chroma.borderSubtle),
            ),
            child: SelectableText(
              widget.email,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontFamily: 'JetBrainsMono',
                fontSize: 13,
                fontWeight: FontWeight.w500,
                height: 1.4,
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.m),
          AppCallout(
            tone: CalloutTone.warning,
            icon: AppIcons.warningAmberRounded,
            message: l10n.anonEmailWarning,
          ),
        ],
      ),
      actionsAlignment: MainAxisAlignment.spaceBetween,
      actions: [
        AppDialogButton(
          label: l10n.anonEmailCopyButton,
          icon: AppIcons.copy,
          variant: AppDialogButtonVariant.ghost,
          onPressed: () => _copy(l10n),
        ),
        AppDialogButton(
          label: l10n.anonEmailContinueButton,
          onPressed: _hasCopied ? () => Navigator.of(context).pop() : null,
        ),
      ],
    );
  }
}
