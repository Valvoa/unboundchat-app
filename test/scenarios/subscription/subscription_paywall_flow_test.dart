// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/subscription/presentation/screens/subscription_screen.dart';

import '../_harness/scenario_harness.dart';

void main() {
  group('Subscription paywall flow scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('paywall renders for free-tier user', (tester) async {
      // createTestOverrides already configures the free-tier defaults
      // (isProProvider=false, subscriptionStatusProvider=free). The
      // paywall view path is the default; we just verify it renders.
      final (overrides: overrides, db: _) = createTestOverrides();
      await renderAndAssertHealthy(
        tester,
        child: const SubscriptionScreen(),
        overrides: [...overrides, ...streamOverrides()],
        screenName: 'SubscriptionScreen paywall',
      );
    });
  });
}
