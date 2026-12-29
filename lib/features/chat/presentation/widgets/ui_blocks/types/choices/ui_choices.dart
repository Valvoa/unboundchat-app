// SPDX-License-Identifier: MIT
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import 'package:flutter/material.dart';
import '../../../../../../../core/config/app_icons.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../../domain/ui_blocks/types/choices/choices.dart';

/// Reply buttons; a missing send callback preserves a disabled history view.
class UiChoices extends StatefulWidget {
  const UiChoices({super.key, required this.block, this.onSend});
  final UiChoicesBlock block;
  final Future<bool> Function(String text)? onSend;
  @override
  State<UiChoices> createState() => _UiChoicesState();
}

class _UiChoicesState extends State<UiChoices> {
  bool _sending = false;
  String? _sent;

  Future<void> _send(String text) async {
    final callback = widget.onSend;
    if (callback == null || _sending || _sent != null) return;
    setState(() => _sending = true);
    try {
      final accepted = await callback(text);
      if (accepted && mounted) setState(() => _sent = text);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (widget.block.prompt != null) ...[
        Text(widget.block.prompt!),
        const SizedBox(height: AppSpacing.s),
      ],
      Wrap(
        spacing: AppSpacing.s,
        runSpacing: AppSpacing.s,
        children: [
          for (final option in widget.block.options)
            Tooltip(
              message: widget.onSend == null
                  ? AppLocalizations.of(context)!.uiBlockLatestOnly
                  : '',
              child: OutlinedButton(
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(
                    AppLayout.hitTarget,
                    AppLayout.hitTarget,
                  ),
                ),
                onPressed: widget.onSend == null || _sending || _sent != null
                    ? null
                    : () => _send(option.reply ?? option.label),
                child: Semantics(
                  selected: _sent == (option.reply ?? option.label),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_sent == (option.reply ?? option.label)) ...[
                        const Icon(AppIcons.check),
                        const SizedBox(width: AppSpacing.xs),
                      ],
                      Flexible(child: Text(option.label)),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    ],
  );
}

/// Registry entry with the shared answer card header and spacing.
Widget buildUiBlock(UiBlockRenderArgs args) => UiBlockShell(
  title: args.block.title,
  child: UiChoices(block: args.block as UiChoicesBlock, onSend: args.onSend),
);
