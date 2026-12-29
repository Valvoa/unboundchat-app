// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/capability_tag.dart';

import '../../helpers/test_app.dart';

void main() {
  for (final (locale, label, expected) in [
    (const Locale('en'), 'vision', 'VISION'),
    (const Locale('tr'), 'araçlar', 'ARAÇLAR'),
    (const Locale('tr'), 'indirim', 'İNDİRİM'),
    (const Locale('de'), 'straße', 'STRASSE'),
    (const Locale('ru'), 'зрение', 'ЗРЕНИЕ'),
    (const Locale('ja'), '画像', '画像'),
  ]) {
    testWidgets('tag case ${locale.languageCode}: $label', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          locale: locale,
          overrides: const [],
          child: Scaffold(body: CapabilityTag(label: label)),
        ),
      );
      expect(find.text(expected), findsOneWidget);
    });
  }
}
