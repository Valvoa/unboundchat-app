// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import '../../../../../domain/ui_blocks/types/faq/faq.dart';

import '../tabs/inline_answer.dart';

/// Independently expandable questions, with the first answer initially open.
class UiFaq extends StatefulWidget {
  const UiFaq({
    super.key,
    required this.block,
    this.initialState = const {},
    this.onChanged,
    this.enabled = true,
  });
  final UiFaqBlock block;
  final Map<String, dynamic> initialState;
  final ValueChanged<Map<String, dynamic>?>? onChanged;
  final bool enabled;
  @override
  State<UiFaq> createState() => _UiFaqState();
}

class _UiFaqState extends State<UiFaq> {
  late final _open = Set<int>.from(
    restoreUiFaq(widget.block, widget.initialState)['open'] as List? ?? [0],
  );
  @override
  Widget build(BuildContext context) => UiBlockShell(
    title: widget.block.title,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < widget.block.items.length; i++) ...[
          if (i > 0 || widget.block.title != null)
            Divider(height: 1, color: context.chroma.borderSubtle),
          Semantics(
            expanded: _open.contains(i),
            child: InkWell(
              key: ValueKey('faq-$i'),
              onTap: !widget.enabled
                  ? null
                  : () => setState(() {
                      if (!_open.add(i)) _open.remove(i);
                      widget.onChanged?.call({'open': _open.toList()});
                    }),
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  minHeight: AppLayout.hitTarget,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: AppSpacing.s),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          widget.block.items[i].q,
                          style: AppTypography.rowTitle.copyWith(
                            color: context.chroma.textPrimary,
                          ),
                        ),
                      ),
                      Icon(
                        _open.contains(i) ? Icons.remove : Icons.add,
                        color: context.chroma.textTertiary,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (_open.contains(i))
            Padding(
              padding: const EdgeInsetsDirectional.only(bottom: AppSpacing.m),
              child: UiInlineAnswer(
                widget.block.items[i].a,
                style: AppTypography.settingsTitle.copyWith(
                  fontWeight: FontWeight.w400,
                  height: AppTypography.heightBody,
                  color: context.chroma.textSecondary,
                ),
              ),
            ),
        ],
      ],
    ),
  );
}

Widget buildUiBlock(UiBlockRenderArgs args) => UiFaq(
  block: args.block as UiFaqBlock,
  initialState: args.initialState,
  onChanged: args.onChanged,
  enabled: args.enabled,
);
