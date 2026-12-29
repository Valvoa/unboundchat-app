// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/widgets.dart' show StringCharacters;

/// Last-resort prose, independent of the UI, math and Markdown parsers.
/// Discard all fenced/indented code, including broken or unfinished cards.
String? chatPreviewFallback(String content) {
  final out = StringBuffer();
  String? marker;
  var fenceLength = 0;
  var space = false;
  for (final raw in LineSplitter.split(content)) {
    var line = raw.trimLeft();
    // Quoted and list-nested fences must hide their bodies too.
    while (line.isNotEmpty) {
      if (line.startsWith('>')) {
        line = line.substring(1).trimLeft();
      } else if (line.startsWith('- ') ||
          line.startsWith('* ') ||
          line.startsWith('+ ')) {
        line = line.substring(2).trimLeft();
      } else {
        var digits = 0;
        while (digits < line.length &&
            line.codeUnitAt(digits) >= 0x30 &&
            line.codeUnitAt(digits) <= 0x39) {
          digits++;
        }
        if (digits == 0 ||
            digits + 1 >= line.length ||
            (line[digits] != '.' && line[digits] != ')') ||
            line[digits + 1].trim().isNotEmpty) {
          break;
        }
        line = line.substring(digits + 2).trimLeft();
      }
    }
    final first = line.isEmpty ? '' : line[0];
    var run = 0;
    if (first == '`' || first == '~') {
      while (run < line.length && line[run] == first) {
        run++;
      }
    }
    if (run >= 3) {
      if (marker == null) {
        marker = first;
        fenceLength = run;
      } else if (first == marker &&
          run >= fenceLength &&
          line.substring(run).trim().isEmpty) {
        marker = null;
      }
      continue;
    }
    if (marker != null || raw.startsWith('    ') || raw.startsWith('\t')) {
      continue;
    }
    for (final rune in line.runes) {
      final char = String.fromCharCode(rune);
      if (char.trim().isEmpty || rune < 0x20 || rune == 0x7f) {
        space = out.isNotEmpty;
      } else if (!const {'*', '_', '`', '#', '~'}.contains(char)) {
        if (space) out.write(' ');
        out.write(char);
        space = false;
      }
      // Bound this recovery path even for huge lines or combining sequences.
      if (out.length >= 512) break;
    }
    space = out.isNotEmpty;
    if (out.length >= 512) break;
  }
  final text = out.toString().trim();
  if (text.isEmpty) return null;
  final characters = text.characters;
  return characters.length > 80 ? '${characters.take(80)}…' : text;
}
