// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// Wire states are also the words in the copy/search fallback.
enum UiProgressStatus { done, active, pending, failed, skipped }

/// One reported step, with an optional source detail and timestamp.
final class UiProgressItem {
  const UiProgressItem({
    required this.label,
    required this.status,
    this.detail,
    this.time,
  });
  final String label;
  final UiProgressStatus status;
  final String? detail, time;
}

/// Read-only job status; this does not start work or pretend to stream updates.
final class UiProgressBlock extends UiBlock {
  UiProgressBlock({
    required String title,
    required List<UiProgressItem> items,
    this.percent,
    this.eta,
  }) : items = List.unmodifiable(items),
       super(title: title);
  final List<UiProgressItem> items;
  final double? percent;
  final String? eta;

  /// Skipped work is resolved; failed work still needs attention.
  double get effectivePercent =>
      percent ??
      100 *
          items
              .where(
                (i) =>
                    i.status == UiProgressStatus.done ||
                    i.status == UiProgressStatus.skipped,
              )
              .length /
          items.length;
}

String _text(Map<String, dynamic> map, String key, int cap) {
  final value = v.text(map, key, truncate: false);
  if (value.isEmpty || value.runes.length > cap) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return value;
}

String? _optionalText(Map<String, dynamic> map, String key, int cap) =>
    map.containsKey(key) ? _text(map, key, cap) : null;

/// Rejects impossible percentages and unknown states instead of guessing.
UiProgressBlock parseUiProgress(Map<String, dynamic> map) {
  final percent = v.optionalNumber(map, 'percent');
  if (percent != null) v.inRange(percent, 0, 100);
  return UiProgressBlock(
    title: _text(map, 'title', 200),
    percent: percent,
    eta: _optionalText(map, 'eta', 200),
    items: [
      for (final item in v.objects(map, 'items', 1, 20))
        UiProgressItem(
          label: _text(item, 'label', 120),
          status: v.enumValue(item, 'status', UiProgressStatus.values),
          detail: _optionalText(item, 'detail', 200),
          time: _optionalText(item, 'time', 200),
        ),
    ],
  );
}

List<String> plainUiProgress(
  UiProgressBlock block,
  UiPlainTextOptions options,
) => [
  '${uiPlainNumber(block.effectivePercent)} %',
  for (final item in block.items) ...[
    '${item.status.name}: ${item.label}${item.time == null ? '' : ' · ${item.time}'}',
    if (item.detail != null) '  ${item.detail}',
  ],
  if (block.eta != null) block.eta!,
];

const uiBlockDefinition = UiBlockDefinition<UiProgressBlock>(
  type: 'progress',
  parse: parseUiProgress,
  plainText: plainUiProgress,
);
