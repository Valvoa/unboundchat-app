// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';

Future<bool> showHermesRevokeGatewayConfirmation(
  BuildContext context, {
  String? agent,
}) async {
  final l10n = AppLocalizations.of(context)!;
  return await _showConfirmation(
        context,
        icon: AppIcons.linkOff,
        title: l10n.agentRemoveConfirmTitle,
        message: l10n.agentRemoveSimpleBody(agent ?? l10n.hermesAgent),
        actionLabel: l10n.agentRemoveTitle,
        destructive: true,
      ) ??
      false;
}

/// Confirms hiding a Simple agent on this device only. Nothing is deleted, so
/// the action is not styled as destructive.
Future<bool> showHermesRemoveFromDeviceConfirmation(
  BuildContext context, {
  required String agent,
}) async {
  final l10n = AppLocalizations.of(context)!;
  return await _showConfirmation(
        context,
        icon: AppIcons.visibilityOff,
        title: l10n.hermesRemoveFromDeviceTitle(agent),
        message: l10n.hermesRemoveFromDeviceBody,
        actionLabel: l10n.hermesMigrationRemove,
      ) ??
      false;
}

/// Confirms removing [device] from an encrypted agent. A removed device can
/// never rejoin with the same identity, so a dismissal never counts as consent.
Future<bool> showE2eRemoveDeviceConfirmation(
  BuildContext context, {
  required String device,
}) async {
  final l10n = AppLocalizations.of(context)!;
  return await _showConfirmation(
        context,
        icon: AppIcons.linkOff,
        title: l10n.hermesModelRemoveTitle(device),
        message: l10n.thisActionCannotBeUndone,
        actionLabel: l10n.addCodeRemoveDevice,
        destructive: true,
      ) ??
      false;
}

/// What the user chose when asked to confirm a second enrollment code.
enum HermesEnrollDuplicateChoice { cancel, createNew, removeDisconnected }

/// Warns that a new enrollment code always produces a second, separate agent.
///
/// Tri-state on purpose: the removal offer is a third answer, and squeezing it
/// through a bool would make "cancel" and "remove" indistinguishable.
Future<HermesEnrollDuplicateChoice> showHermesEnrollDuplicateConfirmation(
  BuildContext context, {
  required bool offerRemoveDisconnected,
}) async {
  final l10n = AppLocalizations.of(context)!;
  final message = offerRemoveDisconnected
      ? '${l10n.hermesEnrollDuplicateMessage}\n\n'
            '${l10n.hermesEnrollDuplicateRemoveHint}'
      : l10n.hermesEnrollDuplicateMessage;
  final choice = await showAppDialog<HermesEnrollDuplicateChoice>(
    context: context,
    builder: (dialogContext) => _HermesDialogViewport(
      child: AppDialog(
        icon: AppIcons.warningAmberOutlined,
        title: l10n.hermesEnrollDuplicateTitle,
        body: SingleChildScrollView(
          key: const ValueKey('hermes-dialog-scroll'),
          child: Text(
            message,
            style: AppTypography.supporting.copyWith(
              color: dialogContext.chroma.textSecondary,
            ),
          ),
        ),
        actions: [
          _HermesDialogButton(
            key: const ValueKey('hermes-enroll-duplicate-cancel'),
            label: l10n.cancel,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => Navigator.pop(
              dialogContext,
              HermesEnrollDuplicateChoice.cancel,
            ),
          ),
          if (offerRemoveDisconnected)
            _HermesDialogButton(
              key: const ValueKey('hermes-enroll-duplicate-revoke'),
              label: l10n.hermesEnrollDuplicateRemove,
              variant: AppDialogButtonVariant.destructive,
              onPressed: () => Navigator.pop(
                dialogContext,
                HermesEnrollDuplicateChoice.removeDisconnected,
              ),
            ),
          _HermesDialogButton(
            key: const ValueKey('hermes-enroll-duplicate-confirm'),
            label: l10n.hermesEnrollDuplicateConfirm,
            onPressed: () => Navigator.pop(
              dialogContext,
              HermesEnrollDuplicateChoice.createNew,
            ),
          ),
        ],
      ),
    ),
  );
  // A barrier dismiss or a back gesture yields null, which must never be read
  // as consent to mint a second agent.
  return choice ?? HermesEnrollDuplicateChoice.cancel;
}

Future<bool?> _showConfirmation(
  BuildContext context, {
  required IconData icon,
  required String title,
  required String message,
  required String actionLabel,
  bool destructive = false,
}) {
  final l10n = AppLocalizations.of(context)!;
  return showAppDialog<bool>(
    context: context,
    builder: (dialogContext) => _HermesDialogViewport(
      child: AppDialog(
        icon: icon,
        iconColor: destructive ? context.chroma.danger : null,
        title: title,
        body: SingleChildScrollView(
          key: const ValueKey('hermes-dialog-scroll'),
          child: Text(
            message,
            style: AppTypography.supporting.copyWith(
              color: dialogContext.chroma.textSecondary,
            ),
          ),
        ),
        actions: [
          _HermesDialogButton(
            key: const ValueKey('hermes-dialog-cancel'),
            label: l10n.cancel,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => Navigator.pop(dialogContext, false),
          ),
          _HermesDialogButton(
            key: const ValueKey('hermes-dialog-confirm'),
            label: actionLabel,
            variant: destructive
                ? AppDialogButtonVariant.destructive
                : AppDialogButtonVariant.primary,
            onPressed: () => Navigator.pop(dialogContext, true),
          ),
        ],
      ),
    ),
  );
}

class _HermesDialogViewport extends StatelessWidget {
  const _HermesDialogViewport({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final availableHeight =
            (constraints.maxHeight - media.viewInsets.bottom).clamp(
              0.0,
              constraints.maxHeight,
            );
        return AnimatedPadding(
          key: const ValueKey('hermes-dialog-insets'),
          duration: AppMotion.accessible(context, AppMotion.fast),
          curve: AppMotion.easeOut,
          padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: availableHeight),
            child: child,
          ),
        );
      },
    );
  }
}

class _HermesDialogButton extends AppDialogButton {
  const _HermesDialogButton({
    super.key,
    required super.label,
    required super.onPressed,
    super.variant,
  });

  @override
  State<_HermesDialogButton> createState() => _HermesDialogButtonState();
}

class _HermesDialogButtonState extends State<_HermesDialogButton> {
  var _focused = false;

  @override
  Widget build(BuildContext context) {
    return Focus(
      canRequestFocus: widget.onPressed != null,
      onFocusChange: (focused) => setState(() => _focused = focused),
      onKeyEvent: (_, event) {
        if (event is! KeyDownEvent || widget.onPressed == null) {
          return KeyEventResult.ignored;
        }
        if (event.logicalKey != LogicalKeyboardKey.enter &&
            event.logicalKey != LogicalKeyboardKey.space) {
          return KeyEventResult.ignored;
        }
        widget.onPressed!();
        return KeyEventResult.handled;
      },
      child: Container(
        foregroundDecoration: BoxDecoration(
          border: Border.all(
            color: _focused ? context.chroma.accentBorder : Colors.transparent,
            width: 2,
          ),
          borderRadius: AppRadius.rS,
        ),
        child: AppDialogButton(
          label: widget.label,
          onPressed: widget.onPressed,
          variant: widget.variant,
        ),
      ),
    );
  }
}
