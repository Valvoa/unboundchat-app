// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// Alternative versions of the same answer.
final class UiTabsBlock extends UiBlock {
  UiTabsBlock({super.title, required List<UiTabItem> tabs})
    : tabs = List.unmodifiable(tabs);
  final List<UiTabItem> tabs;
}

final class UiTabItem {
  const UiTabItem(this.label, this.content);
  final String label;
  final String content;
}

UiTabsBlock parseUiTabs(Map<String, dynamic> map) {
  final tabs = <UiTabItem>[];
  for (final item in v.objects(map, 'tabs', 2, 5)) {
    final content = v.text(item, 'content', truncate: false);
    if (content.runes.length > 800) throw UiBlockInvalidReason.tooMany;
    tabs.add(UiTabItem(v.text(item, 'label'), content));
  }
  return UiTabsBlock(title: v.optionalText(map, 'title'), tabs: tabs);
}

List<String> plainUiTabs(UiTabsBlock block, UiPlainTextOptions options) => [
  for (final tab in block.tabs) ...[tab.label, tab.content],
];

Map<String, dynamic> restoreUiTabs(UiTabsBlock block, Map saved) {
  final selected = saved['selected'];
  return selected is int && selected >= 0 && selected < block.tabs.length
      ? {'selected': selected}
      : {};
}

const uiBlockDefinition = UiBlockDefinition<UiTabsBlock>(
  type: 'tabs',
  parse: parseUiTabs,
  plainText: plainUiTabs,
  validateState: restoreUiTabs,
);
