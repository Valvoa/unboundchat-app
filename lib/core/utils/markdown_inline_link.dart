// SPDX-License-Identifier: MIT
import 'package:markdown/markdown.dart' as markdown;

/// One validated inline link, with its source boundary and decoded label.
class MarkdownInlineLink {
  /// Creates a link parsed from its bounded Markdown source.
  const MarkdownInlineLink({
    required this.label,
    required this.rawLabel,
    required this.url,
    required this.end,
    this.title,
  });

  /// The label's plain text for the inline renderer.
  final String label;

  /// Original label formatting for the rich renderer.
  final String rawLabel;

  /// The CommonMark destination, preserving percent-encoded characters.
  final String url;

  /// The exclusive source offset after the complete link.
  final int end;

  /// Optional title metadata, separate from the destination.
  final String? title;
}

/// A protected code range supplied by the canonical Markdown code scanner.
typedef MarkdownProtectedRange = ({int start, int end});

/// Indexes one source once so incomplete bracket prefixes do not rescan it.
/// Reuse this parser while visiting successive offsets in the same source.
class MarkdownInlineLinkParser {
  /// Builds escape-aware delimiter indexes, ignoring protected code bytes.
  MarkdownInlineLinkParser(this.text, {this.protectedRanges = const []})
    : _specialPrefix = List<int>.filled(text.length + 1, 0),
      _lastCloseParen = text.lastIndexOf(')'),
      _lastCloseAngle = text.lastIndexOf('>') {
    final brackets = <int>[];
    final parentheses = <int>[];
    var rangeIndex = 0;
    var escaped = false;
    for (var i = 0; i < text.length; i++) {
      while (rangeIndex < protectedRanges.length &&
          protectedRanges[rangeIndex].end <= i) {
        rangeIndex++;
      }
      final inCode =
          rangeIndex < protectedRanges.length &&
          protectedRanges[rangeIndex].start <= i;
      final character = text[i];
      _specialPrefix[i + 1] =
          _specialPrefix[i] +
          ((character == '<' || character == '"' || character == "'") ? 1 : 0);
      if (inCode) continue;
      if (escaped) {
        _escaped.add(i);
        escaped = false;
        continue;
      }
      if (character == '\\') {
        escaped = true;
      } else if (character == '[') {
        brackets.add(i);
      } else if (character == ']' && brackets.isNotEmpty) {
        _bracketEnds[brackets.removeLast()] = i;
      } else if (character == '(') {
        parentheses.add(i);
      } else if (character == ')' && parentheses.isNotEmpty) {
        _parenEnds[parentheses.removeLast()] = i;
      }
    }
  }

  /// Source represented by these indexes.
  final String text;

  /// Sorted, non-overlapping code ranges from the shared code scanner.
  final List<MarkdownProtectedRange> protectedRanges;
  final _bracketEnds = <int, int>{};
  final _parenEnds = <int, int>{};
  final _escaped = <int>{};
  final List<int> _specialPrefix;
  final int _lastCloseParen;
  final int _lastCloseAngle;
  static const _maxLinkLength = 8192;

  int? _end(int start) {
    final closeBracket = _bracketEnds[start];
    if (closeBracket == null) return null;
    final limit = (start + _maxLinkLength).clamp(0, text.length);
    final open = closeBracket + 1;
    if (open >= limit || text[open] != '(' || _lastCloseParen <= open) {
      return null;
    }
    if (open + 1 < limit && text[open + 1] == '<' && _lastCloseAngle <= open) {
      return null;
    }
    final plainEnd = _parenEnds[open];
    final specialLimit = plainEnd != null && plainEnd < limit
        ? plainEnd
        : limit;
    // Ordinary destinations and unclosed mixed delimiter prefixes can use
    // the linear parenthesis index. Only angle/title grammar needs a bounded
    // scan; brackets without a matching label never reach this scan.
    if (_specialPrefix[specialLimit] == _specialPrefix[open + 1]) {
      return plainEnd != null && plainEnd < limit ? plainEnd + 1 : null;
    }
    var depth = 1;
    var angle = false;
    String? quote;
    for (var i = open + 1; i < limit; i++) {
      final character = text[i];
      if (character == '\\') {
        i++;
        continue;
      }
      if (quote != null) {
        if (character == quote) quote = null;
      } else if (angle) {
        if (character == '>') angle = false;
      } else if (character == '<') {
        angle = true;
      } else if ((character == '"' || character == "'") &&
          i > open + 1 &&
          text[i - 1].trim().isEmpty) {
        quote = character;
      } else if (character == '(') {
        depth++;
      } else if (character == ')' && --depth == 0) {
        return i + 1;
      }
    }
    return null;
  }

  bool _overlapsCode(int start, int end) {
    var low = 0;
    var high = protectedRanges.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      if (protectedRanges[middle].end <= start) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low < protectedRanges.length && protectedRanges[low].start < end;
  }

  bool _isImageStart(int start) =>
      start > 0 && text[start - 1] == '!' && !_escaped.contains(start - 1);

  /// Parses a complete bounded link at [start], or leaves it literal.
  MarkdownInlineLink? parse(int start) {
    if (start < 0 || start >= text.length || text[start] != '[') return null;
    final end = _end(start);
    if (end == null) return null;
    final closeBracket = _bracketEnds[start]!;
    // Inline code may be part of a label: its raw bytes are retained below.
    // A code span in the destination must never become a navigation target.
    if (_overlapsCode(closeBracket + 1, end)) return null;
    final nodes = markdown.Document(
      encodeHtml: false,
    ).parseInline(text.substring(start, end));
    if (nodes.length != 1 || nodes.single is! markdown.Element) return null;
    final link = nodes.single as markdown.Element;
    if (link.tag != 'a') return null;
    final url = link.attributes['href'] ?? '';
    if (link.textContent.isEmpty || url.isEmpty) return null;
    return MarkdownInlineLink(
      label: link.textContent,
      rawLabel: text.substring(start + 1, closeBracket),
      url: url,
      end: end,
      // markdown always HTML-escapes title attributes, even with encodeHtml
      // disabled. Undo just that output layer; titles are literal text.
      title: link.attributes['title']
          ?.replaceAll('&quot;', '"')
          .replaceAll('&lt;', '<')
          .replaceAll('&gt;', '>')
          .replaceAll('&amp;', '&'),
    );
  }
}

/// One-off parsing; reuse [MarkdownInlineLinkParser] when visiting many offsets.
MarkdownInlineLink? parseMarkdownInlineLink(String text, int start) =>
    MarkdownInlineLinkParser(text).parse(start);

/// Source ranges for inline link/image destinations and their title metadata.
/// Labels remain prose. Reuse the indexed delimiter grammar without decoding or
/// re-encoding destination bytes, including image and empty-label syntax.
List<MarkdownProtectedRange> findMarkdownLinkDestinationRanges(
  String source, {
  List<MarkdownProtectedRange> protectedRanges = const [],
}) {
  if (!source.contains('[')) return const [];
  final parser = MarkdownInlineLinkParser(
    source,
    protectedRanges: protectedRanges,
  );
  final ranges = <MarkdownProtectedRange>[];
  var rangeIndex = 0;
  for (var i = 0; i < source.length; i++) {
    while (rangeIndex < protectedRanges.length &&
        protectedRanges[rangeIndex].end <= i) {
      rangeIndex++;
    }
    if (rangeIndex < protectedRanges.length &&
        protectedRanges[rangeIndex].start <= i) {
      i = protectedRanges[rangeIndex].end - 1;
      continue;
    }
    if (source[i] == r'\') {
      i++;
      continue;
    }
    if (source[i] != '[') continue;
    final end = parser._end(i);
    if (end == null) continue;
    ranges.add((start: parser._bracketEnds[i]! + 1, end: end));
    i = end - 1;
  }
  return ranges;
}

/// Encodes destinations into the subset accepted by the rich renderer.
/// Titles are parsed as metadata rather than passed as part of a filename.
String normalizeMarkdownInlineLinks(
  String source, {
  List<MarkdownProtectedRange> protectedRanges = const [],
}) {
  if (!source.contains('[')) return source;
  final parser = MarkdownInlineLinkParser(
    source,
    protectedRanges: protectedRanges,
  );
  final result = StringBuffer();
  var cursor = 0;
  var i = 0;
  var rangeIndex = 0;
  while (i < source.length) {
    while (rangeIndex < protectedRanges.length &&
        protectedRanges[rangeIndex].end <= i) {
      rangeIndex++;
    }
    if (rangeIndex < protectedRanges.length &&
        protectedRanges[rangeIndex].start <= i) {
      i = protectedRanges[rangeIndex].end;
      continue;
    }
    if (source[i] == '\\') {
      i += 2;
      continue;
    }
    if (source[i] != '[') {
      i++;
      continue;
    }
    if (parser._isImageStart(i)) {
      i = parser._end(i) ?? ((parser._bracketEnds[i] ?? i) + 1);
      continue;
    }
    final link = parser.parse(i);
    if (link == null) {
      i++;
      continue;
    }
    final url = Uri.tryParse(link.url)?.toString();
    if (url == null) {
      i = link.end;
      continue;
    }
    result
      ..write(source.substring(cursor, i))
      ..write(
        '[${link.rawLabel}](${url.replaceAll('(', '%28').replaceAll(')', '%29')})',
      );
    cursor = link.end;
    i = link.end;
  }
  result.write(source.substring(cursor));
  return result.toString();
}
