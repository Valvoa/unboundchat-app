// SPDX-License-Identifier: MIT
import '../../../../../core/utils/markdown_normalizer.dart';

/// Rewrites source-list syntax the rich renderer cannot show.
///
/// Runs before bare URLs become links. Footnote markers become the numbered
/// citation badges (`[^2]` → `[2]`), definition lines lose the colon the
/// renderer cannot place (`[2]: url` → `[2] url`), and autolinks lose the
/// angle brackets it would print around the link (`<url>` → `url`).
String prepareSourceMarkdown(String content) {
  var result = _rewriteProseLines(
    content,
    (line) => line.replaceFirstMapped(
      _definitionMarker,
      (match) => '${match[1]}[${match[2]}] ',
    ),
  );
  result = replaceOutsideMarkdownCode(
    result,
    RegExp(r'\[\^(\d{1,3})\]'),
    (match) => '[${match[1]}]',
  );
  return replaceOutsideMarkdownCode(
    result,
    RegExp(r'<(https?://[^\s<>]+)>', caseSensitive: false),
    (match) => match[1]!,
  );
}

/// Pre-process markdown to clean up malformed syntax from web search responses.
/// This handles cases where the AI model returns broken markdown links/images.
String cleanBrokenMarkdownLinks(String content) {
  var result = content;

  // Images go first, or the link cleanup below would leave a stray !alt.
  result = replaceOutsideMarkdownCode(
    result,
    RegExp(r'!\[([^\]]*)\]\(\s*\)'),
    (match) => '',
  );

  // Remove links with empty URLs: [text]() → text
  result = replaceOutsideMarkdownCode(
    result,
    RegExp(r'\[([^\]]+)\]\(\s*\)'),
    (match) => match.group(1) ?? '',
  );

  // A link with no visible label would render as nothing at all, so it is
  // named by where it goes: [](https://www.example.com/a) → [example.com](…).
  result = replaceOutsideMarkdownCode(
    result,
    RegExp(r'(?<!!)\[[\s*_~]*\]\(\s*<?([^\s<>()]+)>?\s*\)'),
    (match) => '[${_linkName(match[1]!)}](${match[1]})',
  );

  // Clean up double asterisks around broken links that create empty bold text
  result = replaceOutsideMarkdownCode(
    result,
    RegExp(r'\*\*\s*\*\*'),
    (_) => '',
  );

  // Remove any remaining empty markdown constructs
  result = replaceOutsideMarkdownCode(
    result,
    RegExp(r'\[\s*\]\(\s*\)'),
    (_) => '',
  );

  // A list item left with nothing to say would render as a bare bullet.
  return _rewriteProseLines(
    result,
    (line) => _emptyListItem.hasMatch(line) ? null : line,
  );
}

final _definitionMarker = RegExp(r'^([ \t]{0,3})\[\^?(\d{1,3})\]:[ \t]*');
final _emptyListItem = RegExp(r'^[ \t ]*(?:[-*+]|\d{1,9}[.)])[ \t]*$');

/// Applies [rewrite] to every line that does not start inside code; a null
/// result drops the line.
String _rewriteProseLines(String source, String? Function(String) rewrite) {
  final code = findMarkdownCodeRanges(source);
  final lines = <String>[];
  var offset = 0;
  var range = 0;
  for (final line in source.split('\n')) {
    final start = offset;
    offset += line.length + 1;
    while (range < code.length && code[range].end <= start) {
      range++;
    }
    if (range < code.length && code[range].contains(start)) {
      lines.add(line);
      continue;
    }
    final rewritten = rewrite(line);
    if (rewritten != null) lines.add(rewritten);
  }
  return lines.join('\n');
}

String _linkName(String url) {
  final host = Uri.tryParse(url)?.host ?? '';
  if (host.isEmpty) return url;
  return host.startsWith('www.') ? host.substring(4) : host;
}
