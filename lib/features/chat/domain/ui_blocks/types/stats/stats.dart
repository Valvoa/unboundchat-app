// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// A small set of plain-text figures.
final class UiStatsBlock extends UiBlock {
  UiStatsBlock({super.title, required List<UiStatItem> items})
    : items = List.unmodifiable(items);
  final List<UiStatItem> items;
}

/// One labelled figure and its optional note.
final class UiStatItem {
  const UiStatItem({required this.label, required this.value, this.note});
  final String label;
  final String value;
  final String? note;
}

/// Validates the stats payload and its type-specific limits.
UiStatsBlock parseUiStats(Map<String, dynamic> map) {
  final title = v.optionalText(map, 'title');
  return UiStatsBlock(
    title: title,
    items: v
        .objects(map, 'items', 1, 4)
        .map(
          (item) => UiStatItem(
            label: v.text(item, 'label'),
            value: v.text(item, 'value'),
            note: v.optionalText(item, 'note'),
          ),
        )
        .toList(),
  );
}

/// Copy/search text uses saved labels and defaults, never local edits.
List<String> plainUiStats(UiStatsBlock block, UiPlainTextOptions options) {
  final lines = <String>[];
  final items = block.items;
  for (final item in items) {
    lines.add(
      '${item.label}: ${item.value}${item.note == null ? '' : ' (${item.note})'}',
    );
  }
  return lines;
}

const uiBlockDefinition = UiBlockDefinition<UiStatsBlock>(
  type: 'stats',
  parse: parseUiStats,
  plainText: plainUiStats,
);
