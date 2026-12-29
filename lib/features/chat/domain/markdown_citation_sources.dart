// SPDX-License-Identifier: MIT
import '../../../core/utils/markdown_inline_link.dart';
import '../../../core/utils/markdown_normalizer.dart';

/// The links a message lists, in the order its Links section numbers them:
/// Markdown link destinations first, then bare URLs, excluding code examples.
List<String> messageLinkUrls(String text) => _linkUrls(_blankCode(text));

List<String> _linkUrls(String text) {
  final urls = <String>{};
  for (final match in _markdownLinkDestination.allMatches(text)) {
    final url = match.group(1);
    if (url != null && url.isNotEmpty) urls.add(url);
  }
  for (final match in _bareUrl.allMatches(text)) {
    final url = _trimSentencePunctuation(match.group(0)!);
    if (url.isNotEmpty) urls.add(url);
  }
  return urls.toList();
}

/// Where the numbered citation markers of a message (`[1]`, `[^1]`) point.
///
/// Only the message's own text is used, strongest signal first:
/// 1. a definition line: `[1]: https://…` or `[^1]: Title https://…`;
/// 2. a link whose label starts with the number: `[1 — Title](…)`,
///    `[1. Title](…)`, `[[1] Title](…)`, `[1](…)`;
/// 3. a marker written right before its source, `[1] https://…` or
///    `- [1] [Title](…)`, or an ordered item `1. [Title](…)`.
///
/// When the text numbers none of its sources, marker n opens the n-th link of
/// the Links section, so a badge and the chip with the same number agree.
/// A marker without a destination is absent from the map and stays inert.
Map<int, String> markdownCitationSources(String markdown) {
  if (!_citationMarker.hasMatch(markdown)) return const {};
  final text = _blankCode(markdown);
  final definitions = <int, String>{};
  final numberedLines = <int, String>{};
  for (final line in text.split('\n')) {
    final definition = _definitionLine.firstMatch(line);
    if (definition != null) {
      final url = _firstUrl(definition.group(2)!);
      if (url != null) definitions.putIfAbsent(_number(definition), () => url);
      continue;
    }
    final item = _orderedItem.firstMatch(line);
    if (item != null) {
      final url = _firstUrl(item.group(2)!);
      if (url != null) numberedLines.putIfAbsent(_number(item), () => url);
    }
    for (final marker in _markerBeforeSource.allMatches(line)) {
      final url = _firstUrl(line.substring(marker.end));
      if (url != null) numberedLines.putIfAbsent(_number(marker), () => url);
    }
  }

  final labelled = <int, String>{};
  final parser = MarkdownInlineLinkParser(text);
  for (var i = text.indexOf('['); i >= 0; i = text.indexOf('[', i + 1)) {
    final link = parser.parse(i);
    if (link == null) continue;
    final number = _numberedLabel.firstMatch(link.rawLabel);
    final url = _httpUrl(link.url);
    if (number != null && url != null) {
      labelled.putIfAbsent(_number(number), () => url);
    }
  }

  final explicit = {...numberedLines, ...labelled, ...definitions};
  if (explicit.isNotEmpty) return explicit;
  final positional = _linkUrls(text);
  return {for (var i = 0; i < positional.length; i++) i + 1: positional[i]};
}

/// Whether [segment] has a citation marker that is not a link label, `[1]`
/// or `[^1]`, which [sources] (the whole message's [markdownCitationSources])
/// can open.
///
/// The inline-only renderer prints such a marker as plain text, so a segment
/// that has one needs the renderer that draws markers as tappable badges.
bool hasResolvableCitationMarker(String segment, Map<int, String> sources) {
  if (sources.isEmpty || !_citationMarker.hasMatch(segment)) return false;
  return _bareMarker
      .allMatches(_blankCode(segment))
      .any((marker) => sources.containsKey(_number(marker)));
}

final _citationMarker = RegExp(r'\[\^?\d{1,3}\]');
final _bareMarker = RegExp(r'\[\^?(\d{1,3})\](?!\()');
final _markdownLinkDestination = RegExp(
  r'\]\((https?://[^\s\)]+)\)',
  caseSensitive: false,
);
final _bareUrl = RegExp(r'(?<!\]\()https?://[^\s\]\)>]+', caseSensitive: false);
final _definitionLine = RegExp(r'^[ \t]{0,3}\[\^?(\d{1,3})\]:[ \t]*(.*)$');
final _orderedItem = RegExp(r'^[ \t ]*(\d{1,3})[.)][ \t]+(.*)$');
// `[1] https://…` or `[1] [Title](…)`, but not `[1] [2] …` or `[1] prose`.
final _markerBeforeSource = RegExp(
  r'\[\^?(\d{1,3})\]:?[ \t]+(?=\[(?!\^?\d{1,3}\])|https?://)',
);
// A number that is the label's own marker, never the start of a quantity:
// `1 — Title`, `1. Title`, `[1] Title` and `1` qualify; `10 best` and `1.5 m`
// do not.
final _numberedLabel = RegExp(
  r'^\s*(?:\[\^?(\d{1,3})\]|\^?(\d{1,3})(?=\s*$|\s*[—–:)]|\s+-|\.(?:\s|$)))',
);

int _number(RegExpMatch match) => int.parse(match.group(1) ?? match.group(2)!);

String? _firstUrl(String fragment) {
  final link = _markdownLinkDestination.firstMatch(fragment);
  final bare = _bareUrl.firstMatch(fragment);
  if (link == null && bare == null) return null;
  if (link != null && (bare == null || link.start <= bare.start)) {
    return _httpUrl(link.group(1)!);
  }
  return _httpUrl(_trimSentencePunctuation(bare!.group(0)!));
}

String? _httpUrl(String url) {
  final scheme = Uri.tryParse(url)?.scheme.toLowerCase();
  return scheme == 'http' || scheme == 'https' ? url : null;
}

String _trimSentencePunctuation(String url) =>
    url.replaceAll(RegExp(r'[.,;:!?\)\]]+$'), '');

// Code is shown, not cited: a marker or URL inside it must not resolve.
String _blankCode(String source) {
  final ranges = findMarkdownCodeRanges(source);
  if (ranges.isEmpty) return source;
  final buffer = StringBuffer();
  var cursor = 0;
  for (final range in ranges) {
    buffer.write(source.substring(cursor, range.start));
    buffer.write(
      source
          .substring(range.start, range.end)
          .replaceAll(RegExp(r'[^\n]'), ' '),
    );
    cursor = range.end;
  }
  buffer.write(source.substring(cursor));
  return buffer.toString();
}
