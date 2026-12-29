// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// A compact, immutable specification sheet.
final class UiFactsBlock extends UiBlock {
  UiFactsBlock({super.title, this.kicker, required List<UiFactItem> items})
    : items = List.unmodifiable(items);
  final String? kicker;
  final List<UiFactItem> items;
}

/// A key and its supplied value.
final class UiFactItem {
  const UiFactItem({required this.label, required this.value});
  final String label;
  final String value;
}

/// Validates the specification sheet and its item limit.
UiFactsBlock parseUiFacts(Map<String, dynamic> map) => UiFactsBlock(
  title: v.optionalText(map, 'title'),
  kicker: v.optionalText(map, 'kicker'),
  items: v
      .objects(map, 'items', 1, 16)
      .map(
        (item) => UiFactItem(
          label: v.text(item, 'label'),
          value: v.text(item, 'value', cap: 400),
        ),
      )
      .toList(),
);

/// Keeps source key/value pairs readable in copies and notifications.
List<String> plainUiFacts(UiFactsBlock block, UiPlainTextOptions options) => [
  if (block.kicker != null) block.kicker!,
  for (final item in block.items) '${item.label}: ${item.value}',
];

const uiBlockDefinition = UiBlockDefinition<UiFactsBlock>(
  type: 'facts',
  parse: parseUiFacts,
  plainText: plainUiFacts,
);
