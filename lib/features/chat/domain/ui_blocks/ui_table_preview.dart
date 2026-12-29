// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math' as math;

import 'ui_block_limits.dart';

/// Reads only a bounded prefix of an oversized table, never the whole payload.
/// Values are decoded only after their closing delimiter has been found.
Map<String, dynamic>? readUiTablePrefix(String source, {String? impliedType}) {
  // Four bytes per code unit also bounds UTF-8 allocation for this window.
  final end = math.min(source.length, UiBlockLimits.maxSourceBytes ~/ 4);
  final reader = _PrefixReader(source, end);
  final result = <String, dynamic>{};
  if (!reader.consume('{')) return null;
  while (reader.position < end) {
    final key = reader.value();
    if (key is! String || !reader.consume(':')) break;
    if (key == 'rows') {
      if (!reader.consume('[')) break;
      final rows = <Object?>[];
      while (rows.length < UiBlockLimits.previewRows) {
        final before = reader.position;
        final row = reader.value();
        if (reader.position == before || row is! List) break;
        rows.add(row);
        if (!reader.consume(',')) break;
      }
      result['rows'] = rows;
      // The usual wire order puts headings before rows. If they follow rows,
      // skip the rest within the same bounded window to find those headings.
      if (!reader.skipArrayTail()) break;
    } else {
      final before = reader.position;
      final value = reader.value();
      if (reader.position == before) break;
      if (const {'v', 'type', 'title', 'columns'}.contains(key)) {
        result[key] = value;
      }
    }
    if (!reader.consume(',')) break;
  }
  if (impliedType != null) result.putIfAbsent('type', () => impliedType);
  return result['type'] == 'table' ? result : null;
}

class _PrefixReader {
  _PrefixReader(this.source, this.end);
  final String source;
  final int end;
  int position = 0;

  void whitespace() {
    while (position < end &&
        const [9, 10, 13, 32].contains(source.codeUnitAt(position))) {
      position++;
    }
  }

  bool consume(String token) {
    whitespace();
    if (position >= end || source[position] != token) return false;
    position++;
    return true;
  }

  Object? value() {
    whitespace();
    final start = position;
    final stop = _valueEnd(start);
    if (stop == null) return null;
    // Only complete, bounded JSON values reach the decoder.
    final decoded = jsonDecode(source.substring(start, stop));
    position = stop;
    return decoded;
  }

  bool skipArrayTail() {
    while (position < end) {
      if (consume(']')) return true;
      consume(',');
      whitespace();
      final stop = _valueEnd(position);
      if (stop == null) return false;
      position = stop;
    }
    return false;
  }

  int? _valueEnd(int start) {
    if (start >= end) return null;
    var depth = 0;
    var quoted = false;
    var escaped = false;
    for (var i = start; i < end; i++) {
      final c = source.codeUnitAt(i);
      if (quoted) {
        if (escaped) {
          escaped = false;
        } else if (c == 92) {
          escaped = true;
        } else if (c == 34) {
          quoted = false;
          if (depth == 0) return i + 1;
        }
      } else if (c == 34) {
        quoted = true;
      } else if (c == 91 || c == 123) {
        depth++;
      } else if (c == 93 || c == 125) {
        if (depth == 0) return i == start ? null : i;
        depth--;
        if (depth == 0) return i + 1;
      } else if (depth == 0 && (c == 44 || c <= 32)) {
        return i == start ? null : i;
      }
    }
    return null;
  }
}
