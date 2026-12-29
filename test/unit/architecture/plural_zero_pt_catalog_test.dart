// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// A `plural` argument found in an ICU message: its variable and branches.
class _Plural {
  const _Plural(this.variable, this.branches);

  final String variable;
  final Map<String, String> branches;
}

/// Index of the `}` that closes the `{` at [open].
int _closingBrace(String text, int open) {
  var depth = 0;
  for (var i = open; i < text.length; i++) {
    if (text[i] == '{') depth++;
    if (text[i] == '}' && --depth == 0) return i;
  }
  throw FormatException('Unbalanced braces', text, open);
}

/// Every `plural` argument in [message], including nested ones.
List<_Plural> _plurals(String message) {
  final header = RegExp(r'^\s*(\w+)\s*,\s*(plural|select)\s*,');
  final selector = RegExp(r'^\s*(=?\w+)\s*\{');
  final found = <_Plural>[];
  var i = 0;
  while (i < message.length) {
    if (message[i] != '{') {
      i++;
      continue;
    }
    final close = _closingBrace(message, i);
    final inner = message.substring(i + 1, close);
    final match = header.firstMatch(inner);
    if (match != null) {
      final branches = <String, String>{};
      var rest = inner.substring(match.end);
      for (
        var s = selector.firstMatch(rest);
        s != null;
        s = selector.firstMatch(rest)
      ) {
        final bodyEnd = _closingBrace(rest, s.end - 1);
        final body = rest.substring(s.end, bodyEnd);
        branches[s[1]!] = body;
        found.addAll(_plurals(body));
        rest = rest.substring(bodyEnd + 1);
      }
      if (match[2] == 'plural') found.add(_Plural(match[1]!, branches));
    }
    i = close + 1;
  }
  return found;
}

void main() {
  // In Portuguese 0 belongs to the plural category "one", and gen-l10n maps
  // both `=1{...}` and `one{...}` to it. Without an `=0` branch a count of 0
  // is shown with the one-text, e.g. "1 conflito encontrado".
  test('Portuguese plurals never show the singular text for zero', () {
    final catalog =
        jsonDecode(File('lib/l10n/app_pt.arb').readAsStringSync())
            as Map<String, dynamic>;
    final offenders = <String>[];

    for (final entry in catalog.entries) {
      if (entry.key.startsWith('@') || entry.value is! String) continue;
      for (final plural in _plurals(entry.value as String)) {
        final one = plural.branches['one'] ?? plural.branches['=1'];
        if (one == null || plural.branches.containsKey('=0')) continue;
        if (!one.contains('{${plural.variable}}')) {
          offenders.add('${entry.key} (${plural.variable})');
        }
      }
    }

    expect(offenders, isEmpty);
  });
}
