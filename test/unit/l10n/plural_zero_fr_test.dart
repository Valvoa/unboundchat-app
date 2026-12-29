// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/l10n/app_localizations_fr.dart';

/// French puts 0 in the "one" plural category; zero must still show 0 (or the
/// dedicated zero text), never the singular text. The catalog-wide rule lives
/// in test/unit/architecture/french_plural_zero_contract_test.dart.
void main() {
  test('generated French text for zero contains the count', () {
    final fr = AppLocalizationsFr();

    expect(fr.conversationCount(0), 'Aucune conversation');
    expect(fr.conflictsFound(0), contains('0'));
    expect(
      fr.syncCloudStats(0, 0),
      allOf(contains('0 conversation'), contains('0 message')),
    );
  });
}
