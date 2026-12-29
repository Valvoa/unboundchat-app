// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/open_rail/kit/radio_card.dart';
import '../../data/providers/settings_sync_controller.dart';
import 'dialog_primitives.dart';
import 'sync_reset_paused_dialog.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Choice for initial sync when both device and cloud have data
enum InitialSyncChoice {
  /// Delete nothing: device data uploads next to the cloud data, so some
  /// conversations may appear twice. Offered only in initial setup.
  keepBoth,

  /// Wipe cloud data, upload device data
  deviceWins,

  /// Wipe device data, download cloud data
  cloudWins,

  /// User cancelled
  cancelled,
}

enum InitialSyncChoiceMode { initialSetup, generationReconciliation }

class InitialSyncChoiceDialog extends StatefulWidget {
  final int localConversationCount;
  final SettingsCloudDataStats cloudStats;
  final InitialSyncChoiceMode mode;

  const InitialSyncChoiceDialog({
    super.key,
    required this.localConversationCount,
    required this.cloudStats,
    this.mode = InitialSyncChoiceMode.initialSetup,
    this.keepDeviceOffered = false,
  });

  /// Whether "Keep Device" can be chosen. It replaces the cloud copy through a
  /// wipe, so hosts pass `syncIdentityResetOfferedProvider`; while `false` the
  /// option stays visible but disabled, with a note saying why.
  final bool keepDeviceOffered;

  @override
  State<InitialSyncChoiceDialog> createState() =>
      _InitialSyncChoiceDialogState();
}

class _InitialSyncChoiceDialogState extends State<InitialSyncChoiceDialog> {
  InitialSyncChoice? _selected;

  @override
  void initState() {
    super.initState();
    if (widget.mode == InitialSyncChoiceMode.initialSetup) {
      _selected = InitialSyncChoice.keepBoth;
    }
    if (!widget.keepDeviceOffered) {
      logSyncResetPaused(switch (widget.mode) {
        InitialSyncChoiceMode.initialSetup => SyncResetPauseEntry.initialSetup,
        InitialSyncChoiceMode.generationReconciliation =>
          SyncResetPauseEntry.reconciliation,
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return AppDialog(
      icon: AppIcons.warningAmberRounded,
      iconColor: context.chroma.warning,
      title: l10n.syncDataConflict,
      titleAlign: TextAlign.center,
      maxWidth: 440,
      body: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (widget.mode == InitialSyncChoiceMode.initialSetup) ...[
              Text(
                l10n.syncDataConflictDescription,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 14,
                  color: context.chroma.textSecondary,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: AppSpacing.l),
              ..._keepBothChoice(l10n),
            ],
            RadioCard<InitialSyncChoice?>(
              value: InitialSyncChoice.cloudWins,
              groupValue: _selected,
              title: l10n.syncKeepCloud,
              subtitle: l10n.syncCloudStats(
                widget.cloudStats.conversationCount,
                widget.cloudStats.messageCount,
              ),
              onChanged: (value) => setState(() => _selected = value),
            ),
            const SizedBox(height: AppSpacing.s),
            _optionalChoice(
              enabled: widget.keepDeviceOffered,
              child: RadioCard<InitialSyncChoice?>(
                value: InitialSyncChoice.deviceWins,
                groupValue: _selected,
                title: l10n.syncKeepDevice,
                subtitle: l10n.syncConversationCount(
                  widget.localConversationCount,
                ),
                onChanged: (value) => setState(() => _selected = value),
              ),
            ),
            // Keep Cloud still replaces this device's chats, so the warning
            // stays even when it is the only choice left. Keep all deletes
            // nothing, so it hides the warning while selected.
            if (_selected != InitialSyncChoice.keepBoth) ...[
              const SizedBox(height: AppSpacing.l),
              AppCallout(
                tone: CalloutTone.error,
                icon: AppIcons.infoOutline,
                message: l10n.syncChoiceWarning,
              ),
            ],
            if (!widget.keepDeviceOffered) ...[
              const SizedBox(height: AppSpacing.s),
              AppCallout(
                tone: CalloutTone.info,
                icon: AppIcons.infoOutline,
                message: l10n.syncKeepDevicePausedNote,
              ),
            ],
          ],
        ),
      ),
      actionsAlignment: MainAxisAlignment.spaceBetween,
      actions: [
        AppDialogButton(
          label: l10n.cancel,
          variant: AppDialogButtonVariant.ghost,
          onPressed: () => Navigator.pop(context, InitialSyncChoice.cancelled),
        ),
        AppDialogButton(
          label: switch (_selected) {
            null => l10n.continueButton,
            InitialSyncChoice.keepBoth => l10n.syncKeepBoth,
            InitialSyncChoice.cloudWins => l10n.syncKeepCloud,
            _ => l10n.syncKeepDevice,
          },
          variant: _selected == InitialSyncChoice.cloudWins
              ? AppDialogButtonVariant.destructive
              : AppDialogButtonVariant.primary,
          onPressed: _selected == null
              ? null
              : _selected == InitialSyncChoice.keepBoth
              // Nothing is deleted, so there is nothing to confirm.
              ? () => Navigator.pop(context, InitialSyncChoice.keepBoth)
              : () => _confirmChoice(
                  context,
                  _selected!,
                  _selected == InitialSyncChoice.cloudWins
                      ? l10n.syncKeepCloudConfirmTitle
                      : l10n.syncKeepDeviceConfirmTitle,
                  _selected == InitialSyncChoice.cloudWins
                      ? l10n.syncKeepCloudConfirmMessage(
                          widget.localConversationCount,
                        )
                      : l10n.syncKeepDeviceConfirmMessage(
                          widget.cloudStats.conversationCount,
                          widget.cloudStats.messageCount,
                        ),
                ),
        ),
      ],
    );
  }

  /// The non-destructive first choice of initial setup and its counts line.
  List<Widget> _keepBothChoice(AppLocalizations l10n) => [
    RadioCard<InitialSyncChoice?>(
      value: InitialSyncChoice.keepBoth,
      groupValue: _selected,
      title: l10n.syncKeepBoth,
      subtitle: l10n.syncKeepBothDescription,
      onChanged: (value) => setState(() => _selected = value),
    ),
    const SizedBox(height: AppSpacing.xs),
    Text(
      l10n.syncKeepBothCounts(
        widget.localConversationCount,
        widget.cloudStats.conversationCount,
      ),
      style: AppTypography.supporting.copyWith(
        color: context.chroma.textSecondary,
      ),
    ),
    const SizedBox(height: AppSpacing.s),
  ];

  /// A disabled choice stays in place and readable, reads as disabled to
  /// assistive technology, and takes no taps or focus. It dims like a
  /// disabled [AppDialogButton].
  Widget _optionalChoice({required bool enabled, required Widget child}) {
    if (enabled) return child;
    return Semantics(
      enabled: false,
      child: IgnorePointer(
        child: ExcludeFocus(child: Opacity(opacity: 0.5, child: child)),
      ),
    );
  }

  Future<void> _confirmChoice(
    BuildContext context,
    InitialSyncChoice choice,
    String title,
    String message,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AppDialog(
        icon: AppIcons.warning,
        iconColor: context.chroma.danger,
        title: title,
        body: Text(
          message,
          style: TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 14,
            color: context.chroma.textSecondary,
            height: 1.5,
          ),
        ),
        actions: [
          AppDialogButton(
            label: l10n.cancel,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => Navigator.pop(context, false),
          ),
          AppDialogButton(
            label: l10n.syncConfirmDelete,
            variant: AppDialogButtonVariant.destructive,
            onPressed: () => Navigator.pop(context, true),
          ),
        ],
      ),
    );

    if (confirmed == true && context.mounted) {
      Navigator.pop(context, choice);
    }
  }
}
