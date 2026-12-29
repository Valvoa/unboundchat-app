// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import '../../../../../domain/ui_blocks/types/tree/tree.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';

/// The message's private block draft holds open branches across recycling/restarts.
class UiTree extends StatefulWidget {
  const UiTree({
    super.key,
    required this.block,
    this.initialState = const {},
    this.onChanged,
    this.enabled = true,
  });
  final UiTreeBlock block;
  final Map<String, dynamic> initialState;
  final ValueChanged<Map<String, dynamic>?>? onChanged;
  final bool enabled;
  @override
  State<UiTree> createState() => _UiTreeState();
}

class _UiTreeState extends State<UiTree> {
  late final _open = Set<int>.from(
    restoreUiTree(widget.block, widget.initialState)['open'] as List? ??
        widget.block.defaultOpen,
  );

  @override
  Widget build(BuildContext context) => UiBlockShell(
    title: widget.block.title,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [for (final node in widget.block.nodes) _node(node)],
    ),
  );

  Widget _node(UiTreeNode node) {
    final c = context.chroma;
    final branch = node.children.isNotEmpty;
    final expanded = _open.contains(node.index);
    final content = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: AppSpacing.xxl),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SizedBox(
              width: AppSpacing.xl,
              child: branch
                  ? Icon(
                      expanded ? Icons.expand_more : Icons.chevron_right,
                      color: c.textTertiary,
                      size: AppSpacing.l,
                    )
                  : null,
            ),
            if (widget.block.mono) ...[
              Icon(
                branch
                    ? (expanded
                          ? Icons.folder_open_outlined
                          : Icons.folder_outlined)
                    : Icons.insert_drive_file_outlined,
                color: c.textTertiary,
                size: AppSpacing.l,
              ),
              const SizedBox(width: AppSpacing.xs),
            ],
            Expanded(
              child: LayoutBuilder(
                builder: (context, size) {
                  final label = Text(
                    node.label,
                    style:
                        (widget.block.mono
                                ? AppTypography.codeMono
                                : AppTypography.rowTitle)
                            .copyWith(color: c.textPrimary),
                  );
                  if (node.detail == null) return label;
                  final detail = Text(
                    node.detail!,
                    style: AppTypography.supporting.copyWith(
                      color: c.textSecondary,
                    ),
                  );
                  double width(Text text) {
                    final painter = TextPainter(
                      text: TextSpan(
                        text: text.data,
                        style: DefaultTextStyle.of(
                          context,
                        ).style.merge(text.style),
                      ),
                      textDirection: Directionality.of(context),
                      locale: Localizations.localeOf(context),
                      textScaler: MediaQuery.textScalerOf(context),
                    )..layout();
                    final result = painter.width;
                    painter.dispose();
                    return result;
                  }

                  // Measure the actual names, not a viewport cutoff. Short
                  // details can share a phone row; long translations can grow.
                  final inline =
                      !node.label.contains('\n') &&
                      !node.detail!.contains('\n') &&
                      width(label) + AppSpacing.m + width(detail) <=
                          size.maxWidth;
                  if (!inline) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        label,
                        const SizedBox(height: AppSpacing.xs),
                        detail,
                      ],
                    );
                  }
                  return Row(
                    children: [
                      label,
                      const SizedBox(width: AppSpacing.m),
                      Expanded(
                        child: Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: detail,
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (branch)
          Semantics(
            expanded: expanded,
            button: true,
            enabled: widget.enabled,
            child: InkWell(
              key: ValueKey('tree-${node.index}'),
              onTap: !widget.enabled
                  ? null
                  : () => setState(() {
                      if (!_open.add(node.index)) _open.remove(node.index);
                      widget.onChanged?.call({'open': _open.toList()});
                    }),
              // The compact content sits inside a full, non-overlapping target.
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  minHeight: AppLayout.hitTarget,
                ),
                child: Center(heightFactor: 1, child: content),
              ),
            ),
          )
        else
          content,
        if (branch && expanded)
          Padding(
            padding: const EdgeInsetsDirectional.only(start: AppSpacing.s),
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: BorderDirectional(
                  start: BorderSide(color: c.borderSubtle),
                ),
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.only(start: AppSpacing.s),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [for (final child in node.children) _node(child)],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

Widget buildUiBlock(UiBlockRenderArgs args) => UiTree(
  block: args.block as UiTreeBlock,
  initialState: args.initialState,
  onChanged: args.onChanged,
  enabled: args.enabled,
);
