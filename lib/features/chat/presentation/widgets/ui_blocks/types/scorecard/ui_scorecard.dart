// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import '../../../../../domain/ui_blocks/types/scorecard/scorecard.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';

/// An explicit score, its scale and source, with bounded criterion bars.
class UiScorecard extends StatelessWidget {
  const UiScorecard({super.key, required this.block});
  final UiScorecardBlock block;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final scale = uiScoreText(block.outOf);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.end,
          spacing: AppSpacing.s,
          children: [
            Text(
              uiScoreText(block.score),
              style: AppTypography.proPriceSerif.copyWith(color: c.textPrimary),
            ),
            Text(
              '/ $scale',
              style: AppTypography.controlValue.copyWith(color: c.textTertiary),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.s),
        Text(
          block.caption,
          style: AppTypography.controlValue.copyWith(color: c.textSecondary),
        ),
        const SizedBox(height: AppSpacing.s),
        for (final item in block.criteria)
          Semantics(
            label: item.label,
            value: '${uiScoreText(item.score)} / $scale',
            excludeSemantics: true,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
              child: Row(
                children: [
                  Expanded(
                    flex: 2,
                    child: Text(
                      item.label,
                      style: AppTypography.controlValue.copyWith(
                        color: c.textSecondary,
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.m),
                  Expanded(
                    flex: 3,
                    child: LinearProgressIndicator(
                      value: item.score / block.outOf,
                      minHeight: AppSpacing.s,
                      borderRadius: AppRadius.rXS,
                      color: c.accent,
                      backgroundColor: c.canvas,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.m),
                  Expanded(
                    child: Text(
                      uiScoreText(item.score),
                      textAlign: TextAlign.end,
                      style: AppTypography.mono.copyWith(color: c.textPrimary),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

/// Registry entry for supplied scores.
Widget buildUiBlock(UiBlockRenderArgs args) => UiBlockShell(
  title: args.block.title,
  child: UiScorecard(block: args.block as UiScorecardBlock),
);
