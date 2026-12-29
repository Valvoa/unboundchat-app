// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/app_icons.dart';
import '../../../core/config/typography.dart';
import '../../../l10n/app_localizations.dart';

/// The chrome every in-app file preview wears.
///
/// Neutral on purpose — a title, a close control, up to three actions and a
/// body. It reads no file, holds no bytes and knows no storage, so the Hermes
/// surface can push it without the shared layer importing a feature.
class MediaPreviewScaffold extends StatelessWidget {
  const MediaPreviewScaffold({
    super.key,
    required this.title,
    required this.body,
    this.onSave,
    this.onShare,
    this.onOpenWith,
    this.canSave = true,
    this.canShare = true,
  });

  /// The file name, shown on one line.
  final String title;
  final Widget body;

  final VoidCallback? onSave;
  final VoidCallback? onShare;

  /// Hand the file to another app. Only wired where the platform has such a
  /// hand-off at all.
  final VoidCallback? onOpenWith;

  final bool canSave;
  final bool canShare;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).maybePop(),
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          backgroundColor: chroma.canvas,
          appBar: AppBar(
            backgroundColor: chroma.chrome,
            leading: IconButton(
              key: const ValueKey('media-preview-close'),
              tooltip: l10n.close,
              onPressed: () => Navigator.of(context).maybePop(),
              icon: Icon(AppIcons.close, semanticLabel: l10n.close),
            ),
            title: Semantics(
              header: true,
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppTypography.sectionTitle.copyWith(
                  color: chroma.textPrimary,
                ),
              ),
            ),
            actions: [
              if (onOpenWith != null)
                _Action(
                  itemKey: const ValueKey('media-preview-open-with'),
                  icon: AppIcons.openInNew,
                  label: l10n.agentRunOpenFile,
                  onPressed: onOpenWith,
                ),
              if (onSave != null)
                _Action(
                  itemKey: const ValueKey('media-preview-save'),
                  icon: AppIcons.saveAlt,
                  label: l10n.saveToDevice,
                  onPressed: canSave ? onSave : null,
                ),
              if (onShare != null)
                _Action(
                  itemKey: const ValueKey('media-preview-share'),
                  icon: AppIcons.share,
                  label: l10n.share,
                  onPressed: canShare ? onShare : null,
                ),
            ],
          ),
          body: SafeArea(child: body),
        ),
      ),
    );
  }
}

class _Action extends StatelessWidget {
  const _Action({
    required this.itemKey,
    required this.icon,
    required this.label,
    this.onPressed,
  });

  final Key itemKey;
  final IconData icon;
  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => IconButton(
    key: itemKey,
    tooltip: label,
    onPressed: onPressed,
    constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
    visualDensity: VisualDensity.standard,
    icon: Icon(
      icon,
      semanticLabel: label,
      color: onPressed == null
          ? context.chroma.textDisabled
          : context.chroma.textPrimary,
    ),
  );
}
