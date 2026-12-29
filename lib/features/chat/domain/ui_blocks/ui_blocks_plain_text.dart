// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'ui_block_base.dart';
import 'ui_block_invalid.dart';
import 'ui_block_registry.g.dart';
import 'ui_message_segments.dart';
import 'ui_plain_text.dart';

export 'ui_plain_text.dart' show UiPlainTextStyle;

/// Replaces valid visuals with saved labels and defaults, never local edits.
/// Invalid and terminal unfinished fences remain byte-for-byte intact;
/// unfinished tails vanish only while [isStreaming].
/// [omitInvalid] hides rejected cards on quote and search preview surfaces.
/// [preview] selects prose first, then short source-only card summaries. Broken
/// cards use [previewFallback], so previews never expose their JSON bodies.
String uiBlocksToPlainText(
  String text, {
  UiPlainTextStyle style = UiPlainTextStyle.markdown,
  String prosLabel = 'Pros',
  String consLabel = 'Cons',
  bool preview = false,
  bool omitInvalid = false,
  String previewFallback = '',
  bool isStreaming = false,
}) {
  final segments = splitUiSegments(text, isStreaming: isStreaming);
  if (segments.length == 1 && segments.single is UiMarkdownSegment) return text;
  if (preview) return _previewText(segments, previewFallback);
  final result = StringBuffer();
  var offset = 0;
  for (final segment in segments) {
    switch (segment) {
      case UiMarkdownSegment(:final markdown):
        result.write(markdown);
        offset += markdown.length;
      case UiBlockSegment(:final block, :final source):
        // The splitter owns fence recognition. Track its spans only to retain
        // rejected fences, including indentation, marker length and CRLF.
        final sourceStart = text.indexOf('\n', offset) + 1;
        final newline = text.indexOf('\n', sourceStart + source.length);
        var end = newline < 0 ? text.length : newline;
        if (end > offset && text[end - 1] == '\r') end--;
        result.write(
          block is UiBlockInvalid
              ? (omitInvalid ? '' : text.substring(offset, end))
              : _render(block, style, prosLabel, consLabel),
        );
        offset = end;
      case UiPendingBlockSegment():
        break;
      case UiIncompleteBlockSegment(:final source):
        if (!omitInvalid) result.write(source);
    }
  }
  return result.toString();
}

String _render(
  UiBlock block,
  UiPlainTextStyle style,
  String pros,
  String cons,
) {
  if (block is UiBlockInvalid) return block.source;
  final definition = uiBlockDefinitions.firstWhere(
    (entry) => entry.accepts(block),
  );
  final options = UiPlainTextOptions(style: style, pros: pros, cons: cons);
  return [
    if (block.title case final title?) options.markdown ? '**$title**' : title,
    ...definition.renderText(block, options),
  ].join('\n');
}

String _previewText(List<UiMessageSegment> segments, String fallback) {
  final prose = <String>[];
  final blocks = <String>[];
  for (final segment in segments) {
    switch (segment) {
      case UiMarkdownSegment(:final markdown):
        prose.add(markdown);
      case UiBlockSegment(:final source, :final impliedType):
        final summary = _blockSummary(source, impliedType);
        if (summary.isNotEmpty) blocks.add(summary);
      case UiPendingBlockSegment():
      case UiIncompleteBlockSegment():
        break;
    }
  }
  final words = prose.join('\n').trim();
  return words.isNotEmpty
      ? words
      : blocks.isNotEmpty
      ? blocks.join(' · ')
      : fallback;
}

String _field(Object? value) => switch (value) {
  String() => value.trim(),
  num() => value == 0 ? '0' : uiPlainNumber(value),
  _ => '',
};

Map<String, dynamic> _object(Object? value) =>
    value is Map<String, dynamic> ? value : const {};

String _join(Iterable<String> parts, String separator) =>
    parts.where((part) => part.isNotEmpty).join(separator);

// Metadata identifiers describe the wire shape, not the reader's answer.
const _previewMetadata = {
  'type',
  'v',
  'kind',
  'tone',
  'status',
  'urgency',
  'id',
  'url',
  'image',
};

String _firstWords(Object? value) {
  if (value is String) return value.trim();
  final children = value is Map<String, dynamic>
      ? value.entries
            .where((entry) => !_previewMetadata.contains(entry.key))
            .map((entry) => entry.value)
      : value is List
      ? value
      : const <Object?>[];
  for (final child in children) {
    final words = _firstWords(child);
    if (words.isNotEmpty) return words;
  }
  return '';
}

String _blockSummary(String source, String? impliedType) {
  // Same bound as the relay: a giant or corrupt card falls back visibly.
  if (source.length > 65536) return '';
  Object? decoded;
  try {
    decoded = jsonDecode(source);
    // log-hygiene: ignore malformed cards use the caller's visible previewFallback
  } on FormatException {
    return '';
  }
  final map = _object(decoded);
  final type = map['type'] ?? impliedType;
  final title = _field(map['title']);
  String field(String key) => _field(map[key]);
  final detail = switch (type) {
    'news' => field('summary'),
    'booking' || 'event' => field('start'),
    'flight' =>
      _field(_object(map['from'])['scheduled']).isNotEmpty
          ? _field(_object(map['from'])['scheduled'])
          : field('date'),
    'quote' => field('author'),
    'weather' => _field(_object(map['now'])['condition']),
    _ => '',
  };
  final primary = switch (type) {
    'flight' => _join([
      field('number'),
      _join([
        _field(_object(map['from'])['code']),
        _field(_object(map['to'])['code']),
      ], ' → '),
    ], ' '),
    'ticker' => _join([
      field('symbol'),
      field('price'),
      field('currency'),
    ], ' '),
    'score' => _scoreSummary(map),
    'quote' => field('text'),
    'weather' => field('location'),
    _ => '',
  };
  final words = _join([primary, detail], ' — ');
  if (title.isNotEmpty) {
    return _join([title, primary.isEmpty ? detail : words], ' — ');
  }
  return words.isNotEmpty ? words : _firstWords(map);
}

String _scoreSummary(Map<String, dynamic> map) {
  final home = _object(map['home']);
  final away = _object(map['away']);
  return _join([
    _field(home['name']),
    home['score'] is num && away['score'] is num
        ? '${_field(home['score'])} – ${_field(away['score'])}'
        : 'vs',
    _field(away['name']),
  ], ' ');
}
