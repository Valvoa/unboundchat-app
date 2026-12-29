// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';

import '../_harness/scenario_harness.dart';

void main() {
  group('SearchScreen scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await renderAndAssertHealthy(
        tester,
        child: const SearchScreen(),
        overrides: [...overrides, ...streamOverrides()],
        screenName: 'SearchScreen',
      );
    });
  });
}
