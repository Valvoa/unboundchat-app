// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

import '../links/links.dart' show uiMediaUrl;

/// A calendar event retaining its source offset for the visible date tile.
final class UiEventBlock extends UiBlock {
  const UiEventBlock({
    required String title,
    required this.start,
    this.end,
    this.allDay = false,
    this.location,
    this.notes,
    this.url,
  }) : super(title: title);
  final String start;
  final String? end;
  final bool allDay;
  final String? location;
  final String? notes;
  final String? url;
  DateTime get startUtc => DateTime.parse(start).toUtc();
  DateTime? get endUtc => end == null ? null : DateTime.parse(end!).toUtc();
  DateTime get wallStart =>
      DateTime.parse(start.replaceFirst(RegExp(r'(Z|[+-]\d{2}:\d{2})$'), ''));
}

String _date(Map<String, dynamic> map, String key) {
  final source = v.text(map, key, truncate: false);
  final shape = RegExp(
    r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d{1,6})?)?(Z|[+-]\d{2}:\d{2})$',
  );
  final parsed = DateTime.tryParse(source);
  final wall = DateTime.tryParse(
    source.replaceFirst(RegExp(r'(Z|[+-]\d{2}:\d{2})$'), ''),
  );
  if (!shape.hasMatch(source) ||
      parsed == null ||
      wall == null ||
      wall.year.toString().padLeft(4, '0') != source.substring(0, 4) ||
      wall.month != int.parse(source.substring(5, 7)) ||
      wall.day != int.parse(source.substring(8, 10)) ||
      int.parse(source.substring(11, 13)) > 23 ||
      int.parse(source.substring(14, 16)) > 59 ||
      (source.length > 19 &&
          source[16] == ':' &&
          int.parse(source.substring(17, 19)) > 59)) {
    throw UiBlockInvalidReason.outOfRange;
  }
  final offset = RegExp(r'[+-](\d{2}):(\d{2})$').firstMatch(source);
  if (offset != null &&
      (int.parse(offset[1]!) > 23 || int.parse(offset[2]!) > 59)) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return source;
}

UiEventBlock parseUiEvent(Map<String, dynamic> map) {
  final start = _date(map, 'start');
  final end = map.containsKey('end') ? _date(map, 'end') : null;
  if (end != null && !DateTime.parse(end).isAfter(DateTime.parse(start))) {
    throw UiBlockInvalidReason.outOfRange;
  }
  if (v.boolean(map, 'allDay') &&
      end != null &&
      end.substring(0, 10).compareTo(start.substring(0, 10)) <= 0) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return UiEventBlock(
    title: v.text(map, 'title'),
    start: start,
    end: end,
    allDay: v.boolean(map, 'allDay'),
    location: v.optionalText(map, 'location'),
    notes: v.optionalText(map, 'notes', cap: 2000),
    url: map.containsKey('url') ? uiMediaUrl(map['url']) : null,
  );
}

List<String> plainUiEvent(UiEventBlock block, UiPlainTextOptions options) => [
  block.start,
  if (block.end != null) block.end!,
  if (block.location != null) block.location!,
  if (block.notes != null) block.notes!,
  if (block.url != null) block.url!,
];

const uiBlockDefinition = UiBlockDefinition<UiEventBlock>(
  type: 'event',
  parse: parseUiEvent,
  plainText: plainUiEvent,
);
