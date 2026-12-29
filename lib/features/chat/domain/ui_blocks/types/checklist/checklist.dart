// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// A packing or preparation list with stable flattened item positions.
final class UiChecklistBlock extends UiBlock {
  UiChecklistBlock({super.title, required List<UiChecklistGroup> groups})
    : groups = List.unmodifiable(groups);
  final List<UiChecklistGroup> groups;
  List<UiChecklistItem> get items => [
    for (final group in groups) ...group.items,
  ];
}

/// An optional heading and its bounded list.
final class UiChecklistGroup {
  UiChecklistGroup(this.name, List<UiChecklistItem> items)
    : items = List.unmodifiable(items);
  final String? name;
  final List<UiChecklistItem> items;
}

/// The saved source's default completion flag.
final class UiChecklistItem {
  const UiChecklistItem(this.text, this.checked);
  final String text;
  final bool checked;
}

/// Parses groups or a flat list, with one total budget.
UiChecklistBlock parseUiChecklist(Map<String, dynamic> map) {
  if (map.containsKey('groups') && map.containsKey('items')) {
    throw UiBlockInvalidReason.outOfRange;
  }
  final groups = map.containsKey('groups')
      ? v.objects(map, 'groups', 1, 40)
      : <Map<String, dynamic>>[
          {'items': v.required(map, 'items')},
        ];
  var count = 0;
  final result = <UiChecklistGroup>[];
  for (final group in groups) {
    final items = v.objects(group, 'items', 1, 40);
    count += items.length;
    if (count > 40) throw UiBlockInvalidReason.tooMany;
    result.add(
      UiChecklistGroup(v.optionalText(group, 'name'), [
        for (final item in items)
          UiChecklistItem(v.text(item, 'text'), v.boolean(item, 'checked')),
      ]),
    );
  }
  return UiChecklistBlock(title: v.optionalText(map, 'title'), groups: result);
}

/// Human-readable check marks keep the source defaults.
List<String> plainUiChecklist(
  UiChecklistBlock block,
  UiPlainTextOptions options,
) => [
  for (final group in block.groups) ...[
    if (group.name != null) group.name!,
    for (final item in group.items)
      '- [${item.checked ? 'x' : ' '}] ${item.text}',
  ],
];

/// An absent draft keeps the model's defaults; an empty list clears them.
Map<String, dynamic> restoreUiChecklist(UiChecklistBlock block, Map saved) {
  final checked = saved['checked'];
  return checked is! List
      ? {}
      : {
          'checked': checked
              .whereType<int>()
              .where((i) => i >= 0 && i < block.items.length)
              .toSet()
              .toList(),
        };
}

const uiBlockDefinition = UiBlockDefinition<UiChecklistBlock>(
  type: 'checklist',
  parse: parseUiChecklist,
  plainText: plainUiChecklist,
  validateState: restoreUiChecklist,
);
