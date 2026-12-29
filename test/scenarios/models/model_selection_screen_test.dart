// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';

import '../_harness/scenario_harness.dart';

void main() {
  group('ModelSelectionScreen scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await renderAndAssertHealthy(
        tester,
        child: const ModelSelectionScreen(),
        overrides: [...overrides, ...streamOverrides()],
        screenName: 'ModelSelectionScreen',
      );
    });
  });
}
