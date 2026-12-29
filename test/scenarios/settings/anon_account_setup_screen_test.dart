// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/screens/anon_account_setup_screen.dart';

import '../_harness/scenario_harness.dart';

void main() {
  group('AnonAccountSetupScreen scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await renderAndAssertHealthy(
        tester,
        child: const AnonAccountSetupScreen(),
        overrides: [...overrides, ...streamOverrides()],
        screenName: 'AnonAccountSetupScreen',
      );
    });
  });
}
