// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// Questions with inline Markdown answers.
final class UiFaqBlock extends UiBlock {
  UiFaqBlock({super.title, required List<UiFaqItem> items})
    : items = List.unmodifiable(items);
  final List<UiFaqItem> items;
}

/// One question and answer.
final class UiFaqItem {
  const UiFaqItem(this.q, this.a);
  final String q;
  final String a;
}

/// Parses at most twelve questions.
UiFaqBlock parseUiFaq(Map<String, dynamic> map) => UiFaqBlock(
  title: v.optionalText(map, 'title'),
  items: [
    for (final item in v.objects(map, 'items', 1, 12))
      UiFaqItem(v.text(item, 'q'), v.text(item, 'a', cap: 1600)),
  ],
);

List<String> plainUiFaq(UiFaqBlock block, UiPlainTextOptions options) => [
  for (final item in block.items) ...[item.q, item.a],
];

Map<String, dynamic> restoreUiFaq(UiFaqBlock block, Map saved) {
  final open = saved['open'];
  return open is! List
      ? {}
      : {
          'open': open
              .whereType<int>()
              .where((i) => i >= 0 && i < block.items.length)
              .toSet()
              .toList(),
        };
}

const uiBlockDefinition = UiBlockDefinition<UiFaqBlock>(
  type: 'faq',
  parse: parseUiFaq,
  plainText: plainUiFaq,
  validateState: restoreUiFaq,
);
