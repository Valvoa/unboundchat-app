// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// A plural message found in an ICU string: its variable and its branches by
/// selector (`=0`, `=1`, `one`, `other`, ...).
typedef _Plural = ({String variable, Map<String, String> branches});

/// Index of the `}` that closes the `{` at [open].
int _closingBrace(String text, int open) {
  var depth = 0;
  for (var i = open; i < text.length; i++) {
    if (text[i] == '{') depth++;
    if (text[i] == '}' && --depth == 0) return i;
  }
  throw FormatException('Unbalanced braces', text, open);
}

/// Every plural message in [message], including plurals nested in branches.
List<_Plural> _plurals(String message) {
  final found = <_Plural>[];
  var i = 0;
  while (i < message.length) {
    if (message[i] != '{') {
      i++;
      continue;
    }
    final close = _closingBrace(message, i);
    final parts = message.substring(i + 1, close).split(',');
    final kind = parts.length >= 3 ? parts[1].trim() : '';
    if (kind == 'plural' || kind == 'select') {
      final body = parts.sublist(2).join(',');
      final branches = <String, String>{};
      var j = 0;
      while (j < body.length) {
        final open = body.indexOf('{', j);
        if (open < 0) break;
        final end = _closingBrace(body, open);
        branches[body.substring(j, open).trim()] = body.substring(
          open + 1,
          end,
        );
        j = end + 1;
      }
      if (kind == 'plural') {
        found.add((variable: parts[0].trim(), branches: branches));
      }
      for (final branch in branches.values) {
        found.addAll(_plurals(branch));
      }
    }
    i = close + 1;
  }
  return found;
}

void main() {
  // In Persian the plural rule puts 0 in the ONE category, and gen-l10n maps
  // both `=1` and `one` to the same argument, so without an `=0` branch a
  // count of 0 renders the one-text.
  test('Persian plurals do not show the one-text without the count at 0', () {
    final catalog =
        jsonDecode(File('lib/l10n/app_fa.arb').readAsStringSync())
            as Map<String, dynamic>;
    final offenders = <String>[];

    for (final entry in catalog.entries) {
      if (entry.key.startsWith('@') || entry.value is! String) continue;
      for (final plural in _plurals(entry.value as String)) {
        if (plural.branches.containsKey('=0')) continue;
        for (final selector in const ['=1', 'one']) {
          final text = plural.branches[selector];
          if (text != null && !text.contains('{${plural.variable}}')) {
            offenders.add('${entry.key} (${plural.variable} $selector)');
          }
        }
      }
    }

    expect(offenders, isEmpty);
  });
}
