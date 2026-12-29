// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/projects/presentation/widgets/project_editor_dialog.dart';

import '../../helpers/test_app.dart';

/// Regression coverage for blank save/create button labels: the CTA must
/// always render a visible, non-empty localized label.
void main() {
  group('ProjectEditorDialog save button label', () {
    Future<void> openEditor(WidgetTester tester, Locale locale) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          locale: locale,
          child: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => showProjectEditor(context),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    testWidgets('renders a non-empty create label in English', (tester) async {
      await openEditor(tester, const Locale('en'));

      final createLabel = find.text('Create');
      expect(createLabel, findsOneWidget);
      final text = tester.widget<Text>(createLabel);
      expect(text.data!.trim(), isNotEmpty);
      expect(
        tester.getSize(createLabel).width,
        greaterThan(0),
        reason: 'label must occupy visible space',
      );
    });

    testWidgets('renders a non-empty create label in German', (tester) async {
      await openEditor(tester, const Locale('de'));

      final createLabel = find.text('Erstellen');
      expect(createLabel, findsOneWidget);
      expect(tester.widget<Text>(createLabel).data!.trim(), isNotEmpty);
    });
  });
}
