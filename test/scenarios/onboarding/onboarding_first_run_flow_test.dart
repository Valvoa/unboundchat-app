// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';

import '../_harness/scenario_harness.dart';

void main() {
  group('Onboarding first-run flow scenario', () {
    setUp(() async {
      await initTestPreferences(values: {'app_locale': 'en'});
    });

    testWidgets('skip opens final page, then Skip completes onboarding', (
      tester,
    ) async {
      bool completed = false;
      final (overrides: overrides, db: _) = createTestOverrides(
        onboardingCompleted: false,
      );

      await pumpScreen(
        tester,
        child: OnboardingScreen(onComplete: () => completed = true),
        overrides: [...overrides, ...streamOverrides()],
      );
      expectScreenRendered(tester, screenName: 'OnboardingScreen');

      // Skip is the top-right action. We accept English text here because
      // this is a flow test, not a copy test, and "Skip" is stable.
      final skip = find.text('Skip');
      expect(skip, findsOneWidget);
      await tester.tap(skip);
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.text('Skip'), findsOneWidget);
      expect(completed, isFalse);
      await tester.tap(find.text('Skip'));
      await tester.pump(const Duration(milliseconds: 600));
      expect(completed, isTrue, reason: 'onComplete should fire after Skip');
      await drainAnimations(tester);
    });
  });
}
