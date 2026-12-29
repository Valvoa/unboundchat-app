// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/projects/presentation/screens/projects_screen.dart';

import '../_harness/scenario_harness.dart';

void main() {
  group('ProjectsScreen scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await renderAndAssertHealthy(
        tester,
        child: const ProjectsScreen(),
        overrides: [...overrides, ...streamOverrides()],
        screenName: 'ProjectsScreen',
      );
    });
  });
}
