// SPDX-License-Identifier: MIT
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/locale_provider.dart';

void main() {
  test('POSIX and unknown desktop locales fall back to English', () {
    for (final preferred in [
      null,
      <Locale>[],
      [const Locale('C')],
      [const Locale('zz')],
    ]) {
      expect(
        AppLocales.resolvePreferredLocales(
          preferred,
          AppLocales.supportedLocales,
        ),
        const Locale('en'),
      );
    }
  });

  test('supported preferences and scripts keep Flutter matching', () {
    for (final locale in [
      const Locale('ar'),
      const Locale('ja'),
      const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
    ]) {
      expect(
        AppLocales.resolvePreferredLocales([
          const Locale('zz'),
          locale,
        ], AppLocales.supportedLocales),
        locale.languageCode == 'zh'
            ? const Locale.fromSubtags(
                languageCode: 'zh',
                scriptCode: 'Hant',
                countryCode: 'TW',
              )
            : locale,
      );
    }
  });
}
