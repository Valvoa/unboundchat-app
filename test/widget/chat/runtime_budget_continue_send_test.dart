// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';

import '../../helpers/fake_agent_runtime_facade.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../unit/features/agent/presentation/runtime_v2/runtime_session_fixtures.dart';
import '../agent/runtime_activity_test_support.dart';

void main() {
  for (final reason in ['budgetExhausted', 'watchdogSettled']) {
    testWidgets('$reason Continue uses ChatSender and keeps the draft', (
      tester,
    ) async {
      await initTestPreferences(
        values: {'last_used_model_key': testModelGpt4o.uniqueKey},
      );
      PlatformUI.debugIsDesktopOverride = true;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      await tester.binding.setSurfaceSize(const Size(1200, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final fixture = createTestOverrides();
      addTearDown(fixture.db.close);
      final facade = FakeAgentRuntimeFacade();
      addTearDown(facade.dispose);
      final conversation = (await tester.runAsync(
        () => insertTestConversation(fixture.db),
      ))!;
      await tester.runAsync(
        () => insertTestMessage(
          fixture.db,
          conversationId: conversation.id,
          role: MessageRole.assistant,
          content: 'A partial answer.',
          requestMetadata:
              '{"agentRuntimeVersion":2,"agentRunSyncId":"run-41"}',
        ),
      );
      final old = v2Timeline(AgentRunStatus.completed, reason: reason);
      final state = AgentRunTimelineState(
        syncId: old.syncId,
        status: old.status,
        statusReason: reason,
        run: old.run!.copyWith(conversationId: Value(conversation.id)),
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...fixture.overrides,
            ...streamOverrides(settled: true),
            ...runtimeActivityOverrides(rows: const [], facade: facade),
            agentRunTimelineProvider(
              'run-41',
            ).overrideWithValue(AsyncData(state)),
            selectedModelKeyProvider.overrideWithBuild(
              (ref, notifier) => testModelGpt4o.uniqueKey,
            ),
          ],
          child: Scaffold(
            body: ChatScreen(
              conversationId: conversation.id,
              desktopEmbedded: true,
            ),
          ),
        ),
      );
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ChatScreen)),
      );
      container.read(selectedModelKeyProvider.notifier).state =
          testModelGpt4o.uniqueKey;
      await tester.pump();
      final input = find.byKey(const ValueKey(ScenarioKeys.chatInput));
      await tester.enterText(input, 'Keep my unsent draft');
      await tester.pump();
      expect(find.text('Continue'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('Continue')).dy,
        greaterThan(
          tester
              .getBottomLeft(
                find.textContaining('A partial answer.', findRichText: true),
              )
              .dy,
        ),
      );
      await tester.ensureVisible(find.text('Continue'));
      await tester.tap(find.text('Continue'));
      for (var i = 0; i < 30 && facade.sends.isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(facade.sends, hasLength(1));
      expect(facade.sends.single.text, 'Continue');
      expect(facade.sends.single.conversationId, conversation.id);
      expect(facade.sends.single.isNewConversation, isFalse);
      expect(
        tester.widget<TextField>(input).controller!.text,
        'Keep my unsent draft',
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
    });
  }
}
