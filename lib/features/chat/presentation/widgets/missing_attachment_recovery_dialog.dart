// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/spacing.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/typography.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../controllers/chat_sender_types.dart';

/// Turns a sender feedback request into the current screen's feedback style.
void showChatSenderFeedback(
  BuildContext context, {
  required String message,
  SnackBarKind kind = SnackBarKind.neutral,
  String? actionLabel,
  VoidCallback? onAction,
}) {
  final level = switch (kind) {
    SnackBarKind.error => FeedbackLevel.error,
    SnackBarKind.warning => FeedbackLevel.warning,
    SnackBarKind.info => FeedbackLevel.info,
    SnackBarKind.neutral => FeedbackLevel.info,
  };
  AppFeedback.show(
    context,
    message: message,
    level: level,
    placement: ToastPlacement.aboveComposer,
    actionLabel: actionLabel,
    onAction: actionLabel != null ? onAction ?? () {} : null,
  );
}

/// The two explicit ways to continue after historical evidence is missing.
enum MissingAttachmentRecoveryAction { removeFromRequest, reattach }

/// Names every missing file before the user chooses how to continue.
class MissingAttachmentRecoveryDialog extends StatelessWidget {
  const MissingAttachmentRecoveryDialog({
    super.key,
    required this.fileNames,
    this.canReattach = true,
  });

  final List<String> fileNames;

  /// False when a missing file already synced: sync restores it, and a local
  /// replacement would diverge from other devices.
  final bool canReattach;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return AlertDialog(
      title: Text(l10n.missingAttachmentRecoveryTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l10n.missingAttachmentRecoveryDescription),
          const SizedBox(height: AppSpacing.m),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 180),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final name in fileNames)
                    Padding(
                      padding: const EdgeInsets.only(bottom: AppSpacing.s),
                      child: Container(
                        padding: const EdgeInsetsDirectional.fromSTEB(
                          10,
                          8,
                          10,
                          8,
                        ),
                        decoration: BoxDecoration(
                          color: context.chroma.surfaceRaised,
                          borderRadius: AppRadius.rS,
                          border: Border.all(
                            color: context.chroma.borderSubtle,
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              AppIcons.insertDriveFile,
                              size: 20,
                              color: context.chroma.danger,
                            ),
                            const SizedBox(width: AppSpacing.s),
                            Expanded(
                              child: Text(
                                name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppTypography.rowTitle.copyWith(
                                  color: context.chroma.textPrimary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.cancel),
        ),
        TextButton(
          onPressed: () => Navigator.pop(
            context,
            MissingAttachmentRecoveryAction.removeFromRequest,
          ),
          child: Text(l10n.missingAttachmentRemoveFromRequest),
        ),
        if (canReattach)
          FilledButton(
            onPressed: () => Navigator.pop(
              context,
              MissingAttachmentRecoveryAction.reattach,
            ),
            child: Text(l10n.missingAttachmentReattach),
          ),
      ],
    );
  }
}

/// Owns the edit field for the full dialog-route lifetime, including its exit
/// animation. Disposing the controller in the caller would be too early because
/// [showAppDialog] completes as soon as the route is popped.
class EditMessageDialog extends StatefulWidget {
  const EditMessageDialog({
    super.key,
    required this.initialContent,
    required this.selectedModelName,
    required this.laterMessageCount,
  });

  final String initialContent;
  final String selectedModelName;
  final int laterMessageCount;

  @override
  State<EditMessageDialog> createState() => _EditMessageDialogState();
}

class _EditMessageDialogState extends State<EditMessageDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialContent);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final canSubmit = _controller.text.trim().isNotEmpty;
    return AlertDialog(
      scrollable: true,
      title: Text(l10n.edit),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.editMessageResendDescription(widget.selectedModelName)),
            if (widget.laterMessageCount > 0) ...[
              const SizedBox(height: 12),
              Text(
                l10n.editMessageHistoryWarning(widget.laterMessageCount),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
            const SizedBox(height: 16),
            TextField(
              key: const ValueKey('edit-message-field'),
              controller: _controller,
              autofocus: true,
              minLines: 3,
              maxLines: 10,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(labelText: l10n.message),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: canSubmit
              ? () => Navigator.pop(context, _controller.text.trim())
              : null,
          child: Text(l10n.saveAndResend),
        ),
      ],
    );
  }
}
