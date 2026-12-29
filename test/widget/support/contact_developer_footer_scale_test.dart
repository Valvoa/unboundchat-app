// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/support/presentation/widgets/contact_developer_sheet.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  testWidgets('each attachment checkbox and its label toggle once', (
    tester,
  ) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: const Scaffold(body: ContactDeveloperSheet()),
      ),
    );
    for (final (index, label) in [
      'Attach diagnostics',
      'Also attach log text',
    ].indexed) {
      final checkbox = find.byType(Checkbox).at(index);
      await tester.ensureVisible(checkbox);
      await tester.tap(checkbox);
      await tester.pump();
      expect(tester.widget<Checkbox>(checkbox).value, isTrue);
      await tester.ensureVisible(find.text(label));
      await tester.tap(find.text(label));
      await tester.pump();
      expect(tester.widget<Checkbox>(checkbox).value, isFalse);
    }
  });

  for (final (width, scale) in [(320.0, 2.0), (360.0, 1.3)]) {
    for (final language in ['de', 'ru', 'uk']) {
      testWidgets(
        'contact footer fits at ${width.toInt()}px and ${scale}x in $language',
        (tester) async {
          await initTestPreferences();
          await tester.binding.setSurfaceSize(Size(width, 640));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final (:overrides, :db) = createTestOverrides();
          addTearDown(db.close);
          await tester.pumpWidget(
            createTestApp(
              locale: Locale(language),
              overrides: overrides,
              child: Scaffold(
                body: MediaQuery(
                  data: MediaQueryData(textScaler: TextScaler.linear(scale)),
                  child: const ContactDeveloperSheet(),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
}
