// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/open_rail/kit/key_field.dart';
import '../../../../shared/widgets/open_rail/kit/password_strength_meter.dart';
import 'dialog_primitives.dart';
import 'sync_reset_paused_dialog.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Result from passphrase dialog
class PassphraseDialogResult {
  final String? passphrase;
  final bool forgotPassphrase;

  PassphraseDialogResult({this.passphrase, this.forgotPassphrase = false});

  factory PassphraseDialogResult.success(String passphrase) =>
      PassphraseDialogResult(passphrase: passphrase);

  factory PassphraseDialogResult.cancelled() => PassphraseDialogResult();

  factory PassphraseDialogResult.forgot() =>
      PassphraseDialogResult(forgotPassphrase: true);
}

/// Dialog for setting up or entering encryption passphrase.
class SyncPassphraseDialog extends StatefulWidget {
  final bool isNewUser;
  final bool isPendingIdentityRetry;
  final int? remainingAttempts;

  /// The account's wrong-passphrase limit. Hosts pass
  /// `SettingsSyncController.maxDecryptionAttempts`. While [remainingAttempts]
  /// is below it, a wrong attempt has been made and the count is shown with a
  /// note saying what happens at the limit.
  final int? maxAttempts;
  final bool isLockedOut;
  final String? errorMessage;

  const SyncPassphraseDialog({
    super.key,
    required this.isNewUser,
    this.isPendingIdentityRetry = false,
    this.remainingAttempts,
    this.maxAttempts,
    this.isLockedOut = false,
    this.errorMessage,
    this.identityResetOffered = false,
  });

  /// Whether "Wipe & Start Fresh" may be offered. Hosts pass
  /// `syncIdentityResetOfferedProvider`; while it is `false` the forgot and
  /// locked-out paths show paused copy and never return
  /// [PassphraseDialogResult.forgot].
  final bool identityResetOffered;

  @override
  State<SyncPassphraseDialog> createState() => _SyncPassphraseDialogState();
}

class _SyncPassphraseDialogState extends State<SyncPassphraseDialog> {
  final _passphraseController = TextEditingController();
  final _confirmController = TextEditingController();

  String? _passphraseError;
  String? _confirmError;
  bool _hasAcknowledged = false;

  bool get _isCreatingPassphrase =>
      widget.isNewUser && !widget.isPendingIdentityRetry;

  /// The count to show, from the first wrong attempt on; `null` hides it.
  int? get _shownRemainingAttempts {
    final remaining = widget.remainingAttempts;
    final max = widget.maxAttempts;
    if (remaining == null) return null;
    if (max != null && remaining >= max) return null;
    return remaining;
  }

  bool get _showsLockedOutPause =>
      widget.isLockedOut &&
      !widget.isPendingIdentityRetry &&
      !widget.identityResetOffered;

  @override
  void initState() {
    super.initState();
    if (_showsLockedOutPause) {
      logSyncResetPaused(SyncResetPauseEntry.lockedOut);
    }
    _passphraseController.addListener(_onPassphraseChanged);
    _confirmController.addListener(_onConfirmChanged);
  }

  void _onPassphraseChanged() => setState(() => _passphraseError = null);
  void _onConfirmChanged() => setState(() => _confirmError = null);

  @override
  void dispose() {
    _passphraseController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    if (_showsLockedOutPause) {
      return SyncResetPausedDialog(
        title: l10n.passphraseLockedOut,
        message: l10n.syncLockedOutPausedBody,
        note: l10n.syncResetPausedLocalSafe,
        actionLabel: l10n.close,
        onAction: () =>
            Navigator.pop(context, PassphraseDialogResult.cancelled()),
      );
    }

    if (widget.isLockedOut && !widget.isPendingIdentityRetry) {
      return AppDialog(
        icon: AppIcons.lock,
        iconColor: context.chroma.danger,
        title: l10n.passphraseLockedOut,
        titleAlign: TextAlign.center,
        body: SizedBox(
          width: 340,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                l10n.passphraseLockedOutDescription,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 14,
                  color: context.chroma.textSecondary,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: AppSpacing.l),
              AppCallout(
                tone: CalloutTone.error,
                icon: AppIcons.warning,
                message: l10n.forgotPassphraseWarning,
              ),
            ],
          ),
        ),
        actions: [
          AppDialogButton(
            label: l10n.cancel,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () =>
                Navigator.pop(context, PassphraseDialogResult.cancelled()),
          ),
          AppDialogButton(
            label: l10n.wipeAndStartFresh,
            icon: AppIcons.deleteForever,
            variant: AppDialogButtonVariant.destructive,
            onPressed: () =>
                Navigator.pop(context, PassphraseDialogResult.forgot()),
          ),
        ],
      );
    }

    return AppDialog(
      icon: _isCreatingPassphrase ? AppIcons.key : AppIcons.lockOpen,
      title: _isCreatingPassphrase
          ? l10n.createPassphrase
          : l10n.enterPassphrase,
      titleAlign: TextAlign.center,
      maxWidth: 400,
      body: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.errorMessage != null) ...[
              AppCallout(
                tone: CalloutTone.error,
                icon: AppIcons.errorOutline,
                message: widget.errorMessage!,
              ),
              const SizedBox(height: AppSpacing.m),
            ],
            if (_shownRemainingAttempts case final remaining?) ...[
              // Announced when it appears or the count changes.
              Semantics(
                liveRegion: true,
                container: true,
                child: AppCallout(
                  tone: CalloutTone.warning,
                  icon: AppIcons.warningAmber,
                  title: widget.maxAttempts == null
                      ? null
                      : l10n.passphraseAttemptsRemaining(remaining),
                  message: switch (widget.maxAttempts) {
                    final max? => l10n.passphraseLockoutLimitNote(max),
                    null => l10n.passphraseAttemptsRemaining(remaining),
                  },
                ),
              ),
              const SizedBox(height: AppSpacing.m),
            ],
            Text(
              _isCreatingPassphrase
                  ? l10n.createPassphraseDescription
                  : l10n.enterPassphraseDescription,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13,
                color: context.chroma.textTertiary,
                height: 1.5,
              ),
            ),
            const SizedBox(height: AppSpacing.l),
            KeyField(
              controller: _passphraseController,
              label: l10n.passphrase,
              hint: _isCreatingPassphrase
                  ? l10n.passphraseHint
                  : l10n.passphraseUnlockHint,
              state: _passphraseError == null
                  ? KeyFieldState.idle
                  : KeyFieldState.bad,
              showLabel: l10n.showPassword,
              hideLabel: l10n.hidePassword,
              autofocus: true,
              textInputAction: _isCreatingPassphrase
                  ? TextInputAction.next
                  : TextInputAction.done,
              onSubmitted: _isCreatingPassphrase
                  ? null
                  : (_) => _handleSubmit(),
            ),
            if (_passphraseError case final error?) ...[
              const SizedBox(height: AppSpacing.s),
              Text(
                error,
                style: AppTypography.supporting.copyWith(
                  color: context.chroma.danger,
                ),
              ),
            ],
            if (_isCreatingPassphrase) ...[
              const SizedBox(height: AppSpacing.s),
              PasswordStrengthMeter(
                criteriaMet: _passphraseStrength,
                semanticLabel: l10n.passphrase,
              ),
              const SizedBox(height: AppSpacing.m),
              KeyField(
                controller: _confirmController,
                label: l10n.confirmPassphrase,
                hint: l10n.confirmPassphrase,
                state:
                    _confirmError != null ||
                        (_confirmController.text.isNotEmpty &&
                            _confirmController.text !=
                                _passphraseController.text)
                    ? KeyFieldState.bad
                    : _confirmController.text.isNotEmpty
                    ? KeyFieldState.ok
                    : KeyFieldState.idle,
                showLabel: l10n.showPassword,
                hideLabel: l10n.hidePassword,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => _handleSubmit(),
              ),
              if (_confirmController.text.isNotEmpty ||
                  _confirmError != null) ...[
                const SizedBox(height: AppSpacing.s),
                Row(
                  children: [
                    Icon(
                      _confirmController.text == _passphraseController.text
                          ? AppIcons.checkCircleOutline
                          : AppIcons.errorOutline,
                      size: 16,
                      color:
                          _confirmController.text == _passphraseController.text
                          ? context.chroma.success
                          : context.chroma.danger,
                    ),
                    if (_confirmController.text !=
                        _passphraseController.text) ...[
                      const SizedBox(width: AppSpacing.xs),
                      Flexible(
                        child: Text(
                          l10n.passphrasesDoNotMatch,
                          style: AppTypography.supporting.copyWith(
                            color: context.chroma.danger,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ],
            if (_isCreatingPassphrase) ...[
              const SizedBox(height: AppSpacing.l),
              AppCallout(
                tone: CalloutTone.warning,
                icon: AppIcons.warningAmberRounded,
                title: l10n.importantWarning,
                message: l10n.passphraseCannotBeRecovered,
              ),
              const SizedBox(height: AppSpacing.m),
              _AcknowledgeRow(
                label: l10n.iUnderstandPassphraseWarning,
                checked: _hasAcknowledged,
                onChanged: (v) => setState(() => _hasAcknowledged = v),
              ),
            ],
            const SizedBox(height: AppSpacing.m),
            AppCallout(
              tone: CalloutTone.info,
              icon: AppIcons.shieldOutlined,
              message: l10n.passphraseSecurityNote,
            ),
          ],
        ),
      ),
      actionsAlignment: widget.isNewUser || widget.isPendingIdentityRetry
          ? MainAxisAlignment.end
          : MainAxisAlignment.spaceBetween,
      actions: [
        if (!widget.isNewUser && !widget.isPendingIdentityRetry)
          AppDialogButton(
            label: l10n.forgotPassphrase,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => _handleForgotPassphrase(context, l10n),
          ),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: AppSpacing.s,
          runSpacing: AppSpacing.s,
          children: [
            // Preserve natural button widths and the trailing action group.
            IntrinsicWidth(
              child: AppDialogButton(
                label: l10n.cancel,
                variant: AppDialogButtonVariant.ghost,
                onPressed: () =>
                    Navigator.pop(context, PassphraseDialogResult.cancelled()),
              ),
            ),
            IntrinsicWidth(
              child: AppDialogButton(
                label: widget.isPendingIdentityRetry
                    ? l10n.retry
                    : widget.isNewUser
                    ? l10n.createAndContinue
                    : l10n.unlock,
                onPressed: _canSubmit() ? _handleSubmit : null,
              ),
            ),
          ],
        ),
      ],
    );
  }

  bool _canSubmit() {
    if (_isCreatingPassphrase) {
      return _hasAcknowledged;
    }
    return true;
  }

  int get _passphraseStrength {
    final value = _passphraseController.text;
    return (value.length >= 12 ? 1 : 0) +
        (RegExp(r'[a-z]').hasMatch(value) ? 1 : 0) +
        (RegExp(r'[A-Z]').hasMatch(value) ? 1 : 0) +
        (RegExp(r'[^a-zA-Z]').hasMatch(value) ? 1 : 0);
  }

  void _handleSubmit() {
    final l10n = AppLocalizations.of(context)!;
    final value = _passphraseController.text;
    final passphraseError = value.isEmpty
        ? l10n.passphraseRequired
        : _isCreatingPassphrase && value.length < 12
        ? l10n.passphraseTooShort
        : null;
    final confirmError =
        _isCreatingPassphrase && _confirmController.text != value
        ? l10n.passphrasesDoNotMatch
        : null;
    if (passphraseError != null || confirmError != null) {
      setState(() {
        _passphraseError = passphraseError;
        _confirmError = confirmError;
      });
      return;
    }
    if (_isCreatingPassphrase && !_hasAcknowledged) return;

    Navigator.pop(context, PassphraseDialogResult.success(value));
  }

  Future<void> _handleForgotPassphrase(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    if (!widget.identityResetOffered) {
      // Back to the passphrase field; this dialog stays open.
      await showForgotPassphrasePausedDialog(context);
      return;
    }
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AppDialog(
        icon: AppIcons.warning,
        iconColor: context.chroma.danger,
        title: l10n.forgotPassphraseTitle,
        body: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              l10n.forgotPassphraseDescription,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 14,
                color: context.chroma.textSecondary,
                height: 1.5,
              ),
            ),
            const SizedBox(height: AppSpacing.m),
            AppCallout(
              tone: CalloutTone.error,
              icon: AppIcons.deleteForever,
              message: l10n.forgotPassphraseWarning,
            ),
          ],
        ),
        actions: [
          AppDialogButton(
            label: l10n.cancel,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => Navigator.pop(context, false),
          ),
          AppDialogButton(
            label: l10n.wipeAndStartFresh,
            variant: AppDialogButtonVariant.destructive,
            onPressed: () => Navigator.pop(context, true),
          ),
        ],
      ),
    );

    if (confirmed == true && context.mounted) {
      Navigator.pop(context, PassphraseDialogResult.forgot());
    }
  }
}

class _AcknowledgeRow extends StatelessWidget {
  final String label;
  final bool checked;
  final ValueChanged<bool> onChanged;

  const _AcknowledgeRow({
    required this.label,
    required this.checked,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      checked: checked,
      onTap: () => onChanged(!checked),
      child: FocusableActionDetector(
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              onChanged(!checked);
              return null;
            },
          ),
        },
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            excludeFromSemantics: true,
            onTap: () => onChanged(!checked),
            behavior: HitTestBehavior.opaque,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Container(
                    width: 18,
                    height: 18,
                    decoration: BoxDecoration(
                      color: checked
                          ? context.chroma.accent
                          : context.chroma.surfaceRaised,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(
                        color: checked
                            ? context.chroma.accent
                            : context.chroma.borderStrong,
                      ),
                    ),
                    child: checked
                        ? const Icon(
                            AppIcons.check,
                            size: 13,
                            color: Colors.white,
                          )
                        : null,
                  ),
                ),
                const SizedBox(width: AppSpacing.s),
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 13,
                      color: context.chroma.textSecondary,
                      height: 1.4,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
