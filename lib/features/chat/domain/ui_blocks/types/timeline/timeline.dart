// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// A dated sequence, preserving the source's event order.
final class UiTimelineBlock extends UiBlock {
  UiTimelineBlock({super.title, required List<UiTimelineItem> items})
    : items = List.unmodifiable(items);
  final List<UiTimelineItem> items;
}

/// A date label and event with optional supporting detail.
final class UiTimelineItem {
  const UiTimelineItem({required this.date, required this.title, this.detail});
  final String date;
  final String title;
  final String? detail;
}

/// Accepts human date labels without guessing dates or time zones.
UiTimelineBlock parseUiTimeline(Map<String, dynamic> map) => UiTimelineBlock(
  title: v.optionalText(map, 'title'),
  items: v
      .objects(map, 'items', 1, 20)
      .map(
        (item) => UiTimelineItem(
          date: v.text(item, 'date'),
          title: v.text(item, 'title'),
          detail: v.optionalText(item, 'detail', cap: 400),
        ),
      )
      .toList(),
);

/// Dates remain attached to their events in plain copies.
List<String> plainUiTimeline(
  UiTimelineBlock block,
  UiPlainTextOptions options,
) => [
  for (final item in block.items) ...[
    '${item.date} · ${item.title}',
    if (item.detail != null) item.detail!,
  ],
];

const uiBlockDefinition = UiBlockDefinition<UiTimelineBlock>(
  type: 'timeline',
  parse: parseUiTimeline,
  plainText: plainUiTimeline,
);
