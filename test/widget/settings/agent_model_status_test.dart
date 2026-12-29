// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_model_access_page.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/model_access_fake.dart';
import '../hermes/model_access_wiring_test.dart' show pumpModelPage;

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final failure in [
    AgentCredentialsFailure.remoteFailed,
    AgentCredentialsFailure.timedOut,
  ]) {
    testWidgets('status $failure shows unavailable with Retry, never empty', (
      tester,
    ) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fake = FakeModelCredentials()..failure = failure;
      await pumpModelPage(tester, fake);
      expect(find.text("Couldn't load this section"), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('hermes-model-access-empty')),
        findsNothing,
      );
      expect(
        logs,
        contains(
          allOf(
            contains('operation=model_access_status'),
            contains(
              failure == AgentCredentialsFailure.timedOut
                  ? 'errorCode=provider_timeout'
                  : 'errorCode=agent_credentials_remote_failed',
            ),
            contains(
              failure == AgentCredentialsFailure.timedOut
                  ? 'reason=timed_out'
                  : 'reason=remote_failed',
            ),
            contains(
              failure == AgentCredentialsFailure.timedOut
                  ? 'event=api.agent_credentials.timed_out'
                  : 'event=api.agent_credentials.failed',
            ),
          ),
        ),
      );
      fake.failure = null;
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(find.text('OpenRouter'), findsOneWidget);
      expect(find.text('Retry'), findsNothing);
      expect(find.byType(HermesModelAccessPage), findsOneWidget);
    });
  }
}
