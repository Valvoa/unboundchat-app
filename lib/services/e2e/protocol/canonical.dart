// SPDX-License-Identifier: MIT
part of 'protocol.dart';

/// Parses bounded, byte-exact UCJ-1. No duplicate keys or alternate spellings.
Object? parseCanonical(List<int> bytes, {int maxBytes = 1048576}) {
  if (bytes.length > maxBytes) protocolFail('limit_exceeded');
  if (bytes.length >= 3 &&
      bytes[0] == 239 &&
      bytes[1] == 187 &&
      bytes[2] == 191) {
    protocolFail('invalid_encoding');
  }
  try {
    final parser = _CanonicalReader(utf8.decode(bytes));
    final value = parser.value(0);
    if (parser.offset != parser.source.length ||
        canonicalString(value) != parser.source) {
      protocolFail('invalid_encoding');
    }
    return value;
  } on FormatException {
    // Decoder errors may quote input; only expose the protocol code.
    throw const FormatException('invalid_encoding');
  }
}

final class _CanonicalReader {
  _CanonicalReader(this.source);
  final String source;
  int offset = 0;

  String take() {
    if (offset >= source.length) protocolFail('invalid_encoding');
    return source[offset++];
  }

  Object? value(int depth) {
    if (depth > 32 || offset >= source.length) protocolFail('invalid_encoding');
    switch (source[offset]) {
      case '{':
        if (depth >= 32) protocolFail('limit_exceeded');
        offset++;
        final result = <String, dynamic>{};
        if (source.length > offset && source[offset] == '}') {
          offset++;
          return result;
        }
        while (true) {
          if (result.length >= 128) protocolFail('limit_exceeded');
          final key = string();
          if (result.containsKey(key) || take() != ':') {
            protocolFail('invalid_encoding');
          }
          result[key] = value(depth + 1);
          final end = take();
          if (end == '}') return result;
          if (end != ',') protocolFail('invalid_encoding');
        }
      case '[':
        if (depth >= 32) protocolFail('limit_exceeded');
        offset++;
        final result = <Object?>[];
        if (source.length > offset && source[offset] == ']') {
          offset++;
          return result;
        }
        while (true) {
          if (result.length >= 1000) protocolFail('limit_exceeded');
          result.add(value(depth + 1));
          final end = take();
          if (end == ']') return result;
          if (end != ',') protocolFail('invalid_encoding');
        }
      case '"':
        return string();
      default:
        for (final literal in ['true', 'false', 'null']) {
          if (source.startsWith(literal, offset)) {
            offset += literal.length;
            return switch (literal) {
              'true' => true,
              'false' => false,
              _ => null,
            };
          }
        }
        final start = offset;
        while (offset < source.length &&
            source.codeUnitAt(offset) >= 48 &&
            source.codeUnitAt(offset) <= 57) {
          offset++;
        }
        if (offset == start || offset - start > 16) {
          protocolFail('invalid_encoding');
        }
        final number = int.parse(source.substring(start, offset));
        if (number > 9007199254740991) protocolFail('invalid_encoding');
        return number;
    }
  }

  String string() {
    final start = offset;
    if (take() != '"') protocolFail('invalid_encoding');
    while (true) {
      final ch = take();
      if (ch == '\\') {
        take();
      } else if (ch == '"') {
        return jsonDecode(source.substring(start, offset)) as String;
      }
    }
  }
}
