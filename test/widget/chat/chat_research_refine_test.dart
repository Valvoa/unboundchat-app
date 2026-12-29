// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/fake_agent_runtime_facade.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  for (final runType in ['research', 'agent_v2']) {
    testWidgets('refining $runType in German sends the right context', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await initTestPreferences(
        values: {'last_used_model_key': testModelGpt4o.uniqueKey},
      );
      final setup = createTestOverrides(models: [testModelGpt4o]);
      final facade = FakeAgentRuntimeFacade();
      final chat = await insertTestConversation(setup.db);
      final runRepository = AgentRunRepository(setup.db);
      final run = await runRepository.createRun(
        query: 'Ursprüngliche Frage',
        title: 'Research',
        runType: runType,
        conversationId: chat.id,
      );
      await runRepository.updateRun(
        id: run.id,
        status: AgentRunStatus.completed,
        resultMarkdown: 'Alter Bericht',
      );
      final message = await insertTestMessage(
        setup.db,
        conversationId: chat.id,
        role: MessageRole.assistant,
        content: '',
        requestMetadata:
            '{"recipeBuiltInKey":"deep_research","researchLog":"Research log","agentRunSyncId":"${run.syncId}"}',
      );

      await tester.pumpWidget(
        createTestApp(
          locale: const Locale('de'),
          overrides: [
            ...setup.overrides,
            ...streamOverrides(),
            selectedModelKeyProvider.overrideWithBuild(
              (_, notifier) => testModelGpt4o.uniqueKey,
            ),
            agentRuntimeFacadeProvider.overrideWithValue(facade),
            messagesProvider(
              chat.id,
            ).overrideWith((_) => Stream.value([message])),
            liveConversationProvider(
              chat.id,
            ).overrideWith((_) => Stream.value(chat)),
          ],
          child: Scaffold(body: ChatScreen(conversationId: chat.id)),
        ),
      );
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      final l10n = lookupAppLocalizations(const Locale('de'));
      await tester.tap(find.text(l10n.research));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.drag(find.text(l10n.research), const Offset(0, -350));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.text(l10n.deepResearchRefineButton));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.enterText(find.byType(TextField).last, 'Neue Quellen');
      await tester.tap(
        find.widgetWithText(FilledButton, l10n.deepResearchRefineAction),
      );
      for (var i = 0; i < 30 && facade.sends.isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      expect(facade.sends, hasLength(1));
      final sent = facade.sends.single.text;
      if (runType == 'agent_v2') {
        expect(sent, 'Neue Quellen');
      } else {
        expect(sent, contains('Ursprüngliche Frage'));
        expect(sent, contains('Alter Bericht'));
        expect(sent, contains(l10n.agentRunFinalResult));
        expect(sent, contains('${l10n.continueButton}: Neue Quellen'));
      }
      expect(sent, isNot(contains('Continue the linked Deep Research run')));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
      await facade.dispose();
      await tester.runAsync(setup.db.close);
    });
  }
}
