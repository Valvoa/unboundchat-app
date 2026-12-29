// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import '../../helpers/test_provider_overrides.dart';
import '../agent/runtime_activity_test_support.dart';
import '../../unit/features/agent/presentation/runtime_v2/runtime_session_fixtures.dart';
import 'package:unboundchat/core/database/tables.dart'
    show MessageStatus, MessageRole, AgentRunStatus;
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
  });

  for (final dark in [false, true]) {
    testWidgets(
      'offline runtime answer has one reason and one Retry (dark=$dark)',
      (tester) async {
        tester.view.physicalSize = const Size(412, 915);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final setup = createTestOverrides();
        final l10n = AppLocalizationsEn();
        final state = v2Timeline(
          AgentRunStatus.failed,
          reason: 'modelFailed',
          extraMetadata: {'failureCategory': 'network'},
        );
        try {
          await tester.pumpWidget(
            createTestApp(
              theme: dark ? AppTheme.dark : AppTheme.light,
              overrides: [
                ...setup.overrides,
                messageAttachmentsProvider(
                  1,
                ).overrideWithValue(const AsyncData([])),
                ...runtimeActivityOverrides(rows: [userRow(1, 'Question')]),
                agentRunTimelineProvider(
                  'run-41',
                ).overrideWithValue(AsyncData(state)),
              ],
              child: Scaffold(
                body: MessageBubble(
                  message: buildTestMessage(
                    conversationId: 7,
                    role: MessageRole.assistant,
                    status: MessageStatus.failed,
                    content: l10n.agentFailureCategoryNetwork,
                    requestMetadata:
                        '{"agentRuntimeVersion":2,"agentRunSyncId":"run-41"}',
                  ),
                  onRetry: () {},
                ),
              ),
            ),
          );
          for (var i = 0; i < 8; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          expect(find.text(l10n.agentFailureCategoryNetwork), findsOneWidget);
          expect(find.text(l10n.failedToSend), findsNothing);
          expect(find.text(l10n.retry), findsOneWidget);
          expect(find.text(l10n.noResponse), findsNothing);
          expect(find.byType(MaterialBanner), findsNothing);
          expect(
            tester.getSize(find.widgetWithText(TextButton, l10n.retry)).height,
            greaterThanOrEqualTo(44),
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(setup.db.close);
        }
      },
    );
  }
}
