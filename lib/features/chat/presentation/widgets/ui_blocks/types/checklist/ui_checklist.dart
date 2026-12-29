// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import '../../../../../domain/ui_blocks/types/checklist/checklist.dart';

/// Completion stays in the message's existing private block draft.
class UiChecklist extends StatefulWidget {
  const UiChecklist({
    super.key,
    required this.block,
    this.initialState = const {},
    this.onChanged,
    this.enabled = true,
  });
  final UiChecklistBlock block;
  final Map<String, dynamic> initialState;
  final ValueChanged<Map<String, dynamic>?>? onChanged;
  final bool enabled;
  @override
  State<UiChecklist> createState() => _UiChecklistState();
}

class _UiChecklistState extends State<UiChecklist> {
  late final _checked = Set<int>.from(
    restoreUiChecklist(widget.block, widget.initialState)['checked'] as List? ??
        [
          for (var i = 0; i < widget.block.items.length; i++)
            if (widget.block.items[i].checked) i,
        ],
  );

  @override
  Widget build(BuildContext context) {
    var index = 0;
    final c = context.chroma;
    final kicker = AppTypography.tagMono.copyWith(
      height: 1,
      letterSpacing: .8,
      color: c.textTertiary,
    );
    return UiBlockShell(
      title: widget.block.title,
      // Fill the shell's trailing slot so the count reaches the card's inset.
      trailing: SizedBox(
        width: double.infinity,
        child: Text(
          '${_checked.length} / ${widget.block.items.length}',
          textAlign: TextAlign.end,
          style: kicker,
        ),
      ),
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              UiBlockShell.horizontalInset,
              AppSpacing.s + AppSpacing.xs / 2,
              UiBlockShell.horizontalInset,
              AppSpacing.xs,
            ),
            child: LinearProgressIndicator(
              value: _checked.length / widget.block.items.length,
              minHeight: AppSpacing.xs + 2,
              color: c.success,
              backgroundColor: c.canvas,
              borderRadius: AppRadius.rXS,
            ),
          ),
          for (final group in widget.block.groups) ...[
            if (group.name != null)
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(
                  UiBlockShell.horizontalInset,
                  AppSpacing.m,
                  UiBlockShell.horizontalInset,
                  AppSpacing.xs + AppSpacing.xs / 2,
                ),
                child: Text(group.name!.toUpperCase(), style: kicker),
              ),
            for (var row = 0; row < group.items.length; row++) ...[
              if (row > 0) Divider(height: 1, color: c.borderSubtle),
              _item(group.items[row], index++),
            ],
          ],
        ],
      ),
    );
  }

  void _toggle(int index) => setState(() {
    if (!_checked.add(index)) _checked.remove(index);
    widget.onChanged?.call({'checked': _checked.toList()});
  });

  Widget _item(UiChecklistItem item, int index) {
    final c = context.chroma;
    final checked = _checked.contains(index);
    return Semantics(
      checked: checked,
      enabled: widget.enabled,
      child: InkWell(
        key: ValueKey('checklist-$index'),
        onTap: widget.enabled ? () => _toggle(index) : null,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: AppLayout.hitTarget),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: UiBlockShell.horizontalInset,
              vertical: AppSpacing.s + AppSpacing.xs / 4,
            ),
            child: Row(
              children: [
                ExcludeSemantics(
                  child: Container(
                    key: ValueKey('checklist-box-$index'),
                    width: AppSpacing.l + AppSpacing.xs,
                    height: AppSpacing.l + AppSpacing.xs,
                    decoration: BoxDecoration(
                      color: checked ? c.success : null,
                      borderRadius: BorderRadius.circular(AppRadius.badge),
                      border: Border.all(
                        color: checked ? c.success : c.borderStrong,
                        width: 1.5,
                      ),
                    ),
                    child: checked
                        ? Icon(
                            Icons.check,
                            size: AppSpacing.m + 2,
                            color: c.canvas,
                          )
                        : null,
                  ),
                ),
                const SizedBox(width: AppSpacing.s + AppSpacing.xs / 2),
                Expanded(
                  child: Text(
                    item.text,
                    style: AppTypography.rowTitle.copyWith(
                      fontWeight: FontWeight.w400,
                      color: checked ? c.textTertiary : c.textPrimary,
                      decoration: checked ? TextDecoration.lineThrough : null,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

Widget buildUiBlock(UiBlockRenderArgs args) => UiChecklist(
  block: args.block as UiChecklistBlock,
  initialState: args.initialState,
  onChanged: args.onChanged,
  enabled: args.enabled,
);
