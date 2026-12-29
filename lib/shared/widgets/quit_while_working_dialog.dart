// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../core/config/app_chroma.dart';
import '../../core/config/app_icons.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';
import '../../features/settings/presentation/widgets/dialog_primitives.dart';
import '../../l10n/app_localizations.dart';
import '../utils/app_overlays.dart';

/// The answer to the desktop quit question.
enum QuitChoice { keepWorking, stopAndQuit }

/// Asks whether to quit while [count] chats still have work running.
///
/// [trayAvailable] shows the pointer to the Minimize to Tray setting. Esc, a
/// barrier tap or any other dismissal keeps working.
Future<QuitChoice> showQuitWhileWorkingDialog(
  BuildContext context, {
  required int count,
  required bool trayAvailable,
}) async {
  final choice = await showAppDialog<QuitChoice>(
    context: context,
    builder: (_) =>
        _QuitWhileWorkingDialog(count: count, trayAvailable: trayAvailable),
  );
  return choice ?? QuitChoice.keepWorking;
}

class _QuitWhileWorkingDialog extends StatelessWidget {
  const _QuitWhileWorkingDialog({
    required this.count,
    required this.trayAvailable,
  });

  final int count;
  final bool trayAvailable;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return AppDialog(
      icon: AppIcons.stopCircleOutlined,
      title: l10n.quitWhileWorkingTitle,
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l10n.quitWhileWorkingBody(count)),
          const SizedBox(height: AppSpacing.s),
          Text(l10n.quitWhileWorkingRisk),
          if (trayAvailable) ...[
            const SizedBox(height: AppSpacing.m),
            Text(
              l10n.quitWhileWorkingTrayHint,
              style: AppTypography.note.copyWith(
                color: context.chroma.textTertiary,
              ),
            ),
          ],
        ],
      ),
      actions: [
        AppDialogButton(
          key: const ValueKey('quit-working-stop'),
          label: l10n.quitWhileWorkingQuit,
          variant: AppDialogButtonVariant.destructive,
          onPressed: () => Navigator.pop(context, QuitChoice.stopAndQuit),
        ),
        AppDialogButton(
          key: const ValueKey('quit-working-keep'),
          label: l10n.quitWhileWorkingKeep,
          autofocus: true,
          onPressed: () => Navigator.pop(context, QuitChoice.keepWorking),
        ),
      ],
    );
  }
}
