// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../core/config/app_chroma.dart';
import '../../core/config/app_icons.dart';
import '../../l10n/app_localizations.dart';
import '../utils/app_overlays.dart';

/// Shared chat/agent rename surface. The optional limit preserves the approved
/// agent field (label and counter); chats retain their existing hint-only field.
Future<String?> showRenameDialog(
  BuildContext context, {
  required String title,
  required String initial,
  int? maxLength,
}) => showAppDialog<String>(
  context: context,
  builder: (_) =>
      _RenameDialog(title: title, initial: initial, maxLength: maxLength),
);

class _RenameDialog extends StatefulWidget {
  const _RenameDialog({
    required this.title,
    required this.initial,
    this.maxLength,
  });
  final String title;
  final String initial;
  final int? maxLength;
  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final controller = TextEditingController(text: widget.initial);
  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext dialogContext) {
    final l10n = AppLocalizations.of(dialogContext)!;
    return AlertDialog(
      scrollable: true,
      icon: Container(
        width: 56,
        height: 56,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: dialogContext.chroma.accentContainer,
          shape: BoxShape.circle,
          border: Border.all(color: dialogContext.chroma.accentBorder),
        ),
        child: Icon(AppIcons.edit, color: dialogContext.chroma.accent),
      ),
      title: Text(widget.title),
      content: TextField(
        key: widget.maxLength == null
            ? null
            : const ValueKey('agent-rename-field'),
        controller: controller,
        autofocus: true,
        maxLength: widget.maxLength,
        decoration: widget.maxLength == null
            ? InputDecoration(hintText: l10n.enterNewTitle)
            : InputDecoration(labelText: l10n.name),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext),
          child: Text(l10n.cancel),
        ),
        ElevatedButton(
          onPressed: () => Navigator.pop(dialogContext, controller.text.trim()),
          child: Text(l10n.save),
        ),
      ],
    );
  }
}
