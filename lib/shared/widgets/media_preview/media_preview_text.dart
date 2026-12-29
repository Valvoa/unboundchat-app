// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import '../../../core/utils/utf16_sanitizer.dart';
import 'media_preview_kind.dart';

/// How much of the head is sniffed for the one byte text never contains.
const int mediaPreviewBinarySniffBytes = 8 * 1024;

/// Share of replacement characters above which the bytes are not text.
///
/// A real UTF-8 document produced by an editor has none; a handful can come
/// from a truncated multi-byte sequence at the end of an otherwise fine file,
/// so the test is a ratio rather than "any".
const double mediaPreviewMaximumReplacementRatio = 0.05;

/// Longest run of characters kept on one laid-out row.
///
/// A 2 MiB file with no line break at all is one paragraph to `utf8.decode`
/// and one `Text` to Flutter, and that single shape is what makes a text
/// preview stutter. Splitting it into display rows keeps every row cheap; the
/// split is visual only and never edits the decoded text.
const int mediaPreviewMaximumRowLength = 2000;

/// One decoded text-like file, already split into the rows a list will build.
final class MediaPreviewTextDocument {
  const MediaPreviewTextDocument({
    required this.rows,
    required this.prettyPrinted,
  });

  /// Display rows, in order. Never empty: an empty file is one empty row.
  final List<String> rows;

  /// Whether JSON was re-indented, which only happens when it parses.
  final bool prettyPrinted;

  /// Longest row, for the width a horizontally scrolled body needs.
  int get longestRowLength => rows.fold(
    0,
    (longest, row) => row.length > longest ? row.length : longest,
  );
}

/// Decodes [bytes] for display, or answers null when they are not text.
///
/// Never throws on bad input: malformed UTF-8 becomes U+FFFD and is then
/// *measured* — past [mediaPreviewMaximumReplacementRatio], or with a NUL in
/// the first [mediaPreviewBinarySniffBytes], the file is reported as not
/// previewable so the caller can fall back rather than show mojibake.
///
/// [kind] only decides whether JSON pretty-printing is attempted; every other
/// text-like kind shares one path.
MediaPreviewTextDocument? decodeMediaPreviewText(
  Uint8List bytes, {
  MediaPreviewKind kind = MediaPreviewKind.text,
}) {
  final decoded = decodeMediaPreviewString(bytes);
  if (decoded == null) return null;

  var text = decoded;
  var prettyPrinted = false;
  if (kind == MediaPreviewKind.json) {
    final pretty = _prettyJson(text);
    if (pretty != null) {
      text = pretty;
      prettyPrinted = true;
    }
  }

  return MediaPreviewTextDocument(
    rows: _rows(text),
    prettyPrinted: prettyPrinted,
  );
}

/// The whole file as one repaired string, or null when it is not text.
///
/// The same sniff and the same tolerance as [decodeMediaPreviewText]; Markdown
/// needs the document intact rather than split into display rows.
String? decodeMediaPreviewString(Uint8List bytes) {
  final sniffEnd = bytes.length < mediaPreviewBinarySniffBytes
      ? bytes.length
      : mediaPreviewBinarySniffBytes;
  for (var index = 0; index < sniffEnd; index++) {
    if (bytes[index] == 0) return null;
  }

  final decoded = utf8.decode(bytes, allowMalformed: true);
  if (decoded.isNotEmpty) {
    var replacements = 0;
    for (var index = 0; index < decoded.length; index++) {
      if (decoded.codeUnitAt(index) == 0xFFFD) replacements++;
    }
    if (replacements / decoded.length > mediaPreviewMaximumReplacementRatio) {
      return null;
    }
  }
  return Utf16Sanitizer.repair(decoded);
}

String? _prettyJson(String source) {
  try {
    return const JsonEncoder.withIndent('  ').convert(jsonDecode(source));
    // log-hygiene: ignore raw JSON is rendered instead, which is the visible
    // outcome the caller asked for
  } catch (error) {
    // Not JSON, or JSON this app cannot re-encode: the raw text is shown.
    return null;
  }
}

final RegExp _lineBreak = RegExp(r'\r\n|\n|\r');

List<String> _rows(String text) {
  final rows = <String>[];
  for (final line in text.split(_lineBreak)) {
    if (line.length <= mediaPreviewMaximumRowLength) {
      rows.add(line);
      continue;
    }
    for (var start = 0; start < line.length;) {
      final end = start + mediaPreviewMaximumRowLength;
      rows.add(line.substring(start, end < line.length ? end : line.length));
      start = end;
    }
  }
  if (rows.isEmpty) rows.add('');
  return rows;
}
