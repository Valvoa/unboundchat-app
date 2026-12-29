// SPDX-License-Identifier: MIT
import 'package:markdown/markdown.dart' as markdown;

/// Safe HTTP failure codes for model tool results, never response content.
String httpReadFailure(int status) => switch (status) {
  404 => 'http_not_found',
  410 => 'http_gone',
  403 => 'http_forbidden',
  429 => 'http_rate_limited',
  >= 500 => 'http_server_error',
  _ => 'http_error',
};

/// Recovery must not imply a browser can fix a missing or unavailable source.
String httpReadRecovery(int status) => switch (status) {
  404 || 410 => 'Find an alternate primary source; this page is missing.',
  403 =>
    'Use the browser if access is allowed, or find an alternate primary source.',
  429 =>
    'Retry later or find an alternate primary source; do not retry in a tight loop.',
  >= 500 => 'Retry later or find an alternate primary source.',
  _ => 'Use the browser or find an alternate primary source.',
};

/// Soft errors need little readable content as well as an error label.
/// Repeated navigation text needs matching labels; article prose overrules them.
String? webPageFailure({
  required String text,
  String? title,
  Iterable<String> headings = const [],
  bool truncated = false,
}) {
  if (truncated) return null;
  final titleFailure = title == null ? null : _errorPhrase(title);
  final headingFailures = headings
      .take(8)
      .map(_errorPhrase)
      .whereType<String>()
      .toList();
  if (text.trim().length > 1000) {
    if (titleFailure == null || !headingFailures.contains(titleFailure)) {
      return null;
    }
    // Browser snapshots can include repeated menus. Long prose sentences or
    // varied vocabulary are positive content evidence, even with error labels.
    final words = <String>{};
    final wordPattern = RegExp(r'[\p{L}\p{N}]+', unicode: true);
    var distinctChars = 0;
    for (final sentence in text.toLowerCase().split(RegExp(r'[.!?。！？\n]'))) {
      var sentenceWords = 0;
      for (final match in wordPattern.allMatches(sentence)) {
        if (++sentenceWords >= 8) return null;
        if (words.add(match[0]!)) distinctChars += match[0]!.length;
        if (distinctChars > 400) return null;
      }
    }
  }
  if (headingFailures.contains('page_not_found')) return 'page_not_found';
  return titleFailure ??
      (headingFailures.isEmpty ? null : headingFailures.first);
}

String? _errorPhrase(String value) {
  // A prose subtitle is not a site-name suffix on a status message.
  if (RegExp(
    r'^\s*(?:not found|forbidden):\s+\S',
    caseSensitive: false,
  ).hasMatch(value)) {
    return null;
  }
  var statusOnly = false;
  for (var heading
      in value
          .toLowerCase()
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim()
          .split(RegExp(r'\s[|–—·»\-]\s|(?<![0-9]):\s'))) {
    final segment = heading.trim();
    heading = heading.replaceFirst(
      RegExp(
        r'^(?:error\s+|http\s+)?(?:404|410|403|429|500|502|503|504)[ :.-]*',
      ),
      '',
    );
    heading = heading.replaceAll(RegExp(r'[.!:]$'), '').trim();
    if (const {
      'not found',
      'page not found',
      'page does not exist',
      'page missing',
      'stranica nije pronađena',
      'stranica nije pronadjena',
      'seite nicht gefunden',
      'page introuvable',
      'page non trouvée',
      'página no encontrada',
      'pagina non trovata',
      'página não encontrada',
      'страница не найдена',
    }.contains(heading)) {
      return 'page_not_found';
    }
    if (const {
      'access denied',
      'forbidden',
      'service unavailable',
      'internal server error',
      'bad gateway',
      'gateway timeout',
      'too many requests',
      'pristup odbijen',
      'zugriff verweigert',
      'accès refusé',
      'acceso denegado',
      'доступ запрещён',
      'доступ запрещен',
    }.contains(heading)) {
      return 'page_error';
    }
    if (heading.isEmpty &&
        RegExp(
          r'^(?:error\s+|http\s+)?(?:404|410|403|429|500|502|503|504)[ :.-]*$',
          caseSensitive: false,
        ).hasMatch(segment)) {
      statusOnly = true;
    }
  }
  return statusOnly ? 'page_error' : null;
}

/// Inspect bounded title and early h1–h3 labels, decoding HTML references once.
/// The readable body already excludes navigation and footer chrome.
String? htmlPageFailure(String html, {required String readableText}) {
  final lower = html.toLowerCase();
  String? signal(Match start, String tag) {
    final end = lower.indexOf('</$tag', start.end);
    if (end < start.end || end - start.end > 256) return null;
    return decodeHtmlEntities(
      html.substring(start.end, end).replaceAll(RegExp(r'<[^>]*>'), ''),
    ).trim();
  }

  final title = RegExp(
    r'<title\b[^>]{0,512}>',
    caseSensitive: false,
  ).firstMatch(html);
  final headings = RegExp(
    r'<(h[1-3])\b[^>]{0,512}>',
    caseSensitive: false,
  ).allMatches(html).take(8);
  return webPageFailure(
    text: readableText,
    title: title == null ? null : signal(title, 'title'),
    headings: headings
        .map((match) => signal(match, match[1]!.toLowerCase()))
        .whereType<String>(),
  );
}

// Reuse the declared Markdown dependency's complete named-entity vocabulary.
// Parse only individual references, never page text as Markdown. Numeric
// references keep our stricter invalid-code-point handling below.
final _namedEntityDecoder = markdown.Document(
  encodeHtml: false,
  withDefaultBlockSyntaxes: false,
  withDefaultInlineSyntaxes: false,
  inlineSyntaxes: [markdown.DecodeHtmlSyntax()],
);

/// Decode HTML references without interpreting page text as Markdown.
String decodeHtmlEntities(String value) => value.replaceAllMapped(
  RegExp(r'&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z][a-zA-Z0-9]{0,31});'),
  (match) {
    final entity = match[1]!;
    if (entity.startsWith('#x')) {
      return _decodeCodePoint(entity.substring(2), radix: 16);
    }
    if (entity.startsWith('#')) {
      return _decodeCodePoint(entity.substring(1));
    }
    return _namedEntityDecoder
        .parseInline(match[0]!)
        .map((node) => node.textContent)
        .join()
        .replaceAll('\u00a0', ' ');
  },
);

// A malformed entity must not turn an otherwise readable page into a fetch
// error. Surrogates and NUL are invalid HTML numeric character references too.
String _decodeCodePoint(String digits, {int radix = 10}) {
  final point = int.tryParse(digits, radix: radix);
  if (point == null ||
      point <= 0 ||
      point > 0x10ffff ||
      (point >= 0xd800 && point <= 0xdfff)) {
    return '\uFFFD';
  }
  return String.fromCharCode(point);
}
