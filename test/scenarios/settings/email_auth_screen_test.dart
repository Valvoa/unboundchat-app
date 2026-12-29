// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/screens/email_auth_screen.dart';

import '../_harness/scenario_harness.dart';

void main() {
  group('account email validation', () {
    for (final email in [
      'user+sync@example.com',
      'user@example.technology',
      'user@example.com',
    ]) {
      test('accepts $email', () {
        expect(isValidAccountEmail(email), isTrue);
      });
    }

    for (final email in [
      'not-an-email',
      'user@',
      '@example.com',
      'plainaddress',
      'user@.com',
      'user@com',
    ]) {
      test('rejects $email', () {
        expect(isValidAccountEmail(email), isFalse);
      });
    }
  });

  group('EmailAuthScreen scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await renderAndAssertHealthy(
        tester,
        child: const EmailAuthScreen(),
        overrides: [...overrides, ...streamOverrides()],
        screenName: 'EmailAuthScreen',
      );
    });
  });
}
