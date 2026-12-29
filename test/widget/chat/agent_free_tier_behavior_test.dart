// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/presentation/widgets/chat_key_setup_strip.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/agent_free_tier_fixtures.dart';

void main() {
  setUp(() => AppConfig.debugApplePureByokOverride = false);
  tearDown(() => AppConfig.debugApplePureByokOverride = null);

  testWidgets(
    'pending saved-agent read matches the existing keyless guest pending frames',
    (tester) async {
      final frames = <List<Object?>>[];
      final localRead = Completer<bool>();
      final quotaRead = Completer<FreeTierStatus>();
      final catalogRead = Completer<ChatEngineCatalog>();
      // Today's pending state waits on quota; the new pending state waits on
      // the local read instead. Compare the same first frames of the real screen.
      for (final pendingLocal in [false, true]) {
        await initTestPreferences(
          values: {'last_used_model_key': testModelGpt4o.uniqueKey},
        );
        final setup = createTestOverrides(hasApiKey: false);
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...setup.overrides.where(
                (entry) =>
                    entry.origin != isFreeTierModeProvider &&
                    entry.origin != freeTierStatusProvider,
              ),
              ...streamOverrides(settled: true),
              asyncOpenRouterServiceProvider.overrideWith((_) async => null),
              savedFreeTierAgentPresenceProvider.overrideWith(
                (_) => pendingLocal ? localRead.future : Future.value(false),
              ),
              chatEngineCatalogProvider.overrideWith(
                (_) => Stream.fromFuture(catalogRead.future),
              ),
              freeTierStatusProvider.overrideWith(
                (_) => pendingLocal
                    ? Future.value(FreeTierStatus.zero())
                    : quotaRead.future,
              ),
              cachedAgentProfilesProvider.overrideWithValue(const {}),
              entitlementAccessProvider.overrideWithValue(
                const EntitlementAccessState(
                  pro: EntitlementDecision.denied,
                  sync: EntitlementDecision.denied,
                ),
              ),
            ],
            child: const ChatScreen(),
          ),
        );
        final observed = <Object?>[];
        for (var frame = 0; frame < 3; frame++) {
          if (frame > 0) await tester.pump(const Duration(milliseconds: 16));
          final l = AppLocalizationsEn();
          expect(find.byType(ChatKeySetupStrip), findsNothing);
          expect(find.text(l.freeTierOffWithAgent), findsNothing);
          expect(find.text(l.setUpApiKey), findsNothing);
          expect(find.text(l.apiKeyRequiredDescription), findsNothing);
          final input = tester.widget<ChatInput>(find.byType(ChatInput));
          observed.add([
            tester
                .widgetList<Text>(find.byType(Text))
                .map((t) => t.data)
                .toList(),
            input.enabled,
            input.isLoading,
            input.modelSelected,
          ]);
        }
        final c = ProviderScope.containerOf(
          tester.element(find.byType(ChatScreen)),
        );
        expect(c.read(isFreeTierModeProvider).isLoading, isTrue);
        if (pendingLocal) {
          expect(c.read(savedFreeTierAgentPresenceProvider).isLoading, isTrue);
        }
        frames.add(observed);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(setup.db.close);
        await tester.pump(const Duration(milliseconds: 1));
      }
      expect(frames.last, frames.first);
      expect(localRead.isCompleted, isFalse);
    },
  );

  testWidgets(
    'last agent removal restores the unchanged four-message counter',
    (tester) async {
      await initTestPreferences(
        values: {'last_used_model_key': testModelGpt4o.uniqueKey},
      );
      final setup = createTestOverrides(
        hasApiKey: false,
        freeTierStatus: const FreeTierStatus(
          messagesUsed: 6,
          costUsd: 0,
          isExhausted: false,
        ),
      );
      final catalog = StreamController<ChatEngineCatalog>();
      catalog.add(agents);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...setup.overrides.where(
              (entry) => entry.origin != isFreeTierModeProvider,
            ),
            ...streamOverrides(settled: true),
            asyncOpenRouterServiceProvider.overrideWith((_) async => null),
            chatEngineCatalogProvider.overrideWith((_) => catalog.stream),
            savedFreeTierAgentPresenceProvider.overrideWith((_) async => true),
            cachedAgentProfilesProvider.overrideWithValue(const {}),
            entitlementAccessProvider.overrideWithValue(
              const EntitlementAccessState(
                pro: EntitlementDecision.denied,
                sync: EntitlementDecision.denied,
              ),
            ),
          ],
          child: const ChatScreen(),
        ),
      );
      await tester.pumpAndSettle();
      final l = AppLocalizationsEn();
      expect(find.text(l.freeTierOffWithAgent), findsOneWidget);
      expect(find.text(l.freeMessagesRemaining(4)), findsNothing);
      catalog.add(const ChatEngineCatalog(agents: []));
      await tester.pumpAndSettle();
      expect(find.text(l.freeTierOffWithAgent), findsNothing);
      expect(find.text(l.freeMessagesRemaining(4)), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(catalog.close);
      await tester.runAsync(setup.db.close);
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets(
    'agent prevents exhaustion dialog after a completed old free stream',
    (tester) async {
      await initTestPreferences(
        values: {'last_used_model_key': testModelGpt4o.uniqueKey},
      );
      final streaming = MockChatStreamingService();
      final setup = createTestOverrides(
        hasApiKey: false,
        chatStreamingService: streaming,
      );
      final conversation = await insertTestConversation(
        setup.db,
        modelId: testModelGpt4o.id,
        providerId: 'openRouter',
      );
      final session = StreamingSession(
        conversationId: conversation.id,
        assistantMessageId: 1,
        model: testModelGpt4o,
      );
      when(() => streaming.getSession(conversation.id)).thenReturn(session);
      var quotaReads = 0;
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...setup.overrides.where(
              (entry) =>
                  entry.origin != isFreeTierModeProvider &&
                  entry.origin != freeTierStatusProvider,
            ),
            ...streamOverrides(settled: true),
            asyncOpenRouterServiceProvider.overrideWith((_) async => null),
            freeTierStatusProvider.overrideWith((_) async {
              quotaReads++;
              return FreeTierStatus.exhausted();
            }),
            chatEngineCatalogProvider.overrideWith((_) => Stream.value(agents)),
            savedFreeTierAgentPresenceProvider.overrideWith((_) async => true),
            cachedAgentProfilesProvider.overrideWithValue(const {}),
            entitlementAccessProvider.overrideWithValue(
              const EntitlementAccessState(
                pro: EntitlementDecision.denied,
                sync: EntitlementDecision.denied,
              ),
            ),
          ],
          child: ChatScreen(conversationId: conversation.id),
        ),
      );
      await pumpFrames(tester);
      final before = quotaReads;
      session.updateStatus(StreamingStatus.completed);
      await pumpFrames(tester);
      expect(find.byType(AlertDialog), findsNothing);
      expect(quotaReads, before);
      await tester.pumpWidget(const SizedBox.shrink());
      session.dispose();
      await tester.runAsync(setup.db.close);
      await tester.pump(const Duration(milliseconds: 1));
    },
  );
  testWidgets(
    'old free chat keeps agent guidance and refuses send with an empty catalog',
    (tester) async {
      await initTestPreferences();
      final setup = createTestOverrides(hasApiKey: false, models: const []);
      final conversation = await insertTestConversation(
        setup.db,
        modelId: testModelGpt4o.id,
        providerId: 'openRouter',
      );
      final network = MockOpenRouterService();
      when(() => network.isFreeTier).thenReturn(true);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...setup.overrides.where(
              (entry) => entry.origin != isFreeTierModeProvider,
            ),
            ...streamOverrides(settled: true),
            asyncOpenRouterServiceProvider.overrideWith((_) async => network),
            chatEngineCatalogProvider.overrideWith((_) => Stream.value(agents)),
            savedFreeTierAgentPresenceProvider.overrideWith((_) async => true),
            cachedAgentProfilesProvider.overrideWithValue(const {}),
            entitlementAccessProvider.overrideWithValue(
              const EntitlementAccessState(
                pro: EntitlementDecision.denied,
                sync: EntitlementDecision.denied,
              ),
            ),
          ],
          child: ChatScreen(conversationId: conversation.id),
        ),
      );
      await tester.pumpAndSettle();
      final l = AppLocalizationsEn();
      expect(find.text(l.freeTierOffWithAgent), findsOneWidget);
      final input = tester.widget<ChatInput>(find.byType(ChatInput));
      expect(input.enabled, isTrue);
      clearInteractions(network);
      final lines = <String>[];
      final previousPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) {
        if (message != null) lines.add(message);
      };
      try {
        expect(await input.onSend('SECRET_PROMPT', const []), isFalse);
      } finally {
        debugPrint = previousPrint;
      }
      final event = lines.singleWhere(
        (line) =>
            line.contains('event=auth.free_tier_status.trace') &&
            line.contains('phase=send_admission'),
      );
      expect(event, contains('reason=agent_connected'));
      expect(event, isNot(contains('SECRET_PROMPT')));
      expect(event, isNot(contains(agents.agents.first.label)));
      verifyZeroInteractions(network);
      await tester.pumpAndSettle();
      expect(find.text(l.freeTierOffWithAgent), findsNWidgets(2));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(setup.db.close);
      await tester.pump(const Duration(milliseconds: 1));
    },
  );
}
