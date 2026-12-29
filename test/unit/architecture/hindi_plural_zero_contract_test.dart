// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Hindi puts 0 in the CLDR `one` category, and gen-l10n maps both ICU `=1`
/// and `one` to the same `one:` slot. A singular text without the count
/// would therefore also show for zero items, unless an `=0` branch exists.
/// The rendered result is covered by test/unit/l10n/plural_zero_hi_test.dart.
void main() {
  test('every Hindi plural singular carries its count or has an =0 form', () {
    final catalog =
        jsonDecode(File('lib/l10n/app_hi.arb').readAsStringSync())
            as Map<String, dynamic>;
    final offenders = <String>[];

    for (final entry in catalog.entries) {
      if (entry.key.startsWith('@') || entry.value is! String) continue;
      for (final plural in _plurals(entry.value as String)) {
        final singular = plural.branches['=1'] ?? plural.branches['one'];
        if (singular == null || plural.branches.containsKey('=0')) continue;
        if (!singular.contains('{${plural.variable}}')) {
          offenders.add('${entry.key} (${plural.variable})');
        }
      }
    }

    expect(offenders, isEmpty);
  });
}

class _Plural {
  const _Plural(this.variable, this.branches);

  final String variable;
  final Map<String, String> branches;
}

/// Returns every `{variable, plural, ...}` block of [message] with its
/// branches keyed by selector (`=0`, `=1`, `one`, `other`, ...).
List<_Plural> _plurals(String message) {
  final header = RegExp(r'\{\s*(\w+)\s*,\s*plural\s*,');
  final selector = RegExp(r'\s*(=\d+|zero|one|two|few|many|other)\s*\{');
  final plurals = <_Plural>[];

  for (final match in header.allMatches(message)) {
    final branches = <String, String>{};
    var index = match.end;
    while (true) {
      final branch = selector.matchAsPrefix(message, index);
      if (branch == null) break;
      var depth = 1;
      var end = branch.end;
      while (depth > 0) {
        final char = message[end];
        if (char == '{') depth++;
        if (char == '}') depth--;
        end++;
      }
      branches[branch.group(1)!] = message.substring(branch.end, end - 1);
      index = end;
    }
    plurals.add(_Plural(match.group(1)!, branches));
  }
  return plurals;
}
