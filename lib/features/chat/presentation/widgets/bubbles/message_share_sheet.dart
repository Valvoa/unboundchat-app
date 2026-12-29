// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/widgets/interactive.dart';
import '../../../../../l10n/app_localizations.dart';
import '../../../../../shared/widgets/open_rail/kit/list_stagger.dart';
import '../../../../../shared/widgets/open_rail/pixel_fx.dart';

enum MessageShareChoice { copyText, copyMarkdown, systemShare }

/// The choices before handing a message to another app.
class MessageShareSheet extends StatelessWidget {
  const MessageShareSheet({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SafeArea(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsetsDirectional.only(
                start: 20,
                end: 20,
                top: AppSpacing.m,
              ),
              child: Text(
                l10n.share,
                style: AppTypography.sheetTitle.copyWith(
                  color: context.chroma.textPrimary,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsetsDirectional.only(
                start: 20,
                end: 20,
                top: AppSpacing.s,
                bottom: AppSpacing.s,
              ),
              child: Text(
                l10n.shareTextPrivacy,
                style: AppTypography.controlValue.copyWith(
                  color: context.chroma.textTertiary,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsetsDirectional.only(
                start: AppSpacing.l,
                end: AppSpacing.l,
                top: AppSpacing.xs,
                bottom: AppSpacing.m,
              ),
              child: IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (index, label, icon, choice) in [
                      (
                        0,
                        l10n.copyText,
                        AppIcons.copy,
                        MessageShareChoice.copyText,
                      ),
                      (
                        1,
                        l10n.copyAsMarkdown,
                        AppIcons.description,
                        MessageShareChoice.copyMarkdown,
                      ),
                      (
                        2,
                        l10n.shareMoreOptions,
                        AppIcons.share,
                        MessageShareChoice.systemShare,
                      ),
                    ]) ...[
                      if (index > 0) const SizedBox(width: AppSpacing.s),
                      Expanded(
                        child: StaggeredReveal(
                          index: index,
                          child: _ShareTile(
                            label: label,
                            icon: icon,
                            choice: choice,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ShareTile extends StatelessWidget {
  const _ShareTile({
    required this.label,
    required this.icon,
    required this.choice,
  });

  final String label;
  final IconData icon;
  final MessageShareChoice choice;

  @override
  Widget build(BuildContext context) => Builder(
    builder: (tileContext) => Interactive(
      style: InteractiveStyle.suggestion,
      semanticLabel: label,
      onTap: () {
        PixelFx.burstAt(context, target: tileContext, spec: PixelBurst.copy);
        Navigator.pop(context, choice);
      },
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 76),
        child: SizedBox(
          width: double.infinity,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.start,
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: context.chroma.surfaceRaised,
                  borderRadius: AppRadius.rS,
                ),
                child: Icon(icon, size: 20, color: context.chroma.accentInk),
              ),
              const SizedBox(height: AppSpacing.s),
              Text(
                label,
                textAlign: TextAlign.center,
                style: AppTypography.compactLabel.copyWith(
                  color: context.chroma.textPrimary,
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
