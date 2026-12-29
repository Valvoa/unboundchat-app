// SPDX-License-Identifier: MIT
/// Pre-normalizer that rewrites model-authored Markdown into the subset the
/// app's two renderers actually support.
///
/// Both render paths (the inline-only lightweight renderer and `GptMarkdown`)
/// disagree about, or simply do not implement, three constructs that models
/// emit constantly: `__bold__`/`_italic_`, GitHub tables without outer pipes,
/// and nested lists. Normalizing once, before routing, makes the two paths
/// agree and makes the constructs render.
/// Display math (`$$…$$` or `\[…\]`) is isolated on its own lines and routed
/// to the full renderer; the lightweight renderer only handles inline markup.
///
/// Every function here is pure, idempotent, linear in the length of the input,
/// and stable on prefixes — it runs on partial text on every streaming frame.
/// When a construct is ambiguous or incomplete the text is left untouched.
library;

import 'markdown_inline_link.dart';

/// A half-open `[start, end)` range of [String] indices that holds code.
///
/// Code is anything inside a fenced block (``` or ~~~, any info string, an
/// unclosed fence runs to the end of the input) or an inline code span.
class MarkdownCodeRange {
  const MarkdownCodeRange(this.start, this.end);

  final int start;
  final int end;

  bool contains(int index) => index >= start && index < end;
}

/// Non-breaking space. Used to convey list nesting depth.
const String _nbsp = ' ';

/// Non-breaking spaces added per nesting level.
const int _nbspPerLevel = 4;

/// Deeper nesting than this renders at the same indent — a runaway indent on a
/// narrow bubble is worse than a collapsed one.
const int _maxListDepth = 6;

const int _underscoreUnit = 0x5f;
const int _backtickUnit = 0x60;

/// Rewrites [source] into the Markdown subset the renderers support.
///
/// Returns [source] unchanged when nothing needs rewriting.
String normalizeMarkdownForRendering(String source) {
  if (source.isEmpty) return source;

  final scan = _scan(source);
  final lines = scan.lines;
  final protected = _proseProtectedRanges(source, scan.ranges);
  var protectedIndex = 0;
  var lineOffset = 0;
  final tableRows = _markTableRows(lines, scan.fencedLine);
  final listColumns = <int>[];
  final buffer = StringBuffer();

  for (var i = 0; i < lines.length; i++) {
    if (i > 0) buffer.write('\n');
    final line = lines[i];
    final lineStart = lineOffset;
    lineOffset += line.length + 1;
    while (protectedIndex < protected.length &&
        protected[protectedIndex].end <= lineStart) {
      protectedIndex++;
    }
    final lineRanges = <MarkdownCodeRange>[];
    for (
      var r = protectedIndex;
      r < protected.length && protected[r].start < lineStart + line.length;
      r++
    ) {
      lineRanges.add(
        MarkdownCodeRange(
          (protected[r].start - lineStart).clamp(0, line.length),
          (protected[r].end - lineStart).clamp(0, line.length),
        ),
      );
    }
    if (scan.fencedLine[i]) {
      buffer.write(line);
      continue;
    }
    var normalized = _convertEmphasis(line, lineRanges);
    if (RegExp(r'^\s*(?:\*{3,}|_{3,})\s*$').hasMatch(normalized)) {
      normalized = '---';
    } else if (RegExp(r'^\s*\+ ').hasMatch(normalized)) {
      normalized = normalized.replaceFirst('+ ', '- ');
    }
    if (tableRows[i]) {
      normalized = _withOuterPipes(normalized);
    } else {
      normalized = _indentNestedListItem(normalized, listColumns);
    }
    buffer.write(normalized);
  }

  final prose = buffer.toString();
  final links = normalizeMarkdownInlineLinks(
    prose,
    protectedRanges: [
      for (final range in findMarkdownCodeRanges(prose))
        (start: range.start, end: range.end),
    ],
  );
  // Compute row bounds once: code spans can split a long row into thousands
  // of fragments, which must not each rescan the entire source line.
  final rows = <({int start, int end})>[];
  var offset = 0;
  for (final line in links.split('\n')) {
    if (line.trimLeft().startsWith('|') || _isSeparatorRow(line)) {
      rows.add((start: offset, end: offset + line.length));
    }
    offset += line.length + 1;
  }
  var rowIndex = 0;
  return _mapOutsideMarkdownCode(links, (source, start, end) {
    while (rowIndex < rows.length && rows[rowIndex].end <= start) {
      rowIndex++;
    }
    return _normalizeMathAtTableBoundaries(source, start, end, rows, rowIndex);
  }, ranges: _proseProtectedRanges(links, findMarkdownCodeRanges(links)));
}

// Merge destination and code ranges so prose rules cannot rewrite navigation
// targets or split overlapping protected spans twice.
List<MarkdownCodeRange> _proseProtectedRanges(
  String source,
  List<MarkdownCodeRange> code,
) {
  final destinations = findMarkdownLinkDestinationRanges(
    source,
    protectedRanges: [for (final r in code) (start: r.start, end: r.end)],
  );
  final merged = <MarkdownCodeRange>[];
  var c = 0;
  var d = 0;
  while (c < code.length || d < destinations.length) {
    final MarkdownCodeRange next;
    if (d == destinations.length ||
        (c < code.length && code[c].start <= destinations[d].start)) {
      next = code[c++];
    } else {
      final range = destinations[d++];
      next = MarkdownCodeRange(range.start, range.end);
    }
    if (merged.isNotEmpty && next.start <= merged.last.end) {
      final previous = merged.removeLast();
      merged.add(
        MarkdownCodeRange(
          previous.start,
          next.end > previous.end ? next.end : previous.end,
        ),
      );
    } else {
      merged.add(next);
    }
  }
  return merged;
}

final _mathDelimiter = RegExp(r'(?<!\\)\$\$|(?<!\\)\\\[|(?<!\\)\\\]');
final _standaloneDollarDisplay = RegExp(
  r'^[ \t]*\$\$[ \t]*\r?$',
  multiLine: true,
);
// A final dollar in the body must be escaped, so $x$$ stays literal.
// Digit-led amounts are currency even when another dollar follows them.
final _inlineMath = RegExp(
  r'(?<![\\$])\$(?![\d\s$|\-])'
  r'([^$\r\n]*?(?:[^$\s]|\\\$))(?<!\\)\$(?![\d$])',
);

/// Table rows partition prose, and each cell is its own math scope.
String _normalizeMathAtTableBoundaries(
  String source,
  int start,
  int end,
  List<({int start, int end})> rows,
  int rowIndex,
) {
  final buffer = StringBuffer();
  var cursor = start;
  for (var row = rowIndex; row < rows.length && rows[row].start < end; row++) {
    final rowStart = rows[row].start < start ? start : rows[row].start;
    final rowEnd = rows[row].end > end ? end : rows[row].end;
    buffer.write(_normalizeMath(source, cursor, rowStart));
    var cellStart = rowStart;
    for (var i = rowStart; i <= rowEnd; i++) {
      if (i != rowEnd && source[i] != '|') continue;
      buffer.write(_normalizeMath(source, cellStart, i, tableCell: true));
      if (i != rowEnd) buffer.write('|');
      cellStart = i + 1;
    }
    cursor = rowEnd;
  }
  buffer.write(_normalizeMath(source, cursor, end));
  return buffer.toString();
}

/// Pairs display delimiters in one pass, before the inline rule can see them.
/// An unfinished display keeps its entire suffix literal during streaming.
String _normalizeMath(
  String source,
  int start,
  int end, {
  bool tableCell = false,
}) {
  final text = source.substring(start, end);
  final standaloneDollars = {
    for (final match in _standaloneDollarDisplay.allMatches(text))
      text.indexOf(r'$$', match.start),
  };
  final buffer = StringBuffer();
  Match? opening;
  var cursor = 0;
  var atLineStart = start == 0 || source[start - 1] == '\n';

  void write(String text) {
    if (text.isEmpty) return;
    buffer.write(text);
    atLineStart = text.endsWith('\n');
  }

  void writeInline(String text) => write(
    text.replaceAllMapped(_inlineMath, (match) => r'\(' + match[1]! + r'\)'),
  );

  for (final delimiter in _mathDelimiter.allMatches(text)) {
    if (opening == null) {
      if (delimiter[0] == r'\]') continue;
      if (delimiter[0] == r'$$') {
        // A tier is a dollar run, not the start of an equation. Line-only
        // pairs in prose remain valid multiline display delimiters.
        final before = delimiter.start > 0 ? text[delimiter.start - 1] : '';
        final after = delimiter.end < text.length ? text[delimiter.end] : '';
        if ((before == r'$' && cursor != delimiter.start) ||
            after == r'$' ||
            after == '|' ||
            after == '-') {
          continue;
        }
        if (after.isEmpty || RegExp(r'\s').hasMatch(after)) {
          if (tableCell || !standaloneDollars.contains(delimiter.start)) {
            continue;
          }
        }
      }
      opening = delimiter;
      continue;
    }
    final closing = opening[0] == r'$$' ? r'$$' : r'\]';
    if (delimiter[0] != closing || delimiter.start == opening.end) continue;

    writeInline(text.substring(cursor, opening.start));
    // The block matcher accepts brackets mid-paragraph, but its WidgetSpan
    // still shares that line. Newlines give display math its own row.
    if (!tableCell && !atLineStart) write('\n');
    write(r'\[');
    write(text.substring(opening.end, delimiter.start));
    write(r'\]');
    final after = start + delimiter.end;
    if (!tableCell &&
        after < source.length &&
        source[after] != '\n' &&
        source[after] != '\r') {
      write('\n');
    }
    cursor = delimiter.end;
    opening = null;
  }

  if (opening != null) {
    writeInline(text.substring(cursor, opening.start));
    write(text.substring(opening.start));
  } else {
    writeInline(text.substring(cursor));
  }
  return buffer.toString();
}

/// The code ranges of [source], in ascending order and never overlapping.
///
/// This is the single code scanner: the normalizer and the bare-URL linkifier
/// both go through it, so they can never disagree about what is code.
List<MarkdownCodeRange> findMarkdownCodeRanges(String source) =>
    _scan(source).ranges;

/// Applies [replace] to every [pattern] match of [source] that lies outside
/// fenced blocks and inline code spans.
String replaceOutsideMarkdownCode(
  String source,
  Pattern pattern,
  String Function(Match match) replace,
) => _mapOutsideMarkdownCode(
  source,
  (text, start, end) =>
      text.substring(start, end).replaceAllMapped(pattern, replace),
);

String _mapOutsideMarkdownCode(
  String source,
  String Function(String text, int start, int end) replace, {
  List<MarkdownCodeRange>? ranges,
}) {
  if (source.isEmpty) return source;
  ranges ??= findMarkdownCodeRanges(source);
  if (ranges.isEmpty) return replace(source, 0, source.length);

  final buffer = StringBuffer();
  var cursor = 0;
  for (final range in ranges) {
    if (range.start > cursor) {
      buffer.write(replace(source, cursor, range.start));
    }
    buffer.write(source.substring(range.start, range.end));
    cursor = range.end;
  }
  if (cursor < source.length) {
    buffer.write(replace(source, cursor, source.length));
  }
  return buffer.toString();
}

// ---------------------------------------------------------------------------
// Code scanning
// ---------------------------------------------------------------------------

class _Scan {
  _Scan({
    required this.lines,
    required this.fencedLine,
    required this.inlineCode,
    required this.ranges,
  });

  final List<String> lines;

  /// Whether the line belongs to a fenced block (fence delimiters included).
  final List<bool> fencedLine;

  /// Inline code spans per line, in line-relative coordinates.
  final List<List<MarkdownCodeRange>> inlineCode;

  /// All code ranges in source coordinates, ascending.
  final List<MarkdownCodeRange> ranges;
}

class _Fence {
  const _Fence(this.marker, this.length, this.hasInfo);

  final int marker;
  final int length;
  final bool hasInfo;
}

_Scan _scan(String source) {
  final lines = source.split('\n');
  final fencedLine = List<bool>.filled(lines.length, false);
  final inlineCode = <List<MarkdownCodeRange>>[];
  final ranges = <MarkdownCodeRange>[];

  var offset = 0;
  int? openMarker;
  var openLength = 0;

  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    final fence = _fenceAt(line);
    if (openMarker == null) {
      if (fence != null) {
        openMarker = fence.marker;
        openLength = fence.length;
        fencedLine[i] = true;
        inlineCode.add(const <MarkdownCodeRange>[]);
        ranges.add(MarkdownCodeRange(offset, offset + line.length));
      } else {
        final spans = _inlineCodeSpans(line);
        inlineCode.add(spans);
        for (final span in spans) {
          ranges.add(MarkdownCodeRange(offset + span.start, offset + span.end));
        }
      }
    } else {
      fencedLine[i] = true;
      inlineCode.add(const <MarkdownCodeRange>[]);
      ranges.add(MarkdownCodeRange(offset, offset + line.length));
      if (fence != null &&
          fence.marker == openMarker &&
          fence.length >= openLength &&
          !fence.hasInfo) {
        openMarker = null;
      }
    }
    offset += line.length + 1;
  }

  return _Scan(
    lines: lines,
    fencedLine: fencedLine,
    inlineCode: inlineCode,
    ranges: ranges,
  );
}

/// Whether a block fence uses the same grammar as code protection.
bool hasMarkdownFence(String source) =>
    source.split('\n').any((line) => _fenceAt(line) != null);

/// The fence delimiter opening or closing at the start of [line], if any.
_Fence? _fenceAt(String line) {
  var i = 0;
  // CommonMark allows a fence to be indented by up to three spaces.
  while (i < line.length && i < 3 && line.codeUnitAt(i) == 0x20) {
    i++;
  }
  if (i >= line.length) return null;
  final marker = line.codeUnitAt(i);
  if (marker != _backtickUnit && marker != 0x7e) return null;
  var end = i;
  while (end < line.length && line.codeUnitAt(end) == marker) {
    end++;
  }
  if (end - i < 3) return null;
  final info = line.substring(end).trim();
  // A backtick info string may not contain a backtick.
  if (marker == _backtickUnit && info.contains('`')) return null;
  return _Fence(marker, end - i, info.isNotEmpty);
}

/// Inline code spans of [line], in line-relative coordinates.
///
/// A run of N backticks opens a span that the next run of exactly N backticks
/// closes. An unmatched run is literal text, as CommonMark requires.
List<MarkdownCodeRange> _inlineCodeSpans(String line) {
  if (!line.contains('`')) return const <MarkdownCodeRange>[];

  final runStart = <int>[];
  final runLength = <int>[];
  var i = 0;
  while (i < line.length) {
    if (line.codeUnitAt(i) != _backtickUnit) {
      i++;
      continue;
    }
    var end = i;
    while (end < line.length && line.codeUnitAt(end) == _backtickUnit) {
      end++;
    }
    runStart.add(i);
    runLength.add(end - i);
    i = end;
  }
  if (runStart.length < 2) return const <MarkdownCodeRange>[];

  final nextSame = _nextRunOfSameLength(runLength);
  final spans = <MarkdownCodeRange>[];
  var k = 0;
  while (k < runStart.length) {
    final close = nextSame[k];
    if (close < 0) {
      k++;
      continue;
    }
    spans.add(
      MarkdownCodeRange(runStart[k], runStart[close] + runLength[close]),
    );
    k = close + 1;
  }
  return spans;
}

/// For every run index, the index of the next run with the same length.
///
/// Precomputed right-to-left so span matching stays linear even on a 100 KB
/// line built entirely out of delimiter runs.
List<int> _nextRunOfSameLength(List<int> runLength) {
  final next = List<int>.filled(runLength.length, -1);
  final lastSeen = <int, int>{};
  for (var k = runLength.length - 1; k >= 0; k--) {
    next[k] = lastSeen[runLength[k]] ?? -1;
    lastSeen[runLength[k]] = k;
  }
  return next;
}

// ---------------------------------------------------------------------------
// Emphasis: __bold__ -> **bold**, _italic_ -> *italic*
// ---------------------------------------------------------------------------

String _convertEmphasis(String line, List<MarkdownCodeRange> protectedRanges) {
  if (!line.contains('_')) return line;

  final runStart = <int>[];
  final runLength = <int>[];
  var rangeIndex = 0;
  var i = 0;
  while (i < line.length) {
    if (line.codeUnitAt(i) != _underscoreUnit) {
      i++;
      continue;
    }
    var end = i;
    while (end < line.length && line.codeUnitAt(end) == _underscoreUnit) {
      end++;
    }
    while (rangeIndex < protectedRanges.length &&
        protectedRanges[rangeIndex].end <= i) {
      rangeIndex++;
    }
    final inCode =
        rangeIndex < protectedRanges.length &&
        protectedRanges[rangeIndex].contains(i);
    if (!inCode) {
      runStart.add(i);
      runLength.add(end - i);
    }
    i = end;
  }
  if (runStart.length < 2) return line;

  final nextSame = _nextRunOfSameLength(runLength);
  final converted = <int>[];
  var k = 0;
  while (k < runStart.length) {
    if (!_opensEmphasis(line, runStart[k], runLength[k])) {
      k++;
      continue;
    }
    final close = nextSame[k];
    if (close < 0 ||
        runStart[close] <= runStart[k] + runLength[k] ||
        !_closesEmphasis(line, runStart[close])) {
      k++;
      continue;
    }
    converted
      ..add(k)
      ..add(close);
    k = close + 1;
  }
  if (converted.isEmpty) return line;

  final buffer = StringBuffer();
  var cursor = 0;
  for (final index in converted) {
    buffer
      ..write(line.substring(cursor, runStart[index]))
      ..write('*' * runLength[index]);
    cursor = runStart[index] + runLength[index];
  }
  buffer.write(line.substring(cursor));
  return buffer.toString();
}

/// Whether the underscore run at [start] can open emphasis.
///
/// Deliberately stricter than CommonMark: the run must sit at a word boundary
/// that an identifier, a path or a URL can never produce, so `snake_case`,
/// `2_000` and `https://x/y_z_` stay literal.
bool _opensEmphasis(String line, int start, int length) {
  if (start > 0 && !_isOpeningBoundary(line.codeUnitAt(start - 1))) {
    return false;
  }
  final after = start + length;
  if (after >= line.length) return false;
  return !_isSpaceUnit(line.codeUnitAt(after));
}

/// Whether the underscore run at [start] can close emphasis.
bool _closesEmphasis(String line, int start) {
  if (start == 0) return false;
  if (_isSpaceUnit(line.codeUnitAt(start - 1))) return false;
  var i = start;
  while (i < line.length && line.codeUnitAt(i) == _underscoreUnit) {
    i++;
  }
  // Trailing sentence punctuation is fine, but only when the word really ends
  // there — otherwise `__init__.py` would turn into bold "init".
  while (i < line.length && _isClosingPunctuation(line.codeUnitAt(i))) {
    i++;
  }
  if (i >= line.length) return true;
  return _isSpaceUnit(line.codeUnitAt(i));
}

bool _isOpeningBoundary(int unit) =>
    _isSpaceUnit(unit) ||
    unit == 0x28 || // (
    unit == 0x5b || // [
    unit == 0x7b || // {
    unit == 0x22 || // "
    unit == 0x27 || // '
    unit == 0x201c || // “
    unit == 0x2018; // ‘

bool _isClosingPunctuation(int unit) =>
    unit == 0x2e || // .
    unit == 0x2c || // ,
    unit == 0x3b || // ;
    unit == 0x3a || // :
    unit == 0x21 || // !
    unit == 0x3f || // ?
    unit == 0x29 || // )
    unit == 0x5d || // ]
    unit == 0x7d || // }
    unit == 0x22 || // "
    unit == 0x27 || // '
    unit == 0x201d || // ”
    unit == 0x2019 || // ’
    unit == 0x2026; // …

bool _isSpaceUnit(int unit) =>
    unit == 0x20 ||
    unit == 0x09 ||
    unit == 0x0a ||
    unit == 0x0d ||
    unit == 0x0b ||
    unit == 0x0c ||
    unit == 0xa0;

// ---------------------------------------------------------------------------
// Tables: add the outer pipes GptMarkdown's table matcher requires
// ---------------------------------------------------------------------------

final RegExp _separatorCell = RegExp(r'^:?-+:?$');

List<bool> _markTableRows(List<String> lines, List<bool> fencedLine) {
  final marks = List<bool>.filled(lines.length, false);
  for (var i = 0; i + 1 < lines.length; i++) {
    if (fencedLine[i] || fencedLine[i + 1]) continue;
    final header = lines[i];
    if (!header.contains('|') || header.trim().isEmpty) continue;
    if (!_isSeparatorRow(lines[i + 1])) continue;
    if (_cellCount(header) != _cellCount(lines[i + 1])) continue;

    var end = i + 1;
    while (end + 1 < lines.length &&
        !fencedLine[end + 1] &&
        lines[end + 1].contains('|') &&
        lines[end + 1].trim().isNotEmpty) {
      end++;
    }

    var alreadyValid = true;
    for (var j = i; j <= end; j++) {
      final trimmed = lines[j].trim();
      if (trimmed.length < 2 ||
          !trimmed.startsWith('|') ||
          !trimmed.endsWith('|')) {
        alreadyValid = false;
        break;
      }
    }
    if (!alreadyValid) {
      for (var j = i; j <= end; j++) {
        marks[j] = true;
      }
    }
    i = end;
  }
  return marks;
}

/// Whether [line] is a table separator row.
///
/// A bare `---` horizontal rule is never one: a separator must carry at least
/// one pipe, which a rule between two paragraphs cannot.
bool _isSeparatorRow(String line) {
  if (!line.contains('|')) return false;
  var body = line.trim();
  if (body.startsWith('|')) body = body.substring(1);
  if (body.endsWith('|')) body = body.substring(0, body.length - 1);
  final cells = body.split('|');
  if (cells.isEmpty) return false;
  for (final cell in cells) {
    if (!_separatorCell.hasMatch(cell.trim())) return false;
  }
  return true;
}

int _cellCount(String line) {
  var body = line.trim();
  if (body.startsWith('|')) body = body.substring(1);
  if (body.endsWith('|')) body = body.substring(0, body.length - 1);
  return body.split('|').length;
}

String _withOuterPipes(String line) {
  final start = _firstNonSpace(line);
  final end = _lastNonSpaceEnd(line);
  if (start >= end) return line;
  final core = line.substring(start, end);
  final prefix = core.startsWith('|') ? '' : '|';
  final suffix = core.endsWith('|') ? '' : '|';
  if (prefix.isEmpty && suffix.isEmpty) return line;
  return '${line.substring(0, start)}$prefix$core$suffix${line.substring(end)}';
}

// ---------------------------------------------------------------------------
// Nested lists: convey depth with a non-breaking indent
// ---------------------------------------------------------------------------

/// Replaces the leading indentation of a nested list item with non-breaking
/// spaces, keeping the marker.
///
/// GptMarkdown caps the indent it derives from leading spaces at four logical
/// pixels, so levels 2, 3 and 4 all land on the same column. Non-breaking
/// spaces survive into the rendered paragraph and give one visible step per
/// level. [columns] carries the indentation columns of the open list levels.
String _indentNestedListItem(String line, List<int> columns) {
  if (line.startsWith(_nbsp)) return line; // Already normalized.

  final contentStart = _firstNonSpace(line);
  if (contentStart >= line.length || _isBlank(line, contentStart)) {
    return line; // Blank line: the open list levels survive it.
  }

  final markerLength = _listMarkerLength(line, contentStart);
  if (markerLength == 0) {
    if (contentStart == 0) columns.clear();
    return line;
  }

  final width = _indentWidth(line, contentStart);
  while (columns.isNotEmpty && width < columns.last) {
    columns.removeLast();
  }
  if (columns.isEmpty || width > columns.last) {
    columns.add(width);
  }
  final depth = columns.length - 1;
  if (depth < 1) return line;

  final levels = depth > _maxListDepth ? _maxListDepth : depth;
  final indent = _nbsp * (_nbspPerLevel * levels);
  final unit = line.codeUnitAt(contentStart);
  if (unit == 0x2d || unit == 0x2a || unit == 0x2b) {
    // The NBSP prefix takes the line out of GptMarkdown's list component, so
    // its styled bullet dot is gone; a literal `-` reads as prose. A real
    // bullet glyph keeps nested items looking like a list (and cannot be
    // mistaken for emphasis the way a leading `*` can).
    final bullet = levels == 1 ? '\u2022' : '\u25e6';
    return '$indent$bullet${line.substring(contentStart + 1)}';
  }
  return '$indent${line.substring(contentStart)}';
}

/// Length of the list marker (including its trailing space) at [start], or 0.
int _listMarkerLength(String line, int start) {
  var i = start;
  final unit = line.codeUnitAt(i);
  if (unit == 0x2d || unit == 0x2a || unit == 0x2b) {
    i++;
  } else if (unit >= 0x30 && unit <= 0x39) {
    var digits = 0;
    while (i < line.length &&
        digits < 9 &&
        line.codeUnitAt(i) >= 0x30 &&
        line.codeUnitAt(i) <= 0x39) {
      i++;
      digits++;
    }
    if (i >= line.length) return 0;
    final delimiter = line.codeUnitAt(i);
    if (delimiter != 0x2e && delimiter != 0x29) return 0;
    i++;
  } else {
    return 0;
  }
  if (i >= line.length || line.codeUnitAt(i) != 0x20) return 0;
  i++;
  // An item with no content yet is still being typed; leaving it alone keeps
  // the streaming output from flickering.
  if (_firstNonSpace(line, i) >= line.length) return 0;
  return i - start;
}

int _indentWidth(String line, int contentStart) {
  var width = 0;
  for (var i = 0; i < contentStart; i++) {
    width += line.codeUnitAt(i) == 0x09 ? 4 : 1;
  }
  return width;
}

int _firstNonSpace(String line, [int from = 0]) {
  var i = from;
  while (i < line.length &&
      (line.codeUnitAt(i) == 0x20 || line.codeUnitAt(i) == 0x09)) {
    i++;
  }
  return i;
}

bool _isBlank(String line, int from) {
  for (var i = from; i < line.length; i++) {
    if (!_isSpaceUnit(line.codeUnitAt(i))) return false;
  }
  return true;
}

int _lastNonSpaceEnd(String line) {
  var i = line.length;
  while (i > 0 && _isSpaceUnit(line.codeUnitAt(i - 1))) {
    i--;
  }
  return i;
}
