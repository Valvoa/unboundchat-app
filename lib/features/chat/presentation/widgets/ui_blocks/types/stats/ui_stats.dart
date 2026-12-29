// SPDX-License-Identifier: MIT
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import '../../../../../domain/ui_blocks/types/stats/stats.dart';

/// Wrapping figures which retain their labels at large text scales.
class UiStats extends StatelessWidget {
  const UiStats({super.key, required this.block});
  final UiStatsBlock block;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, size) {
      final columns = size.maxWidth < 520 ? 2 : block.items.length.clamp(1, 4);
      final supporting = AppTypography.supporting.copyWith(
        color: context.chroma.textSecondary,
      );
      return Wrap(
        spacing: AppSpacing.m,
        runSpacing: AppSpacing.m,
        children: [
          for (final item in block.items)
            SizedBox(
              width: (size.maxWidth - AppSpacing.m * (columns - 1)) / columns,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(item.label, style: supporting),
                  Text(item.value, style: AppTypography.statNumber),
                  if (item.note != null) Text(item.note!, style: supporting),
                ],
              ),
            ),
        ],
      );
    },
  );
}

/// Registry entry with the shared answer card header and spacing.
Widget buildUiBlock(UiBlockRenderArgs args) => UiBlockShell(
  title: args.block.title,
  child: UiStats(block: args.block as UiStatsBlock),
);
