// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/navigation/app_routes.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_app_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../helpers/fake_agent_runtime_facade.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

const _glm = UnifiedModel(
  id: 'z-ai/glm-5.3-flash',
  name: 'GLM 5.3 Flash',
  provider: ApiProviderType.openRouter,
  supportsTools: true,
);
const _deepseek = UnifiedModel(
  id: 'deepseek/deepseek-flash-latest',
  name: 'DeepSeek Flash',
  provider: ApiProviderType.openRouter,
  supportsTools: true,
);

class _Budget extends BudgetNotifier {
  @override
  BudgetSettings build() => BudgetSettings.defaults;

  @override
  Future<bool> shouldBlockSending() async => false;
}

Future<void> _frames(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  for (final scenario in ['leaving', 'restart', 'new chat']) {
    testWidgets('pending model survives $scenario and next send', (
      tester,
    ) async {
      final isNew = scenario == 'new chat';
      await initTestPreferences();
      final setup = createTestOverrides(models: [_glm, _deepseek]);
      final facade = FakeAgentRuntimeFacade();
      final chat = await insertTestConversation(
        setup.db,
        modelId: _glm.id,
        providerId: _glm.provider.name,
      );
      final other = await insertTestConversation(
        setup.db,
        modelId: _glm.id,
        providerId: _glm.provider.name,
      );
      await insertTestMessage(
        setup.db,
        conversationId: chat.id,
        role: MessageRole.assistant,
        content: 'MIDRUN-OK.',
        modelId: _glm.id,
      );
      var conversationId = chat.id;
      final router = GoRouter(
        initialLocation: isNew ? '/new' : '/chat/${chat.id}',
        routes: [
          GoRoute(
            path: '/new',
            builder: (_, _) =>
                ChatScreen(onConversationCreated: (id) => conversationId = id),
          ),
          GoRoute(
            path: '/',
            builder: (_, _) => const Scaffold(body: Text('Home')),
          ),
          GoRoute(
            path: '/chat/:id',
            builder: (_, state) => ChatScreen(
              key: ValueKey(state.pathParameters['id']),
              conversationId: int.parse(state.pathParameters['id']!),
            ),
          ),
          GoRoute(
            path: ModelSelectionRoute.path,
            builder: (_, state) => ModelSelectionScreen(
              selectedModelKey:
                  state.uri.queryParameters[ModelSelectionRoute.selectedParam],
            ),
          ),
        ],
      );
      ProviderContainer newScope() => ProviderContainer(
        overrides: [
          ...setup.overrides,
          ...streamOverrides(),
          conversationRepositoryProvider.overrideWithValue(
            ConversationRepositoryImpl(setup.db),
          ),
          agentRuntimeFacadeProvider.overrideWithValue(facade),
          budgetProvider.overrideWith(_Budget.new),
        ],
      );
      var scope = newScope();
      Future<void> mount() async {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: scope,
            child: MaterialApp.router(
              routerConfig: router,
              theme: AppTheme.light,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
            ),
          ),
        );
        await _frames(tester);
      }

      var cleanedUp = false;
      Future<void> cleanup() async {
        if (cleanedUp) return;
        cleanedUp = true;
        await tester.pumpWidget(const SizedBox.shrink());
        scope.dispose();
        router.dispose();
        await facade.dispose();
        final closing = setup.db.close();
        await tester.pump(const Duration(milliseconds: 1));
        await closing;
      }

      addTearDown(cleanup);
      await mount();
      await tester.tap(
        isNew
            ? find.byKey(const ValueKey('chat-model-setup-action'))
            : find.bySemanticsLabel(AppLocalizationsEn().chooseModel),
      );
      await _frames(tester);
      await tester.tap(find.text(_deepseek.name));
      await _frames(tester);
      expect(scope.read(selectedModelProvider)?.id, _deepseek.id);

      Future<void> send() async {
        await tester.enterText(find.byType(TextField).last, 'Next message');
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey(ScenarioKeys.chatSendButton)),
        );
        await _frames(tester);
        expect(facade.sends.last.model.id, _deepseek.id);
      }

      if (isNew) {
        await send();
        expect(facade.sends.single.isNewConversation, isTrue);
        expect(conversationId, facade.sends.single.conversationId);
      }

      router.go('/');
      await _frames(tester);
      expect(find.byType(ChatScreen), findsNothing);
      if (scenario == 'restart') {
        await tester.pumpWidget(const SizedBox.shrink());
        scope.dispose();
        scope = newScope();
        await mount();
      }
      router.go('/chat/${other.id}');
      await _frames(tester);
      expect(scope.read(selectedModelProvider)?.id, _glm.id);
      router.go('/chat/$conversationId');
      await _frames(tester);
      expect(scope.read(selectedModelProvider)?.id, _deepseek.id);
      expect(
        find.descendant(
          of: find.byType(ChatAppBar),
          matching: find.textContaining(_deepseek.name),
        ),
        findsOneWidget,
      );
      if (!isNew) {
        expect(
          find.descendant(
            of: find.byType(MessageBubble),
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is AssistantSenderRow && widget.modelId == _glm.id,
            ),
          ),
          findsOneWidget,
        );
      }
      await tester.tap(find.bySemanticsLabel(AppLocalizationsEn().chooseModel));
      await _frames(tester);
      expect(
        tester
            .widget<ModelSelectionScreen>(find.byType(ModelSelectionScreen))
            .selectedModelKey,
        _deepseek.uniqueKey,
      );
      router.pop();
      await _frames(tester);
      await send();
      expect(facade.sends, hasLength(isNew ? 2 : 1));
      expect(tester.takeException(), isNull);
      await cleanup();
    });
  }
}
