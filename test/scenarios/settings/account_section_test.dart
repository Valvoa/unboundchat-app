// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/account_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

import '../../helpers/deployment_fixtures.dart';
import '../_harness/scenario_harness.dart';

const _separateAccountExplanation =
    'Creating an email account makes a separate account. This anonymous '
    'account and its data remain accessible with your recovery phrase on this '
    'or another device.';

void main() {
  group('AccountSection anonymous account messaging', () {
    setUp(() async {
      // The subscription tile needs a RevenueCat-enabled profile, so select
      // the production cloud profile here to make it independent of run defines.
      BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
      await initTestPreferences();
    });
    tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

    for (final authenticated in [false, true]) {
      testWidgets(
        'settled unknown subscription is actionable authenticated=$authenticated',
        (tester) async {
          await pumpScreen(
            tester,
            child: const AccountSection(),
            overrides: [
              isSyncAuthenticatedProvider.overrideWithValue(authenticated),
              isAnonymousSyncAccountProvider.overrideWithValue(false),
              subscriptionStatusProvider.overrideWith(
                (_) => Stream.value(SubscriptionStatus.free()),
              ),
            ],
          );

          expect(
            find.text(
              authenticated
                  ? 'Subscription details are not available yet. Connect to the internet and try again.'
                  : 'Sign in to subscribe',
            ),
            findsOneWidget,
          );
          expect(find.byType(CircularProgressIndicator), findsNothing);
          expect(find.text('Free Plan'), findsNothing);
          final row = tester.widget<SettingsRow>(
            find.ancestor(
              of: find.text('Subscription'),
              matching: find.byType(SettingsRow),
            ),
          );
          expect(row.onTap, isNotNull);
          await drainAnimations(tester);
        },
      );
    }

    testWidgets('shows the separate-account warning for anonymous accounts', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await pumpScreen(
        tester,
        child: const AccountSection(),
        overrides: [
          ...overrides,
          ...streamOverrides(),
          isAnonymousSyncAccountProvider.overrideWithValue(true),
        ],
      );

      expect(find.text(_separateAccountExplanation), findsOneWidget);
      await drainAnimations(tester);
    });

    testWidgets('hides the separate-account warning for email accounts', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await pumpScreen(
        tester,
        child: const AccountSection(),
        overrides: [
          ...overrides,
          ...streamOverrides(),
          isAnonymousSyncAccountProvider.overrideWithValue(false),
        ],
      );

      expect(find.text(_separateAccountExplanation), findsNothing);
      await drainAnimations(tester);
    });

    testWidgets(
      'subscription error stays navigable without claiming the free plan',
      (tester) async {
        final emittedLines = <String>[];
        AppLogger.instance.installSessionSink(emittedLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final error = StateError('subscription status unavailable');
        final stackTrace = StackTrace.current;

        await pumpScreen(
          tester,
          child: const AccountSection(),
          overrides: [
            isAnonymousSyncAccountProvider.overrideWithValue(false),
            subscriptionStatusProvider.overrideWith(
              (_) => Stream<SubscriptionStatus>.error(error, stackTrace),
            ),
          ],
        );

        expect(find.text('Error checking status'), findsOneWidget);
        expect(find.text('Free Plan'), findsNothing);
        final sectionLines = emittedLines
            .where(
              (line) =>
                  line.contains('event=ui.render_section.degraded') &&
                  line.contains('section=settings_subscription_tile'),
            )
            .toList();
        expect(sectionLines, hasLength(1));
        expect(
          sectionLines.single,
          contains('degradedBecause=plan_unknown_must_not_claim_free_plan'),
        );
        await drainAnimations(tester);
      },
    );
  });
}
