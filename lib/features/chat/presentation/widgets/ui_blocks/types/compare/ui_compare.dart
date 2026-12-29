// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/elevation.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../../domain/ui_blocks/types/compare/compare.dart';
import '../../../../../domain/ui_blocks/types/proscons/proscons.dart';
import '../proscons/ui_proscons.dart';
import '../../../answer_horizontal_scroll.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';

/// Alternatives remain adjacent; narrow columns scroll instead of stacking.
class UiCompare extends StatefulWidget {
  const UiCompare({
    super.key,
    required this.block,
    this.initialState = const {},
    this.onChanged,
    this.enabled = true,
  });
  final UiCompareBlock block;
  final Map<String, dynamic> initialState;
  final ValueChanged<Map<String, dynamic>?>? onChanged;
  final bool enabled;

  @override
  State<UiCompare> createState() => _UiCompareState();
}

class _UiCompareState extends State<UiCompare> {
  final _scroll = ScrollController();
  late final _expanded = Set<int>.from(
    restoreUiCompare(widget.block, widget.initialState)['expanded'] as List,
  );

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final explicitPick = widget.block.items.indexWhere((item) => item.pick);
      final pick = explicitPick >= 0
          ? explicitPick
          : widget.block.items.indexWhere((item) => item.badge != null);
      final minWidth = 200 * MediaQuery.textScalerOf(context).scale(1);
      final allFit =
          constraints.maxWidth >=
          minWidth * widget.block.items.length +
              AppSpacing.m * (widget.block.items.length - 1);
      final width = allFit
          ? (constraints.maxWidth -
                    AppSpacing.m * (widget.block.items.length - 1)) /
                widget.block.items.length
          : minWidth;
      return AnswerHorizontalScroll(
        controller: _scroll,
        overflows: !allFit,
        child: Padding(
          // Reserve the selection ring inside the scroll clip.
          padding: const EdgeInsets.all(AppSpacing.xs),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var i = 0; i < widget.block.items.length; i++) ...[
                if (i > 0) const SizedBox(width: AppSpacing.m),
                SizedBox(
                  width:
                      width -
                      (allFit ? AppSpacing.s / widget.block.items.length : 0),
                  child: _item(context, i, selected: i == pick),
                ),
              ],
            ],
          ),
        ),
      );
    },
  );

  Widget _item(BuildContext context, int index, {required bool selected}) {
    final item = widget.block.items[index];
    final c = context.chroma;
    return Semantics(
      container: true,
      selected: selected,
      child: Container(
        key: ValueKey('compare-card-$index'),
        padding: const EdgeInsets.all(AppSpacing.m),
        decoration: BoxDecoration(
          color: c.canvas,
          borderRadius: BorderRadius.circular(AppRadius.button),
          border: Border.all(color: selected ? c.accentBorder : c.borderSubtle),
          boxShadow: selected ? AppElevation.focusRing(c) : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (item.badge != null) ...[
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.s,
                    vertical: AppSpacing.xs,
                  ),
                  decoration: BoxDecoration(
                    color: c.accentContainer,
                    borderRadius: AppRadius.rS,
                  ),
                  child: Text(
                    item.badge!.toUpperCase(),
                    style: AppTypography.tagMono.copyWith(color: c.accentInk),
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.s),
            ],
            Text(
              item.name,
              style: AppTypography.controlLabel.copyWith(color: c.textPrimary),
            ),
            if (item.subtitle != null) ...[
              const SizedBox(height: AppSpacing.xs),
              Text(
                item.subtitle!,
                style: AppTypography.optionDescription.copyWith(
                  color: c.textSecondary,
                ),
              ),
            ],
            if (item.price != null) ...[
              const SizedBox(height: AppSpacing.s),
              Text(
                item.price!,
                style: AppTypography.proHeadlineSerif.copyWith(
                  fontSize: 26,
                  color: c.textPrimary,
                ),
              ),
            ],
            if (item.highlights.isNotEmpty)
              const SizedBox(height: AppSpacing.s),
            for (final text in item.highlights)
              Padding(
                padding: const EdgeInsets.symmetric(
                  vertical: AppSpacing.xs / 2,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ExcludeSemantics(
                      child: Icon(AppIcons.check, size: 14, color: c.success),
                    ),
                    const SizedBox(width: AppSpacing.xs),
                    Expanded(
                      child: Text(
                        text,
                        style: AppTypography.optionDescription.copyWith(
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (item.pros.isNotEmpty || item.cons.isNotEmpty) ...[
              const SizedBox(height: AppSpacing.xs),
              TextButton.icon(
                key: ValueKey('compare-details-$index'),
                style: TextButton.styleFrom(
                  alignment: AlignmentDirectional.centerStart,
                  minimumSize: const Size(
                    AppLayout.hitTarget,
                    AppLayout.hitTarget,
                  ),
                  foregroundColor: c.accentInk,
                  textStyle: AppTypography.compactLabel,
                ),
                onPressed: !widget.enabled
                    ? null
                    : () => setState(() {
                        if (!_expanded.add(index)) _expanded.remove(index);
                        widget.onChanged?.call({
                          'expanded': _expanded.toList(),
                        });
                      }),
                icon: Icon(
                  _expanded.contains(index)
                      ? AppIcons.expandLess
                      : AppIcons.expandMore,
                  size: 16,
                ),
                label: Semantics(
                  expanded: _expanded.contains(index),
                  child: Text(
                    AppLocalizations.of(context)!.markdownDetailsDefaultSummary,
                  ),
                ),
              ),
              if (_expanded.contains(index))
                UiProscons(
                  block: UiProsconsBlock(pros: item.pros, cons: item.cons),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Registry entry; expansion uses the same saved drafts as other local controls.
Widget buildUiBlock(UiBlockRenderArgs args) => UiBlockShell(
  title: args.block.title,
  child: UiCompare(
    block: args.block as UiCompareBlock,
    initialState: args.initialState,
    onChanged: args.onChanged,
    enabled: args.enabled,
  ),
);
