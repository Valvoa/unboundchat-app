// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

/// Hindi puts 0 in the CLDR `one` category, and gen-l10n maps both ICU `=1`
/// and `one` to the same `one:` slot. A singular text without the count
/// therefore showed for zero items too ("1 विवाद मिला" for 0). The catalog
/// rule is enforced by
/// test/unit/architecture/hindi_plural_zero_contract_test.dart.
void main() {
  final hi = lookupAppLocalizations(const Locale('hi'));

  test('Hindi plurals render zero items with the count or the =0 text', () {
    expect(hi.conversationCount(0), 'कोई वार्तालाप नहीं');
    expect(hi.conflictsFound(0), '0 विवाद मिला');
    expect(hi.syncCloudStats(0, 0), '0 वार्तालाप, 0 संदेश');
  });

  test('Hindi plurals still render one and many items', () {
    expect(hi.conflictsFound(1), '1 विवाद मिला');
    expect(hi.conflictsFound(3), '3 विवाद मिले');
    expect(hi.syncCloudStats(1, 2), '1 वार्तालाप, 2 संदेश');
  });
}
