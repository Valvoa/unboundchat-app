// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../shared/widgets/open_rail/kit/key_field.dart';
import '../../../../shared/widgets/open_rail/kit/shake.dart';
import 'dialog_primitives.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Dialog for entering or creating a security key for backup encryption.
class SecurityKeyDialog extends StatefulWidget {
  final String title;
  final bool confirmMode;

  const SecurityKeyDialog({
    super.key,
    required this.title,
    this.confirmMode = false,
  });

  @override
  State<SecurityKeyDialog> createState() => _SecurityKeyDialogState();
}

class _SecurityKeyDialogState extends State<SecurityKeyDialog> {
  final _keyController = TextEditingController();
  final _confirmController = TextEditingController();
  final _keyShake = ShakeController();
  final _confirmShake = ShakeController();
  String? _keyError;
  String? _confirmError;

  @override
  void initState() {
    super.initState();
    _keyController.addListener(() {
      if (_keyError != null) setState(() => _keyError = null);
    });
    _confirmController.addListener(() {
      if (_confirmError != null) setState(() => _confirmError = null);
    });
  }

  @override
  void dispose() {
    _keyController.dispose();
    _confirmController.dispose();
    _keyShake.dispose();
    _confirmShake.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return AppDialog(
      icon: AppIcons.shield,
      title: widget.title,
      maxWidth: 420,
      body: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.confirmMode) ...[
              AppCallout(
                tone: CalloutTone.warning,
                icon: AppIcons.warning,
                message: l10n.securityKeyImportant,
              ),
              const SizedBox(height: AppSpacing.m),
            ],
            KeyField(
              controller: _keyController,
              label: l10n.securityKey,
              hint: l10n.securityKey,
              shakeController: _keyShake,
              state: _keyError == null ? KeyFieldState.idle : KeyFieldState.bad,
              showLabel: l10n.showPassword,
              hideLabel: l10n.hidePassword,
            ),
            if (_keyError != null) ...[
              const SizedBox(height: AppSpacing.s),
              Text(
                _keyError!,
                style: AppTypography.supporting.copyWith(
                  color: context.chroma.danger,
                ),
              ),
            ],
            if (widget.confirmMode) ...[
              const SizedBox(height: AppSpacing.m),
              KeyField(
                controller: _confirmController,
                label: l10n.confirmSecurityKey,
                hint: l10n.confirmSecurityKey,
                shakeController: _confirmShake,
                state: _confirmError == null
                    ? KeyFieldState.idle
                    : KeyFieldState.bad,
                showLabel: l10n.showPassword,
                hideLabel: l10n.hidePassword,
              ),
              if (_confirmError != null) ...[
                const SizedBox(height: AppSpacing.s),
                Text(
                  _confirmError!,
                  style: AppTypography.supporting.copyWith(
                    color: context.chroma.danger,
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
      actions: [
        AppDialogButton(
          label: MaterialLocalizations.of(context).cancelButtonLabel,
          variant: AppDialogButtonVariant.ghost,
          onPressed: () => Navigator.of(context).pop(),
        ),
        AppDialogButton(
          label: MaterialLocalizations.of(context).okButtonLabel,
          onPressed: () {
            final key = _keyController.text;
            final keyError = key.isEmpty
                ? l10n.securityKeyRequired
                : key.length < 8
                ? l10n.securityKeyTooShort
                : null;
            final confirmError =
                keyError == null &&
                    widget.confirmMode &&
                    key != _confirmController.text
                ? l10n.securityKeyMismatch
                : null;
            if (keyError != null || confirmError != null) {
              final repeatKeyShake = keyError != null && _keyError != null;
              final repeatConfirmShake =
                  confirmError != null && _confirmError != null;
              setState(() {
                _keyError = keyError;
                _confirmError = confirmError;
              });
              if (repeatKeyShake) _keyShake.shake();
              if (repeatConfirmShake) _confirmShake.shake();
              return;
            }
            Navigator.of(context).pop(key);
          },
        ),
      ],
    );
  }
}
