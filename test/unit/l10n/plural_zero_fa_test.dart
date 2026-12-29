// SPDX-License-Identifier: MIT
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

void main() {
  test('Persian plurals render a count of 0 as zero, not one', () {
    final fa = lookupAppLocalizations(const Locale('fa'));

    expect(fa.conversationCount(0), 'بدون گفتگو');
    expect(fa.conflictsFound(0), contains('0'));
    expect(fa.syncCloudStats(0, 0), startsWith('0 '));
    expect(fa.syncCloudStats(0, 0), contains('، 0 '));
  });
}
