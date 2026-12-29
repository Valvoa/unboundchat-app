// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../hermes/hermes_stock_commands.dart';

/// One action offered by an assistant, without any stored selection state.
final class HermesMessageButton {
  const HermesMessageButton({
    required this.text,
    required this.row,
    required this.column,
    this.send,
    this.url,
    this.silent = false,
  });
  final String text;
  final String? send;
  final String? url;
  final bool silent;
  final int row;
  final int column;
}

/// A trailing action block, or an unfinished streaming block with no rows.
final class HermesButtonsExtraction {
  const HermesButtonsExtraction({required this.body, required this.rows});
  final String body;
  final List<List<HermesMessageButton>> rows;
}

final _opening = RegExp(r'^(`{3,}|~{3,})(.*)$');
final _buttonsOpening = RegExp(r'^(```|~~~)buttons[ \t]*$');
final _lineBreak = RegExp(r'[\r\n]');

/// Scans whole lines once, tracking ordinary fences to avoid code examples.
/// Malformed complete blocks stay visible; partial streaming blocks stay quiet.
HermesButtonsExtraction? parseHermesMessageButtons(String body) {
  String? fence;
  var fenceLength = 0;
  int? start;
  var jsonStart = 0;
  var offset = 0;
  final contentEnd = body.trimRight().length;
  for (final rawLine in body.split('\n')) {
    final line = rawLine.endsWith('\r')
        ? rawLine.substring(0, rawLine.length - 1)
        : rawLine;
    if (fence == null) {
      final opening = _opening.firstMatch(line);
      if (opening != null) {
        fence = opening[1]![0];
        fenceLength = opening[1]!.length;
        if (_buttonsOpening.hasMatch(line)) {
          start = offset;
          jsonStart = offset + rawLine.length + 1;
        }
      }
    } else {
      final trimmed = line.trimRight();
      if (trimmed.length >= fenceLength &&
          trimmed.split('').every((character) => character == fence)) {
        if (start != null) {
          final after = offset + rawLine.length;
          if (after >= contentEnd) {
            final rows = _parseRows(body.substring(jsonStart, offset));
            return rows == null
                ? null
                : HermesButtonsExtraction(
                    body: body.substring(0, start).trimRight(),
                    rows: rows,
                  );
          }
        }
        fence = null;
        start = null;
      }
    }
    offset += rawLine.length + 1;
  }
  return start == null
      ? null
      : HermesButtonsExtraction(
          body: body.substring(0, start).trimRight(),
          rows: const [],
        );
}

List<List<HermesMessageButton>>? _parseRows(String source) {
  final Object? decoded;
  try {
    decoded = jsonDecode(source);
    // log-hygiene: ignore malformed JSON is shown verbatim by HermesMessageHistory; null preserves that visible fallback
  } on FormatException {
    // Returning null keeps the malformed source visible as ordinary Markdown.
    return null;
  }
  if (decoded is! List || decoded.isEmpty) return null;
  final List rows = decoded.first is Map ? [decoded] : decoded;
  if (rows.length > 8) return null;
  var total = 0;
  final result = <List<HermesMessageButton>>[];
  for (var row = 0; row < rows.length; row++) {
    final values = rows[row];
    if (values is! List || values.isEmpty || values.length > 4) return null;
    total += values.length;
    if (total > 16) return null;
    final buttons = <HermesMessageButton>[];
    for (var column = 0; column < values.length; column++) {
      final value = values[column];
      if (value is! Map) return null;
      final text = value['text'];
      final send = value['send'];
      final url = value['url'];
      if (text is! String ||
          text.trim().isEmpty ||
          text.trim().runes.length > 64 ||
          _lineBreak.hasMatch(text) ||
          value.containsKey('send') == value.containsKey('url')) {
        return null;
      }
      if (value.containsKey('send')) {
        if (send is! String || send.isEmpty || send.runes.length > 1000) {
          return null;
        }
      } else {
        if (url is! String || url.runes.length > 2048) return null;
        final uri = Uri.tryParse(url);
        if (uri == null ||
            !uri.hasAuthority ||
            uri.host.isEmpty ||
            (uri.scheme != 'http' && uri.scheme != 'https') ||
            RegExp(r'\s').hasMatch(url)) {
          return null;
        }
      }
      buttons.add(
        HermesMessageButton(
          text: text.trim(),
          send: send as String?,
          url: url as String?,
          silent:
              value['silent'] == true &&
              send is String &&
              send.startsWith('/') &&
              !_lineBreak.hasMatch(send) &&
              !isHermesStockCommand(send),
          row: row,
          column: column,
        ),
      );
    }
    result.add(List.unmodifiable(buttons));
  }
  return List.unmodifiable(result);
}
