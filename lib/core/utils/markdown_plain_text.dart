// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart' show StringCharacters;
import 'package:markdown/markdown.dart' as md;

import 'markdown_normalizer.dart' show replaceOutsideMarkdownCode;

/// Turns rendered Markdown into text suitable for a plain-text clipboard.
///
/// Images are omitted, so embedded data URLs never reach the clipboard.
String markdownToPlainText(String source, {bool omitUiFences = false}) =>
    _render(source, omitUiFences: omitUiFences, showDestination: _always).text;

/// [source] laid out as [markdownToPlainText] lays it out, in runs that keep
/// their inline formatting, for text that must still read as rendered.
///
/// A link shows only its label unless [showDestination] accepts its URL.
List<MarkdownTextRun> markdownToTextRuns(
  String source, {
  bool Function(String url)? showDestination,
}) => _render(
  source,
  omitUiFences: false,
  showDestination: showDestination ?? _never,
).runs;

/// What an inline Markdown fragment, such as a link label, reads as: its
/// emphasis marks dropped, character references decoded, code kept literal.
///
/// Nothing is HTML-escaped: the parser's default HTML output would turn a
/// label "Tide & Harbour" into "Tide &amp; Harbour".
String markdownInlineText(String source) {
  if (source.isEmpty) return '';
  return md.Document(encodeHtml: false)
      .parseInline(_undoDoubleEscape(source))
      .map((node) => node.textContent)
      .join();
}

/// The inline formatting a [MarkdownTextRun] kept from its Markdown.
final class MarkdownTextFormat {
  const MarkdownTextFormat._(this._flags);

  /// Text with no inline formatting.
  static const plain = MarkdownTextFormat._(0);

  /// Strong emphasis, a table header or a heading.
  static const bold = MarkdownTextFormat._(1);

  /// Emphasis.
  static const italic = MarkdownTextFormat._(2);

  /// Strikethrough.
  static const strikethrough = MarkdownTextFormat._(4);

  /// Inline code or a code block, shown literally.
  static const code = MarkdownTextFormat._(8);

  /// A link label.
  static const link = MarkdownTextFormat._(16);

  final int _flags;

  /// Whether every formatting of [other] is part of this one.
  bool has(MarkdownTextFormat other) => _flags & other._flags == other._flags;

  /// This formatting with [other] added.
  MarkdownTextFormat operator |(MarkdownTextFormat other) =>
      MarkdownTextFormat._(_flags | other._flags);

  @override
  bool operator ==(Object other) =>
      other is MarkdownTextFormat && other._flags == _flags;

  @override
  int get hashCode => _flags;
}

/// A stretch of [markdownToTextRuns] output that has one inline formatting.
final class MarkdownTextRun {
  /// A run of [text] shown with [format].
  const MarkdownTextRun(this.text, [this.format = MarkdownTextFormat.plain]);

  /// The text, never empty.
  final String text;

  /// How [text] was formatted in the Markdown.
  final MarkdownTextFormat format;
}

bool _always(String url) => true;
bool _never(String url) => false;

_Runs _render(
  String source, {
  required bool omitUiFences,
  required bool Function(String url) showDestination,
}) {
  if (source.isEmpty) return _Runs();
  final document = md.Document(
    extensionSet: md.ExtensionSet.gitHubFlavored,
    encodeHtml: false,
  );
  final nodes = document.parseLines(
    _undoDoubleEscape(source).replaceAll('\r\n', '\n').split('\n'),
  );
  return _Walker(
    showDestination,
    omitUiFences: omitUiFences,
  ).blocks(nodes, 0).collapseBlankLines().trim();
}

// Walk the parsed tree so nested, tilde, and unfinished fences obey the same
// Markdown rules as rendered answers. Their JSON is never useful in a preview.
// Parser-owned children can be immutable (task checkboxes use const []).
// Omit fences while reading instead of pruning the parser's tree in place.
bool _isUiFence(md.Element node) =>
    node.tag == 'pre' &&
    (node.children ?? const <md.Node>[]).any(
      (child) =>
          child is md.Element &&
          child.tag == 'code' &&
          child.attributes['class'] == 'language-ui',
    );

class _Walker {
  const _Walker(this.showDestination, {this.omitUiFences = false});

  final bool Function(String url) showDestination;
  final bool omitUiFences;

  _Runs blocks(List<md.Node> nodes, int depth) => _Runs.join(
    nodes.map((node) => block(node, depth)).where((text) => !text.isEmpty),
    '\n\n',
  );

  _Runs block(md.Node node, int depth) {
    if (node is md.Text) return _Runs.of(_htmlText(node.text)).trim();
    if (node is! md.Element) return _Runs();
    if (omitUiFences && _isUiFence(node)) return _Runs();
    switch (node.tag) {
      case 'hr':
      case 'img':
        return _Runs();
      case 'ul':
      case 'ol':
        final start = int.tryParse(node.attributes['start'] ?? '') ?? 1;
        var number = start;
        return _Runs.join(
          (node.children ?? const <md.Node>[])
              .map((child) {
                final marker = node.tag == 'ol' ? '${number++}. ' : '• ';
                return listItem(child, depth, marker);
              })
              .where((text) => !text.isEmpty),
          '\n',
        );
      case 'pre':
        final code = node.textContent;
        return _Runs.of(
          code.endsWith('\n') ? code.substring(0, code.length - 1) : code,
          MarkdownTextFormat.code,
        );
      case 'table':
        final rows = <_Runs>[];
        void visit(md.Node child) {
          if (child is! md.Element) return;
          if (child.tag == 'tr') {
            rows.add(
              _Runs.join(
                (child.children ?? const <md.Node>[]).map(
                  (cell) => cell is md.Element && cell.tag == 'th'
                      ? inline(cell).trim().formatted(MarkdownTextFormat.bold)
                      : inline(cell).trim(),
                ),
                ' | ',
              ),
            );
          } else {
            for (final next in child.children ?? const <md.Node>[]) {
              visit(next);
            }
          }
        }
        visit(node);
        return _Runs.join(rows, '\n');
      case 'blockquote':
        return blocks(node.children ?? const <md.Node>[], depth);
      default:
        final text = inlines(node.children).trim();
        return _headings.contains(node.tag)
            ? text.formatted(MarkdownTextFormat.bold)
            : text;
    }
  }

  _Runs listItem(md.Node node, int depth, String marker) {
    if (node is! md.Element || node.tag != 'li') return _Runs();
    final parts = <_Runs>[];
    final inline = <md.Node>[];
    final nested = <_Runs>[];

    void flushInline() {
      if (inline.isEmpty) return;
      parts.add(inlines(inline).trim());
      inline.clear();
    }

    for (final child in node.children ?? const <md.Node>[]) {
      if (child is md.Element && (child.tag == 'ul' || child.tag == 'ol')) {
        flushInline();
        nested.add(block(child, depth + 1));
      } else if (child is md.Element &&
          const {
            'p',
            'pre',
            'blockquote',
            ..._headings,
            'table',
          }.contains(child.tag)) {
        flushInline();
        parts.add(block(child, depth + 1));
      } else {
        inline.add(child);
      }
    }
    flushInline();
    final indent = '  ' * (depth + 1);
    final result = _Runs.of('${'  ' * depth}$marker');
    if (parts.isNotEmpty) result.add(parts.first);
    for (final part in parts.skip(1)) {
      result
        ..append('\n$indent')
        ..add(part.indented(indent));
    }
    if (nested.isEmpty) return result;
    return result
      ..append('\n')
      ..add(_Runs.join(nested, '\n'));
  }

  _Runs inlines(List<md.Node>? nodes) {
    final result = _Runs();
    var removedImage = false;
    for (final node in nodes ?? const <md.Node>[]) {
      if (node is md.Element && node.tag == 'img') {
        removedImage = true;
        continue;
      }
      final text = inline(node);
      result.add(
        removedImage && result.endsWithSpace && text.startsWithSpace
            ? text.withoutFirstCharacter()
            : text,
      );
      removedImage = false;
    }
    return result;
  }

  _Runs inline(md.Node node) {
    if (node is md.Text) return _Runs.of(_htmlText(node.text));
    if (node is! md.Element) return _Runs();
    if (omitUiFences && _isUiFence(node)) return _Runs();
    switch (node.tag) {
      case 'img':
        return _Runs();
      case 'br':
        return _Runs.of('\n');
      case 'code':
        return _Runs.of(node.textContent, MarkdownTextFormat.code);
      case 'input':
        if (node.attributes['type'] == 'checkbox') {
          return _Runs.of(node.attributes.containsKey('checked') ? '☑ ' : '☐ ');
        }
        return _Runs();
      case 'a':
        final href = node.attributes['href'] ?? '';
        final label = inlines(node.children);
        final destination = href.isNotEmpty && label.text != href;
        label.formatted(MarkdownTextFormat.link);
        return destination && showDestination(href)
            ? (label..append(' ($href)'))
            : label;
      case 'strong':
        return inlines(node.children).formatted(MarkdownTextFormat.bold);
      case 'em':
        return inlines(node.children).formatted(MarkdownTextFormat.italic);
      case 'del':
        return inlines(
          node.children,
        ).formatted(MarkdownTextFormat.strikethrough);
      default:
        return inlines(node.children);
    }
  }
}

const _headings = {'h1', 'h2', 'h3', 'h4', 'h5', 'h6'};

/// Text under construction, as runs that each keep one inline formatting.
///
/// Every edit the plain-text layout makes (trimming, indenting, collapsing
/// blank lines) works across run boundaries exactly as it would on the joined
/// string, so the joined [text] never depends on the formatting.
class _Runs {
  _Runs();

  _Runs.of(
    String text, [
    MarkdownTextFormat format = MarkdownTextFormat.plain,
  ]) {
    append(text, format);
  }

  final List<MarkdownTextRun> runs = [];

  String get text => runs.map((run) => run.text).join();

  bool get isEmpty => runs.isEmpty;

  bool get endsWithSpace => runs.isNotEmpty && runs.last.text.endsWith(' ');

  bool get startsWithSpace =>
      runs.isNotEmpty && runs.first.text.startsWith(' ');

  static _Runs join(Iterable<_Runs> parts, String separator) {
    final result = _Runs();
    var first = true;
    for (final part in parts) {
      if (!first) result.append(separator);
      result.add(part);
      first = false;
    }
    return result;
  }

  // Adjacent runs that look the same merge, so plain text stays one run.
  void append(
    String text, [
    MarkdownTextFormat format = MarkdownTextFormat.plain,
  ]) {
    if (text.isEmpty) return;
    if (runs.isNotEmpty && runs.last.format == format) {
      runs.last = MarkdownTextRun(runs.last.text + text, format);
    } else {
      runs.add(MarkdownTextRun(text, format));
    }
  }

  void add(_Runs other) {
    for (final run in other.runs) {
      append(run.text, run.format);
    }
  }

  /// These runs with [format] added to each.
  _Runs formatted(MarkdownTextFormat format) {
    final formatted = [
      for (final run in runs) MarkdownTextRun(run.text, run.format | format),
    ];
    runs.clear();
    for (final run in formatted) {
      append(run.text, run.format);
    }
    return this;
  }

  _Runs trim() {
    while (runs.isNotEmpty) {
      final text = runs.first.text.trimLeft();
      if (text.isNotEmpty) {
        runs.first = MarkdownTextRun(text, runs.first.format);
        break;
      }
      runs.removeAt(0);
    }
    while (runs.isNotEmpty) {
      final text = runs.last.text.trimRight();
      if (text.isNotEmpty) {
        runs.last = MarkdownTextRun(text, runs.last.format);
        break;
      }
      runs.removeLast();
    }
    return this;
  }

  _Runs withoutFirstCharacter() {
    final first = runs.first.text.substring(1);
    if (first.isEmpty) {
      runs.removeAt(0);
    } else {
      runs.first = MarkdownTextRun(first, runs.first.format);
    }
    return this;
  }

  /// Every line after the first starts with [indent].
  _Runs indented(String indent) {
    for (var i = 0; i < runs.length; i++) {
      runs[i] = MarkdownTextRun(
        runs[i].text.replaceAll('\n', '\n$indent'),
        runs[i].format,
      );
    }
    return this;
  }

  /// Three or more line breaks in a row become two, across runs too.
  _Runs collapseBlankLines() {
    var breaks = 0;
    for (var i = 0; i < runs.length; i++) {
      final text = runs[i].text;
      final kept = StringBuffer();
      for (var unit = 0; unit < text.length; unit++) {
        breaks = text.codeUnitAt(unit) == 0x0a ? breaks + 1 : 0;
        if (breaks <= 2) kept.write(text[unit]);
      }
      if (kept.length != text.length) {
        runs[i] = MarkdownTextRun(kept.toString(), runs[i].format);
      }
    }
    final kept = runs.where((run) => run.text.isNotEmpty).toList();
    runs.clear();
    for (final run in kept) {
      append(run.text, run.format);
    }
    return this;
  }
}

String _htmlText(String value) => value
    .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
    .replaceAll(
      RegExp(
        r'''</?(?:a|b|i|u|s|em|strong|del|ins|sub|sup|small|mark|kbd|span|div|p|details|summary|img|hr)(?:\s+open|\s+[A-Za-z-]+=(?:"[^"]*"|'[^']*'))*\s*/?>''',
        caseSensitive: false,
      ),
      '',
    )
    .replaceAll(RegExp(r'[ \t]{2,}'), ' ');

/// Plain, bounded list text. Count visible characters, not UTF-16 code units.
String? markdownPreviewText(String content) {
  final text = markdownToPlainText(
    content,
    omitUiFences: true,
  ).replaceAll(RegExp(r'\s+'), ' ').trim();
  if (text.isEmpty) return null;
  final characters = text.characters;
  return characters.length > 80 ? '${characters.take(80)}…' : text;
}

/// An HTML character reference such as `&amp;`, a decimal apostrophe
/// reference or `&#x27;`.
///
/// Models copy page titles that were HTML-escaped one time too many
/// (`Tide &amp;amp; Harbour`). A second layer is read only where it wraps an
/// escape HTML itself produces, so `&amp;lt;` stays the `&lt;` it may mean.
final RegExp htmlCharacterReference = RegExp(
  '&(?:amp;(?=$_htmlEscape;))?'
  r'(#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[A-Za-z][A-Za-z0-9]{1,31});',
);

const _htmlEscape = r'(?:amp|quot|apos|#0*39|#[xX]0*27)';
final _doubleEscape = RegExp('&amp;($_htmlEscape);');

/// [text] with its character references decoded, for text shown as it is.
///
/// Names HTML does not define stay literal, and so do references to control
/// characters, which would only corrupt the line.
String decodeHtmlEntities(String text) {
  if (!text.contains('&')) return text;
  return text.replaceAllMapped(
    htmlCharacterReference,
    (match) => _decodeReference('&${match[1]};') ?? match[0]!,
  );
}

/// Whether [markdown] has a character reference outside code that decodes.
bool hasHtmlCharacterReference(String markdown) {
  if (!markdown.contains('&')) return false;
  var found = false;
  replaceOutsideMarkdownCode(markdown, htmlCharacterReference, (match) {
    found = found || decodeHtmlEntities(match[0]!) != match[0];
    return match[0]!;
  });
  return found;
}

// The parser decodes one layer of references, so a title escaped twice would
// keep its second layer (`&amp;amp;` → `&amp;`); that layer goes first.
String _undoDoubleEscape(String source) => source.contains('&amp;')
    ? replaceOutsideMarkdownCode(
        source,
        _doubleEscape,
        (match) => '&${match[1]};',
      )
    : source;

final _decodedReferences = <String, String?>{};

String? _decodeReference(String reference) {
  if (_decodedReferences.containsKey(reference)) {
    return _decodedReferences[reference];
  }
  // The Markdown parser already carries the whole HTML entity table.
  final nodes = md.Document(encodeHtml: false).parseInline(reference);
  final text = nodes.length == 1 && nodes.single is md.Text
      ? (nodes.single as md.Text).text
      : null;
  final decoded =
      text == null || text == reference || text.runes.any(_isControl)
      ? null
      : text;
  if (_decodedReferences.length >= 512) _decodedReferences.clear();
  return _decodedReferences[reference] = decoded;
}

bool _isControl(int rune) => rune < 0x20 || (rune >= 0x7f && rune < 0xa0);
