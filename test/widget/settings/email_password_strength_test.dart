// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/features/settings/presentation/screens/email_auth_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_text_field.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/password_strength_meter.dart';

import '../../helpers/test_app.dart';

void main() {
  test('password meter counts the four independent rules', () {
    expect(passwordStrengthCriteriaMet(''), 0);
    expect(passwordStrengthCriteriaMet('abcdefgh'), 1);
    expect(passwordStrengthCriteriaMet('Abcdefgh'), 2);
    expect(passwordStrengthCriteriaMet('Abcdefg1'), 3);
    expect(passwordStrengthCriteriaMet('Abcdef1!'), 4);
  });

  testWidgets('meter uses danger, warning, and success at the thresholds', (
    tester,
  ) async {
    for (final count in [1, 2, 3]) {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(body: PasswordStrengthMeter(criteriaMet: count)),
        ),
      );
      final context = tester.element(find.byType(PasswordStrengthMeter));
      final expected = count == 1
          ? context.chroma.danger
          : count == 2
          ? context.chroma.warning
          : context.chroma.success;
      final bar = tester.widget<AnimatedContainer>(
        find
            .descendant(
              of: find.byType(PasswordStrengthMeter),
              matching: find.byType(AnimatedContainer),
            )
            .first,
      );
      expect((bar.decoration! as BoxDecoration).color, expected);
    }
  });

  testWidgets('confirm password reports mismatch and match as it is typed', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const EmailAuthScreen(initiallySignUp: true),
      ),
    );
    final fields = find.byType(TextFormField);
    expect(fields, findsNWidgets(3));
    await tester.enterText(fields.at(1), 'Abcdef1!');
    await tester.enterText(fields.at(2), 'abc');
    await tester.pump();
    expect(find.text(AppLocalizationsEn().passwordsDoNotMatch), findsOneWidget);
    SettingsTextField confirmField() =>
        tester.widget<SettingsTextField>(find.byType(SettingsTextField).at(2));
    expect(
      confirmField().stateBorderColor,
      tester.element(find.byType(EmailAuthScreen)).chroma.danger,
    );

    await tester.enterText(fields.at(2), 'Abcdef1!');
    await tester.pump();
    expect(find.text(AppLocalizationsEn().passwordsDoNotMatch), findsNothing);
    expect(
      confirmField().stateBorderColor,
      tester.element(find.byType(EmailAuthScreen)).chroma.success,
    );
  });
}
