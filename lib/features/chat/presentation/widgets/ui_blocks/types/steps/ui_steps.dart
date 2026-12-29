// SPDX-License-Identifier: MIT
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import '../../../../../domain/ui_blocks/types/steps/steps.dart';

/// A numbered timeline whose completion state stays on this widget.
class UiSteps extends StatefulWidget {
  const UiSteps({
    super.key,
    required this.block,
    this.initialState = const {},
    this.onChanged,
    this.enabled = true,
  });
  final UiStepsBlock block;
  final Map<String, dynamic> initialState;
  final ValueChanged<Map<String, dynamic>?>? onChanged;
  final bool enabled;
  @override
  State<UiSteps> createState() => _UiStepsState();
}

class _UiStepsState extends State<UiSteps> {
  late final _checked = Set<int>.from(
    widget.initialState['checked'] as List? ?? const [],
  );
  @override
  Widget build(BuildContext context) {
    // The number tile must grow with its text, including two-digit steps.
    final numberExtent = MediaQuery.textScalerOf(
      context,
    ).scale(AppSpacing.xl).clamp(AppSpacing.xl, double.infinity).toDouble();
    return Column(
      children: [
        for (var i = 0; i < widget.block.items.length; i++)
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  width: numberExtent
                      .clamp(AppLayout.hitTarget, double.infinity)
                      .toDouble(),
                  child: Column(
                    children: [
                      Container(
                        width: numberExtent,
                        height: numberExtent,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: context.chroma.accentContainer,
                          borderRadius: AppRadius.rS,
                        ),
                        child: SizedBox(
                          width: numberExtent,
                          child: Text(
                            '${i + 1}',
                            textAlign: TextAlign.center,
                            style: AppTypography.mono.copyWith(
                              color: context.chroma.accentInk,
                            ),
                          ),
                        ),
                      ),
                      if (i < widget.block.items.length - 1)
                        Expanded(
                          child: VerticalDivider(
                            color: context.chroma.borderSubtle,
                          ),
                        ),
                    ],
                  ),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: AppSpacing.m),
                    child: DefaultTextStyle.merge(
                      style: AppTypography.chatBody.copyWith(
                        color: _checked.contains(i)
                            ? context.chroma.textTertiary
                            : context.chroma.textPrimary,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(widget.block.items[i].title),
                          if (widget.block.items[i].detail != null)
                            Text(
                              widget.block.items[i].detail!,
                              style: AppTypography.supporting.copyWith(
                                color: context.chroma.textSecondary,
                              ),
                            ),
                          if (widget.block.items[i].meta != null)
                            Text(
                              widget.block.items[i].meta!,
                              style: AppTypography.compactLabel.copyWith(
                                color: context.chroma.textSecondary,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (widget.block.checkable)
                  SizedBox(
                    width: AppLayout.hitTarget,
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: Semantics(
                        label: widget.block.items[i].title,
                        child: Checkbox(
                          value: _checked.contains(i),
                          onChanged: !widget.enabled
                              ? null
                              : (value) => setState(() {
                                  if (value == true) {
                                    _checked.add(i);
                                  } else {
                                    _checked.remove(i);
                                  }
                                  widget.onChanged?.call({
                                    'checked': _checked.toList(),
                                  });
                                }),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

/// Registry entry with the shared answer card header and spacing.
Widget buildUiBlock(UiBlockRenderArgs args) => UiBlockShell(
  title: args.block.title,
  child: UiSteps(
    block: args.block as UiStepsBlock,
    initialState: args.initialState,
    onChanged: args.onChanged,
    enabled: args.enabled,
  ),
);
