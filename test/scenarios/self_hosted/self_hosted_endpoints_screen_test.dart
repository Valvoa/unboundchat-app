// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/self_hosted/presentation/screens/self_hosted_endpoints_screen.dart';

import '../_harness/scenario_harness.dart';

void main() {
  group('SelfHostedEndpointsScreen scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await renderAndAssertHealthy(
        tester,
        child: const SelfHostedEndpointsScreen(),
        overrides: [...overrides, ...streamOverrides()],
        screenName: 'SelfHostedEndpointsScreen',
      );
    });
  });
}
