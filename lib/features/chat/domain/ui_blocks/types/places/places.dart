// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';
import '../place/place.dart';

/// A bounded list whose place details can expand inline.
final class UiPlacesBlock extends UiBlock {
  UiPlacesBlock({super.title, this.location, required List<UiPlace> items})
    : items = List.unmodifiable(items);
  final String? location;
  final List<UiPlace> items;
}

UiPlacesBlock parseUiPlaces(Map<String, dynamic> map) => UiPlacesBlock(
  title: v.optionalText(map, 'title'),
  location: v.optionalText(map, 'location'),
  items: v.objects(map, 'items', 2, 10).map(parsePlace).toList(),
);

List<String> plainUiPlaces(UiPlacesBlock block, UiPlainTextOptions options) => [
  if (block.location != null) block.location!,
  for (var i = 0; i < block.items.length; i++) ...[
    '${i + 1}. ${block.items[i].name}',
    ...placePlainText(block.items[i]).skip(1).map((line) => '   $line'),
  ],
];

Map<String, dynamic> restoreUiPlaces(UiPlacesBlock block, Map saved) {
  final expanded = saved['expanded'];
  return {
    'expanded': [
      if (expanded is List)
        ...expanded
            .whereType<int>()
            .where((i) => i >= 0 && i < block.items.length)
            .toSet(),
    ],
  };
}

const uiBlockDefinition = UiBlockDefinition<UiPlacesBlock>(
  type: 'places',
  parse: parseUiPlaces,
  plainText: plainUiPlaces,
  validateState: restoreUiPlaces,
);
