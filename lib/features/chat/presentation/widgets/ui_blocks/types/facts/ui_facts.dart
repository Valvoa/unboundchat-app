// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import '../../../../../domain/ui_blocks/types/facts/facts.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';

/// Specification rows; wide sheets can show two balanced columns.
class UiFacts extends StatelessWidget {
  const UiFacts({super.key, required this.block});
  final UiFactsBlock block;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final columns =
          constraints.maxWidth / MediaQuery.textScalerOf(context).scale(1) >=
                  600 &&
              block.items.length > 4
          ? 2
          : 1;
      final width =
          (constraints.maxWidth - AppSpacing.l * (columns - 1)) / columns;
      return Wrap(
        spacing: AppSpacing.l,
        children: [
          for (final item in block.items)
            SizedBox(
              width: width,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  border: Border(
                    top: BorderSide(color: context.chroma.borderSubtle),
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: AppSpacing.s),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: width * .36,
                        child: Padding(
                          padding: const EdgeInsetsDirectional.only(
                            end: AppSpacing.s,
                          ),
                          child: Text(
                            item.label.toUpperCase(),
                            style: AppTypography.metaMono.copyWith(
                              color: context.chroma.textTertiary,
                            ),
                          ),
                        ),
                      ),
                      Expanded(
                        child: Text(
                          item.value,
                          style: AppTypography.settingsTitle.copyWith(
                            color: context.chroma.textPrimary,
                            fontWeight: FontWeight.w400,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      );
    },
  );
}

/// Registry entry with the source's optional context kicker.
Widget buildUiBlock(UiBlockRenderArgs args) {
  final block = args.block as UiFactsBlock;
  return UiBlockShell(
    title: block.title,
    kicker: block.kicker,
    child: UiFacts(block: block),
  );
}
