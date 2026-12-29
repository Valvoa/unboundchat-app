// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../core/config/spacing.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../services/backup/backup_models.dart'
    show RestorePartialPreview;
import 'dialog_primitives.dart';

class BackupRestoreOmissionDialog extends StatelessWidget {
  const BackupRestoreOmissionDialog({super.key, required this.preview});

  final RestorePartialPreview preview;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final seenNames = <String>{};
    final repeatedNames = {
      for (final entry in preview.omissions)
        if (!seenNames.add(entry.fileName)) entry.fileName,
    };
    final route = ModalRoute.of(context);
    final navigator = Navigator.of(context);
    void decide(bool approved) {
      if (route?.isCurrent == true) navigator.pop(approved);
    }

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            navigator.maybePop(),
      },
      child: AppDialog(
        title: l10n.backupRestoreOmissionTitle,
        body: SingleChildScrollView(
          primary: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.backupRestoreOmissionDescription),
              for (final entry in preview.omissions) ...[
                const SizedBox(height: AppSpacing.l),
                Builder(
                  key: ValueKey(entry.attachmentId),
                  builder: (_) {
                    final name = entry.fileName;
                    final visibleName = isRtl
                        ? _displayRtlFileName(name)
                        : name;
                    final title = entry.conversationTitle;
                    final contextLabel =
                        repeatedNames.contains(name) && title != null
                        ? ' ($title)'
                        : '';
                    return Text(
                      '$visibleName$contextLabel',
                      semanticsLabel: '$name$contextLabel',
                    );
                  },
                ),
              ],
            ],
          ),
        ),
        actions: [
          AppDialogButton(
            label: l10n.cancel,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => decide(false),
          ),
          AppDialogButton(
            label: l10n.backupRestoreWithoutOmittedAttachments,
            onPressed: () => decide(true),
          ),
        ],
      ),
    );
  }

  static final _rtlText = RegExp(r'[\u0590-\u08ff]');
  static final _extension = RegExp(r'\.[a-zA-Z0-9]+$');

  String _displayRtlFileName(String name) {
    final extension = _extension.firstMatch(name);
    if (extension == null || !_rtlText.hasMatch(name)) return name;
    return '${name.substring(0, extension.start)}\u2066${extension[0]}\u2069';
  }
}
