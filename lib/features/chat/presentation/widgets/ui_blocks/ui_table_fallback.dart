// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../l10n/app_localizations.dart';
import '../../../domain/ui_blocks/types/table/table.dart';
import '../bubbles/code_bubble.dart';
import 'ui_block_surface.dart';

/// A bounded, selectable text preview with the complete source still available.
class UiTableFallback extends StatelessWidget {
  const UiTableFallback({
    super.key,
    required this.table,
    required this.source,
    this.language = 'ui',
  });
  final UiTableBlock table;
  final String source;
  final String language;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    String line(Iterable<Object?> cells) => cells
        .map(
          (cell) =>
              (cell?.toString() ?? '—').replaceAll(RegExp(r'[\r\n]+'), ' '),
        )
        .join(' | ');
    final text = [
      line(table.columns.map((column) => column.label)),
      ...table.rows.map(line),
    ].join('\n');
    return UiBlockSurface(
      title: table.title ?? l10n.uiBlockTable,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.agentWorkspaceFilesPreviewTruncated,
            style: AppTypography.supporting,
          ),
          const SizedBox(height: AppSpacing.s),
          SelectableText(text, style: AppTypography.chatBody),
          ExpansionTile(
            title: Text(l10n.sourceLabel),
            children: [CodeBubble(language: language, code: source)],
          ),
        ],
      ),
    );
  }
}
