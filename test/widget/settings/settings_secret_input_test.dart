// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/screens/email_auth_screen.dart';
import '../../helpers/test_app.dart';

void main() {
  setUp(initTestPreferences);
  testWidgets(
    'password keyboard stays secure after reveal; email stays ordinary',
    (tester) async {
      await tester.pumpWidget(
        createTestApp(overrides: const [], child: const EmailAuthScreen()),
      );
      await tester.pumpAndSettle();
      void check(bool hidden) {
        final fields = tester
            .widgetList<EditableText>(find.byType(EditableText))
            .toList();
        final password = fields.last;
        expect(password.obscureText, hidden);
        expect(password.keyboardType, TextInputType.visiblePassword);
        expect(password.autocorrect, isFalse);
        expect(password.enableSuggestions, isFalse);
        expect(password.enableIMEPersonalizedLearning, isFalse);
        expect(fields.first.keyboardType, TextInputType.emailAddress);
        expect(fields.first.autocorrect, isTrue);
      }

      check(true);
      await tester.tap(find.bySemanticsLabel('Show password'));
      await tester.pump();
      check(false);
    },
  );
}
