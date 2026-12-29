// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import '../../../../../domain/ui_blocks/types/tabs/tabs.dart';

import 'inline_answer.dart';

/// Wrapping pills keep every alternative reachable at large text sizes.
class UiTabs extends StatefulWidget {
  const UiTabs({
    super.key,
    required this.block,
    this.initialState = const {},
    this.onChanged,
    this.enabled = true,
  });
  final UiTabsBlock block;
  final Map<String, dynamic> initialState;
  final ValueChanged<Map<String, dynamic>?>? onChanged;
  final bool enabled;
  @override
  State<UiTabs> createState() => _UiTabsState();
}

class _UiTabsState extends State<UiTabs> {
  late int _selected =
      restoreUiTabs(widget.block, widget.initialState)['selected'] as int? ?? 0;
  @override
  Widget build(BuildContext context) => UiBlockShell(
    title: widget.block.title,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: AppSpacing.xs + 2,
          runSpacing: AppSpacing.xs,
          children: [
            for (var i = 0; i < widget.block.tabs.length; i++)
              Semantics(
                selected: _selected == i,
                child: ChoiceChip(
                  key: ValueKey('tab-$i'),
                  label: Text(widget.block.tabs[i].label),
                  selected: _selected == i,
                  showCheckmark: false,
                  selectedColor: context.chroma.accentContainer,
                  labelStyle: AppTypography.pillLabel.copyWith(
                    color: _selected == i
                        ? context.chroma.accentInk
                        : context.chroma.textSecondary,
                  ),
                  shape: RoundedRectangleBorder(borderRadius: AppRadius.rPill),
                  materialTapTargetSize: MaterialTapTargetSize.padded,
                  onSelected: !widget.enabled
                      ? null
                      : (_) => setState(() {
                          _selected = i;
                          widget.onChanged?.call({'selected': i});
                        }),
                ),
              ),
          ],
        ),
        const SizedBox(height: AppSpacing.m),
        UiInlineAnswer(widget.block.tabs[_selected].content),
      ],
    ),
  );
}

Widget buildUiBlock(UiBlockRenderArgs args) => UiTabs(
  block: args.block as UiTabsBlock,
  initialState: args.initialState,
  onChanged: args.onChanged,
  enabled: args.enabled,
);
