// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// An ordered sequence with optional local checkboxes.
final class UiStepsBlock extends UiBlock {
  UiStepsBlock({
    super.title,
    required List<UiStepItem> items,
    this.checkable = false,
  }) : items = List.unmodifiable(items);
  final List<UiStepItem> items;
  final bool checkable;
}

/// One step with optional detail and metadata.
final class UiStepItem {
  const UiStepItem({required this.title, this.detail, this.meta});
  final String title;
  final String? detail;
  final String? meta;
}

/// Validates the steps payload and its type-specific limits.
UiStepsBlock parseUiSteps(Map<String, dynamic> map) {
  final title = v.optionalText(map, 'title');
  return UiStepsBlock(
    title: title,
    checkable: v.boolean(map, 'checkable'),
    items: v
        .objects(map, 'items', 1, 20)
        .map(
          (item) => UiStepItem(
            title: v.text(item, 'title'),
            detail: v.optionalText(item, 'detail', cap: 400),
            meta: v.optionalText(item, 'meta'),
          ),
        )
        .toList(),
  );
}

/// Copy/search text uses saved labels and defaults, never local edits.
List<String> plainUiSteps(UiStepsBlock block, UiPlainTextOptions options) {
  final lines = <String>[];
  final items = block.items;
  for (var i = 0; i < items.length; i++) {
    final item = items[i];
    lines.add('${i + 1}. ${item.title}');
    if (item.detail != null) lines.add('   ${item.detail}');
    if (item.meta != null) lines.add('   ${item.meta}');
  }
  return lines;
}

const uiBlockDefinition = UiBlockDefinition<UiStepsBlock>(
  type: 'steps',
  parse: parseUiSteps,
  plainText: plainUiSteps,
  validateState: restoreUiSteps,
);

/// Discards saved values that do not belong to the current controls.
Map<String, dynamic> restoreUiSteps(UiStepsBlock block, Map saved) {
  final checked = saved['checked'];
  return {
    'checked': [
      if (checked is List && block.checkable)
        ...checked
            .whereType<int>()
            .where((i) => i >= 0 && i < block.items.length)
            .toSet(),
    ],
  };
}
