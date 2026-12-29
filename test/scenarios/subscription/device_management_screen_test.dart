// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/subscription/presentation/screens/device_management_screen.dart';

import '../_harness/scenario_harness.dart';

void main() {
  group('DeviceManagementScreen scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await renderAndAssertHealthy(
        tester,
        child: const DeviceManagementScreen(),
        overrides: [...overrides, ...streamOverrides()],
        screenName: 'DeviceManagementScreen',
      );
    });
  });
}
