// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/navigation/app_routes.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_port_bindings.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_send_provider.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../../helpers/fake_agent_runtime_facade.dart';
import '../../../helpers/test_models.dart';
import '../../../helpers/test_provider_overrides.dart';

/// The real `/chat/new` target switch: the picker changes only the `gateway`
/// query, and [ChatScreen] replaces the model composer with the agent one.
const workAgent = HermesEngine(gatewayId: 'work');

final toAgent = const NewChatRoute(agentEngine: workAgent).location;
final toModel = const NewChatRoute().location;

Finder get modelField => find.byKey(const ValueKey(ScenarioKeys.chatInput));
Finder get agentField => find.byKey(const ValueKey('hermes-text-field'));
Finder get modelSend => find.byKey(const ValueKey(ScenarioKeys.chatSendButton));
Finder get agentSend => find.byKey(const ValueKey('hermes-send-button'));

String modelText(WidgetTester tester) =>
    tester.widget<TextField>(modelField).controller!.text;

String agentText(WidgetTester tester) =>
    tester.widget<TextField>(agentField).controller!.text;

/// The stored copy of the plain new-chat draft in the guest partition.
Future<String?> storedNewChatDraft() async =>
    (await SharedPreferences.getInstance()).getString('draft_new');

typedef NewChatTargets = ({
  void Function(String location) go,
  ValueNotifier<bool> split,
  List<String> logs,
  FakeAgentRuntimeFacade facade,
});

/// Sends what the model field holds and waits until the runtime has it.
Future<void> sendModel(
  WidgetTester tester,
  FakeAgentRuntimeFacade facade,
) async {
  await tester.tap(modelSend);
  for (var i = 0; i < 50 && facade.sends.isEmpty; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(facade.sends, hasLength(1));
}

/// A new chat that starts on a model and can switch to [workAgent] and back.
Future<void> withNewChatTargets(
  WidgetTester tester,
  Future<void> Function(NewChatTargets targets) body, {
  Future<int> Function(HermesEngine engine, String text)? start,
  HermesDraftMessageSender? sendDraft,
  HermesMediaPickerPort? picker,
  HermesVoiceRecorderPort? voiceRecorder,
}) async {
  final (:overrides, :db) = createTestOverrides(models: [testModelClaude35]);
  final facade = FakeAgentRuntimeFacade();
  final logs = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  final split = ValueNotifier(false);
  final router = GoRouter(
    initialLocation: const NewChatRoute().location,
    routes: [
      GoRoute(
        path: '/',
        builder: (_, _) => const Scaffold(body: Text('Home')),
      ),
      GoRoute(
        path: NewChatRoute.path,
        builder: (_, state) {
          final gateway = state.uri.queryParameters['gateway'];
          return Scaffold(
            body: ValueListenableBuilder(
              valueListenable: split,
              builder: (_, embedded, _) => ChatScreen(
                initialAgentEngine: gateway == null
                    ? null
                    : HermesEngine(gatewayId: gateway),
                desktopEmbedded: embedded,
              ),
            ),
          );
        },
      ),
      GoRoute(
        path: '/chat/:cid',
        builder: (_, state) =>
            Scaffold(body: Text('Chat ${state.pathParameters['cid']}')),
      ),
    ],
  );
  try {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...overrides,
          ...streamOverrides(),
          selectedModelKeyProvider.overrideWithBuild(
            (_, notifier) => testModelClaude35.uniqueKey,
          ),
          agentRuntimeFacadeProvider.overrideWithValue(facade),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
          chatEngineCatalogProvider.overrideWith(
            (_) => Stream.value(
              const ChatEngineCatalog(
                agents: [
                  ChatAgentEngine(
                    engine: workAgent,
                    label: 'Work agent',
                    availability: ConversationListAvailability.available,
                    canCreateDraft: true,
                  ),
                ],
              ),
            ),
          ),
          if (start != null)
            agentConversationStarterProvider.overrideWithValue(start),
          if (sendDraft != null)
            hermesDraftMessageSenderProvider.overrideWithValue(sendDraft),
          hermesMediaPickerProvider.overrideWithValue(picker),
          hermesVoiceRecorderProvider.overrideWithValue(voiceRecorder),
        ],
        child: MaterialApp.router(
          routerConfig: router,
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await body((go: router.go, split: split, logs: logs, facade: facade));
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    AppLogger.instance.clearSessionSink();
    router.dispose();
    split.dispose();
    await facade.dispose();
    await db.close();
  }
}
