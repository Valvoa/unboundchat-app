// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// One ICU plural found in a message: its variable and its branches.
class _Plural {
  _Plural(this.variable, this.branches);

  final String variable;
  final Map<String, String> branches;
}

/// Returns the index just past the `}` that closes the `{` at [open].
int _closingBrace(String text, int open) {
  var depth = 0;
  for (var i = open; i < text.length; i++) {
    if (text[i] == '{') depth++;
    if (text[i] == '}' && --depth == 0) return i + 1;
  }
  throw FormatException('Unbalanced braces', text, open);
}

/// Collects every plural in [message], including plurals nested in branches.
List<_Plural> _plurals(String message) {
  final found = <_Plural>[];
  final header = RegExp(r'\{\s*(\w+)\s*,\s*plural\s*,');
  var start = 0;
  while (true) {
    final match = header.firstMatch(message.substring(start));
    if (match == null) return found;
    final open = start + match.start;
    final end = _closingBrace(message, open);
    final body = message.substring(start + match.end, end - 1);
    final branches = <String, String>{};
    final selector = RegExp(r'\s*(=?\w+)\s*\{');
    var i = 0;
    while (true) {
      final branch = selector.matchAsPrefix(body, i);
      if (branch == null) break;
      final branchOpen = branch.end - 1;
      final branchEnd = _closingBrace(body, branchOpen);
      final text = body.substring(branchOpen + 1, branchEnd - 1);
      branches[branch[1]!] = text;
      found.addAll(_plurals(text));
      i = branchEnd;
    }
    found.add(_Plural(match[1]!, branches));
    start = end;
  }
}

/// French puts 0 in the "one" plural category, so without a zero branch the
/// one/=1 text is shown for 0. That text must then carry the count.
void main() {
  test('French plurals do not show the singular text for zero', () {
    final catalog =
        jsonDecode(File('lib/l10n/app_fr.arb').readAsStringSync())
            as Map<String, dynamic>;
    final offenders = <String>[];

    for (final entry in catalog.entries) {
      if (entry.key.startsWith('@') || entry.value is! String) continue;
      for (final plural in _plurals(entry.value as String)) {
        final branches = plural.branches;
        if (branches.containsKey('=0') || branches.containsKey('zero')) {
          continue;
        }
        for (final key in const ['one', '=1']) {
          final text = branches[key];
          if (text != null && !text.contains('{${plural.variable}}')) {
            offenders.add('${entry.key} ($key: $text)');
          }
        }
      }
    }

    expect(offenders, isEmpty);
  });
}
