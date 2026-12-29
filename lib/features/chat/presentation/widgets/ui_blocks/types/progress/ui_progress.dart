// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../../domain/ui_blocks/types/progress/progress.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';

/// Reported status uses icons and words, with no implied live animation.
class UiProgress extends StatelessWidget {
  const UiProgress({super.key, required this.block});
  final UiProgressBlock block;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return UiBlockShell(
      title: block.title,
      kicker: NumberFormat.percentPattern(
        Localizations.localeOf(context).toString(),
      ).format(block.effectivePercent / 100),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LinearProgressIndicator(
            value: block.effectivePercent / 100,
            minHeight: AppSpacing.xs + 2,
            color: c.accent,
            backgroundColor: c.canvas,
            borderRadius: AppRadius.rXS,
          ),
          const SizedBox(height: AppSpacing.s),
          for (var i = 0; i < block.items.length; i++) ...[
            if (i > 0) Divider(height: 1, color: c.borderSubtle),
            _item(context, block.items[i]),
          ],
          if (block.eta != null) ...[
            const SizedBox(height: AppSpacing.s),
            Text(
              block.eta!,
              style: AppTypography.supporting.copyWith(color: c.textSecondary),
            ),
          ],
        ],
      ),
    );
  }

  Widget _item(BuildContext context, UiProgressItem item) {
    final c = context.chroma;
    final l = AppLocalizations.of(context)!;
    final (icon, tone, status) = switch (item.status) {
      UiProgressStatus.done => (
        Icons.check_circle_outline,
        c.success,
        l.agentRunStepStatusCompleted,
      ),
      UiProgressStatus.active => (
        Icons.donut_large,
        c.accentInk,
        l.agentRunInboxActive,
      ),
      UiProgressStatus.pending => (
        Icons.radio_button_unchecked,
        c.textTertiary,
        l.agentExternalActionPendingStatus,
      ),
      UiProgressStatus.failed => (
        Icons.cancel_outlined,
        c.danger,
        l.agentRunStepStatusFailed,
      ),
      UiProgressStatus.skipped => (
        Icons.block,
        c.textTertiary,
        l.agentRunStepStatusSkipped,
      ),
    };
    final supporting = AppTypography.supporting.copyWith(
      color: c.textSecondary,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            icon,
            size: AppSpacing.l + AppSpacing.xs,
            color: tone,
            semanticLabel: status,
          ),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                LayoutBuilder(
                  builder: (context, size) => Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Text(
                          item.label,
                          style: AppTypography.rowTitle.copyWith(
                            color: c.textPrimary,
                          ),
                        ),
                      ),
                      if (item.time != null) ...[
                        const SizedBox(width: AppSpacing.s),
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: size.maxWidth / 3,
                          ),
                          child: Text(
                            item.time!,
                            textAlign: TextAlign.end,
                            style: AppTypography.metaMono.copyWith(
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (item.detail != null ||
                    item.status == UiProgressStatus.failed) ...[
                  const SizedBox(height: AppSpacing.xs),
                  if (item.status == UiProgressStatus.failed)
                    Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: status,
                            style: supporting.copyWith(color: c.danger),
                          ),
                          if (item.detail != null)
                            TextSpan(text: ' · ${item.detail}'),
                        ],
                      ),
                      style: supporting,
                    )
                  else
                    Text(item.detail!, style: supporting),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

Widget buildUiBlock(UiBlockRenderArgs args) =>
    UiProgress(block: args.block as UiProgressBlock);
