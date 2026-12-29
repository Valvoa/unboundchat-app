// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// A small set of alternatives.
final class UiCompareBlock extends UiBlock {
  UiCompareBlock({super.title, required List<UiCompareItem> items})
    : items = List.unmodifiable(items);
  final List<UiCompareItem> items;
}

/// Plain-text details about one alternative.
final class UiCompareItem {
  UiCompareItem({
    required this.name,
    this.subtitle,
    this.badge,
    this.price,
    this.pick = false,
    List<String> highlights = const [],
    List<String> pros = const [],
    List<String> cons = const [],
  }) : highlights = List.unmodifiable(highlights),
       pros = List.unmodifiable(pros),
       cons = List.unmodifiable(cons);
  final String name;
  final String? subtitle;
  final String? badge;
  final String? price;
  final bool pick;
  final List<String> highlights;
  final List<String> pros;
  final List<String> cons;
}

/// Validates the compare payload and its type-specific limits.
UiCompareBlock parseUiCompare(Map<String, dynamic> map) {
  final title = v.optionalText(map, 'title');
  return UiCompareBlock(
    title: title,
    items: v
        .objects(map, 'items', 2, 4)
        .map(
          (item) => UiCompareItem(
            name: v.text(item, 'name'),
            subtitle: v.optionalText(item, 'subtitle'),
            badge: v.optionalText(item, 'badge'),
            price: v.optionalText(item, 'price'),
            pick: v.boolean(item, 'pick'),
            highlights: v.optionalStrings(item, 'highlights', 6),
            pros: v.optionalStrings(item, 'pros', 6),
            cons: v.optionalStrings(item, 'cons', 6),
          ),
        )
        .toList(),
  );
}

/// Copy/search text uses saved labels and defaults, never local edits.
List<String> plainUiCompare(UiCompareBlock block, UiPlainTextOptions options) {
  final lines = <String>[];
  final pros = options.pros;
  final cons = options.cons;
  final items = block.items;
  for (final item in items) {
    lines.addAll([
      item.name,
      if (item.subtitle != null) item.subtitle!,
      if (item.badge != null) item.badge!,
      if (item.price != null) item.price!,
      ...item.highlights.map((text) => '- $text'),
      if (item.pros.isNotEmpty) '$pros:',
      ...item.pros.map((text) => '- $text'),
      if (item.cons.isNotEmpty) '$cons:',
      ...item.cons.map((text) => '- $text'),
    ]);
  }
  return lines;
}

const uiBlockDefinition = UiBlockDefinition<UiCompareBlock>(
  type: 'compare',
  parse: parseUiCompare,
  plainText: plainUiCompare,
  validateState: restoreUiCompare,
);

/// Keeps only expansion indexes that belong to cards with supporting details.
Map<String, dynamic> restoreUiCompare(UiCompareBlock block, Map saved) {
  final expanded = saved['expanded'];
  return {
    'expanded': [
      if (expanded is List)
        ...expanded
            .whereType<int>()
            .where(
              (i) =>
                  i >= 0 &&
                  i < block.items.length &&
                  (block.items[i].pros.isNotEmpty ||
                      block.items[i].cons.isNotEmpty),
            )
            .toSet(),
    ],
  };
}
