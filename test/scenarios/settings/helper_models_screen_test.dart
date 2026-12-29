// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/screens/helper_models_screen.dart';

import '../_harness/scenario_harness.dart';

void main() {
  group('HelperModelsScreen scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await renderAndAssertHealthy(
        tester,
        child: const HelperModelsScreen(),
        overrides: [...overrides, ...streamOverrides()],
        screenName: 'HelperModelsScreen',
      );
    });
  });
}
