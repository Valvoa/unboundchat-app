// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart' show AgentRunStatus;
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_keys.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_section.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_provider.dart';

import '../../unit/features/agent/presentation/runtime_v2/runtime_session_fixtures.dart';
import '../../widget/agent/runtime_activity_test_support.dart';
import '../_harness/scenario_harness.dart';

void main() {
  group('Agent runtime v2 resume scenario', () {
    setUp(() async => initTestPreferences());

    testWidgets('a failed turn explains why it stopped', (tester) async {
      final (:overrides, :db) = createTestOverrides();
      try {
        await pumpScreen(
          tester,
          child: Scaffold(
            body: RuntimeActivitySection(
              state: v2Timeline(AgentRunStatus.failed, reason: 'modelFailed'),
              onOpenDetails: () {},
            ),
          ),
          overrides: [
            ...overrides,
            aiTransferConsentApplePlatformProvider.overrideWithValue(false),
            ...runtimeActivityOverrides(rows: [userRow(1, 'Plan a trip')]),
          ],
        );
        expectScreenRendered(tester, screenName: 'Failed agent turn');
        expect(
          find.textContaining("The model didn't respond, even after retrying."),
          findsOneWidget,
        );
        await drainAnimations(tester);
      } finally {
        await db.close();
      }
    });

    testWidgets('an interrupted turn resumes only after the user taps Resume', (
      tester,
    ) async {
      final (:overrides, :db) = createTestOverrides();
      final facade = FakeRuntimeFacade();
      try {
        await pumpScreen(
          tester,
          child: Scaffold(
            body: RuntimeActivitySection(
              state: v2Timeline(AgentRunStatus.failed, reason: 'interrupted'),
              onOpenDetails: () {},
            ),
          ),
          overrides: [
            ...overrides,
            aiTransferConsentApplePlatformProvider.overrideWithValue(false),
            ...runtimeActivityOverrides(
              rows: [userRow(1, 'Plan a trip')],
              resumable: 'run-41',
              facade: facade,
            ),
          ],
        );
        expectScreenRendered(tester, screenName: 'Interrupted agent turn');
        expect(facade.resumed, isEmpty);
        expect(
          find.textContaining('Nothing runs again unless you resume.'),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const ValueKey(RuntimeActivityKeys.resume)),
        );
        await tester.pump();
        await tester.pump();
        expect(facade.resumed, [7]);
        await drainAnimations(tester);
      } finally {
        await db.close();
      }
    });
  });
}
