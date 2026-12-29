// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';

import '../_harness/scenario_harness.dart';

void main() {
  group('OnboardingScreen scenario', () {
    setUp(() async {
      await initTestPreferences(values: {'app_locale': 'en'});
    });

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides(
        onboardingCompleted: false,
      );
      await renderAndAssertHealthy(
        tester,
        child: OnboardingScreen(onComplete: () {}),
        overrides: [...overrides, ...streamOverrides()],
        screenName: 'OnboardingScreen',
      );
    });
  });
}
