// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/painting.dart';

import '../../../../core/config/typography.dart';
import '../../../../core/utils/markdown_plain_text.dart';
import '../../domain/repositories/message_repository.dart';

/// A Markdown message as in-chat search shows it: rendered, not raw.
///
/// Search draws its highlights over one flat string, so the Markdown is laid
/// out as text whose runs keep their bold, italic, code and link look.
/// Without this, a match put the message back into its source (`**…**`,
/// `[label](url)`) until search closed.
final class SearchDisplayText {
  SearchDisplayText._(this.runs)
    : text = runs.map((run) => run.text).join(),
      _starts = _runStarts(runs);

  /// [markdown] with its syntax rendered. Hidden destinations never become
  /// searchable text. [query] remains accepted for existing view callers.
  factory SearchDisplayText.markdown(String markdown, {String query = ''}) =>
      SearchDisplayText._(markdownToTextRuns(markdown));

  /// Every run, in order. Together they spell [text].
  final List<MarkdownTextRun> runs;

  /// What the reader sees, and what highlight offsets index.
  final String text;

  final List<int> _starts;

  static List<int> _runStarts(List<MarkdownTextRun> runs) {
    final starts = <int>[];
    var offset = 0;
    for (final run in runs) {
      starts.add(offset);
      offset += run.text.length;
    }
    return starts;
  }

  /// [range], an offset into [source], moved onto [text].
  ///
  /// The n-th occurrence of the matched text stays the n-th. When rendering
  /// hid or added an occurrence that order is lost, and the result is null so
  /// the caller falls back to the first match.
  SearchTextRange? rangeFrom(String source, SearchTextRange? range) =>
      mapRange(source, text, range);

  /// Maps an older raw-source route range onto the shared rendered text.
  static SearchTextRange? mapRange(
    String source,
    String text,
    SearchTextRange? range,
  ) {
    if (range == null || !range.isValidFor(source)) return null;
    if (source == text) return range;
    final matched = source.substring(range.start, range.end);
    final before = SearchTextRange.literalMatches(source, matched);
    final index = before.indexWhere((hit) => hit.start == range.start);
    final after = SearchTextRange.literalMatches(text, matched);
    if (index < 0 || after.length != before.length) return null;
    return after[index];
  }

  /// The runs covering `[start, end)` of [text], cut to that span.
  List<MarkdownTextRun> slice(int start, int end) {
    final pieces = <MarkdownTextRun>[];
    for (var i = 0; i < runs.length; i++) {
      final run = runs[i];
      final runStart = _starts[i];
      final runEnd = runStart + run.text.length;
      if (runEnd <= start || runStart >= end) continue;
      pieces.add(
        MarkdownTextRun(
          run.text.substring(
            math.max(start, runStart) - runStart,
            math.min(end, runEnd) - runStart,
          ),
          run.format,
        ),
      );
    }
    return pieces;
  }
}

/// What [format] adds to search-mode text, or null for plain text.
///
/// Inside a highlight ([highlighted]) a link keeps the highlight's ink and
/// code drops its tint, so the match stays legible on the highlight fill.
TextStyle? searchRunStyle(
  MarkdownTextFormat format, {
  required Color linkColor,
  required Color codeTint,
  bool highlighted = false,
}) {
  if (format == MarkdownTextFormat.plain) return null;
  final link = format.has(MarkdownTextFormat.link) && !highlighted;
  final code = format.has(MarkdownTextFormat.code);
  final decorations = [
    if (link) TextDecoration.underline,
    if (format.has(MarkdownTextFormat.strikethrough))
      TextDecoration.lineThrough,
  ];
  return TextStyle(
    color: link ? linkColor : null,
    backgroundColor: code && !highlighted ? codeTint : null,
    fontWeight: format.has(MarkdownTextFormat.bold) ? FontWeight.bold : null,
    fontStyle: format.has(MarkdownTextFormat.italic) ? FontStyle.italic : null,
    fontFamily: code ? AppTypography.mono.fontFamily : null,
    decoration: decorations.isEmpty
        ? null
        : TextDecoration.combine(decorations),
    decorationColor: link ? linkColor : null,
  );
}
