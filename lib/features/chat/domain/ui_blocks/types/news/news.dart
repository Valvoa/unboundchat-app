// SPDX-License-Identifier: MIT
import 'package:unboundchat/core/utils/markdown_plain_text.dart';
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';
import '../links/links.dart' show UiLinkItem, uiMediaUrl;

/// Source-reported urgency. Normal items have no urgency badge.
enum UiNewsUrgency { breaking, update, normal }

/// One sourced news brief; missing facts stay absent.
final class UiNewsBlock extends UiBlock {
  UiNewsBlock({
    required String title,
    required this.summary,
    this.urgency = UiNewsUrgency.normal,
    this.region,
    this.date,
    this.topic,
    List<String> points = const [],
    this.unknown,
    List<UiLinkItem> sources = const [],
    this.image,
  }) : points = List.unmodifiable(points),
       sources = List.unmodifiable(sources),
       super(title: title);
  final UiNewsUrgency urgency;
  final String summary;
  final String? region, date, topic, unknown, image;
  final List<String> points;
  final List<UiLinkItem> sources;
}

/// Verbatim content is never silently cut: an invalid block keeps its raw text.
String newsText(Map<String, dynamic> map, String key, int cap) {
  final value = v.text(map, key, truncate: false);
  if (value.isEmpty || value.runes.length > cap) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return value;
}

String? newsOptionalText(Map<String, dynamic> map, String key, int cap) =>
    map.containsKey(key) ? newsText(map, key, cap) : null;

/// Strict calendar validation, including leap days and explicit time offsets.
String newsDate(Object? raw, {bool dateOnly = true}) {
  if (raw is! String) throw UiBlockInvalidReason.wrongType;
  final shape = RegExp(
    r'^\d{4}-\d{2}-\d{2}(T\d{2}:\d{2}(:\d{2}(\.\d{1,6})?)?(Z|[+-]\d{2}:\d{2}))?$',
  );
  if (!shape.hasMatch(raw) || (!dateOnly && raw.length == 10)) {
    throw UiBlockInvalidReason.outOfRange;
  }
  final wall = newsWallDate(raw);
  if (wall.year != int.parse(raw.substring(0, 4)) ||
      wall.month != int.parse(raw.substring(5, 7)) ||
      wall.day != int.parse(raw.substring(8, 10)) ||
      (raw.length > 10 &&
          (int.parse(raw.substring(11, 13)) > 23 ||
              int.parse(raw.substring(14, 16)) > 59 ||
              (raw.length > 19 &&
                  raw[16] == ':' &&
                  int.parse(raw.substring(17, 19)) > 59)))) {
    throw UiBlockInvalidReason.outOfRange;
  }
  final offset = RegExp(r'[+-](\d{2}):(\d{2})$').firstMatch(raw);
  if (offset != null &&
      (int.parse(offset[1]!) > 23 || int.parse(offset[2]!) > 59)) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return raw;
}

/// Keeps the source's civil day, as the shipped event block does.
DateTime newsWallDate(String source) =>
    DateTime.parse(source.replaceFirst(RegExp(r'(Z|[+-]\d{2}:\d{2})$'), ''));

UiNewsBlock parseUiNews(Map<String, dynamic> map) => UiNewsBlock(
  title: newsText(map, 'title', 160),
  summary: newsText(map, 'summary', 700),
  urgency: map.containsKey('urgency')
      ? v.enumValue(map, 'urgency', UiNewsUrgency.values)
      : UiNewsUrgency.normal,
  region: newsOptionalText(map, 'region', 40),
  date: map.containsKey('date') ? newsDate(map['date']) : null,
  topic: newsOptionalText(map, 'topic', 80),
  points: [
    if (map.containsKey('points'))
      for (final point in v.list(map, 'points', 0, 6))
        newsText({'point': point}, 'point', 200),
  ],
  unknown: newsOptionalText(map, 'unknown', 400),
  sources: [
    if (map.containsKey('sources'))
      for (final source in v.objects(map, 'sources', 0, 6))
        UiLinkItem(
          title: newsText(source, 'title', 160),
          url: uiMediaUrl(v.required(source, 'url')),
        ),
  ],
  image: map.containsKey('image') ? uiMediaUrl(map['image']) : null,
);

List<String> plainUiNews(UiNewsBlock block, UiPlainTextOptions options) => [
  [
    if (block.urgency != UiNewsUrgency.normal) block.urgency.name.toUpperCase(),
    if (block.region != null) block.region!,
    if (block.date != null) block.date!,
    if (block.topic != null) block.topic!,
  ].join(' · '),
  options.markdown ? block.summary : markdownToPlainText(block.summary),
  for (final point in block.points) '• $point',
  if (block.unknown != null) 'Not yet confirmed: ${block.unknown}',
  if (block.sources.isNotEmpty)
    'Sources: ${block.sources.map((s) => '${s.title} (${s.url})').join(' · ')}',
  if (block.image != null) block.image!,
];

const uiBlockDefinition = UiBlockDefinition<UiNewsBlock>(
  type: 'news',
  parse: parseUiNews,
  plainText: plainUiNews,
);
