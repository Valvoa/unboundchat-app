// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../../domain/ui_blocks/types/proscons/proscons.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';

/// Tinted tradeoff columns, stacked when long copy needs more room.
class UiProscons extends StatelessWidget {
  const UiProscons({super.key, required this.block});
  final UiProsconsBlock block;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final l10n = AppLocalizations.of(context)!;
      final c = context.chroma;
      final effectiveWidth =
          constraints.maxWidth / MediaQuery.textScalerOf(context).scale(1);
      final long = [
        ...block.pros,
        ...block.cons,
      ].any((text) => text.runes.length > 70);
      final stacked = effectiveWidth < 300 || (effectiveWidth < 520 && long);
      final columns = [
        if (block.pros.isNotEmpty)
          _column(
            context,
            l10n.uiBlockPros,
            block.pros,
            c.success,
            c.successContainer,
            '+',
          ),
        if (block.cons.isNotEmpty)
          _column(
            context,
            l10n.uiBlockCons,
            block.cons,
            c.danger,
            c.dangerContainer,
            '−',
          ),
      ];
      if (stacked || columns.length == 1) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < columns.length; i++) ...[
              if (i > 0) const SizedBox(height: AppSpacing.m),
              columns[i],
            ],
          ],
        );
      }
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: columns.first),
          const SizedBox(width: AppSpacing.m),
          Expanded(child: columns.last),
        ],
      );
    },
  );

  Widget _column(
    BuildContext context,
    String title,
    List<String> points,
    Color ink,
    Color fill,
    String glyph,
  ) => Container(
    padding: const EdgeInsets.all(AppSpacing.m),
    decoration: BoxDecoration(color: fill, borderRadius: AppRadius.rS),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: AppTypography.pillLabel.copyWith(
            color: ink,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        for (final point in points)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs / 2),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ExcludeSemantics(
                  child: Text(
                    glyph,
                    style: AppTypography.pillLabel.copyWith(color: ink),
                  ),
                ),
                const SizedBox(width: AppSpacing.s),
                Expanded(
                  child: Text(
                    point,
                    style: AppTypography.controlValue.copyWith(
                      color: context.chroma.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    ),
  );
}

/// Registry entry for a single decision's tradeoffs.
Widget buildUiBlock(UiBlockRenderArgs args) => UiBlockShell(
  title: args.block.title,
  child: UiProscons(block: args.block as UiProsconsBlock),
);
