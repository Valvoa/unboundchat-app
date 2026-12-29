// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_picker_agents.dart';
import '../../../helpers/test_provider_overrides.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/navigation/app_routes.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_app_bar.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_port_bindings.dart';
import 'package:unboundchat/features/chat/presentation/screens/new_agent_chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_header.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';

import '../../../helpers/test_app.dart';
import '../../../helpers/test_models.dart';

const home = HermesEngine(gatewayId: 'home');
const work = HermesEngine(gatewayId: 'work');

class Engines implements ChatEnginePort {
  Engines({
    this.current,
    this.catalogState = ChatEngineCatalogState.ready,
    this.unsaved = false,
    this.failSelection = false,
    this.unconfirmed = false,
  });
  final bool unsaved;
  final bool failSelection;
  final bool unconfirmed;
  int catalogReads = 0;
  final EngineRef? current;
  final ChatEngineCatalogState catalogState;
  final created = <EngineRef>[];
  final savedHistory = <int, String>{7: 'Old private transcript'};
  @override
  Stream<ChatEngineCatalog> watchCatalog() {
    catalogReads++;
    return Stream.value(
      ChatEngineCatalog(
        state: catalogState,
        agents: [
          for (final engine in [home, work])
            ChatAgentEngine(
              engine: engine,
              label: engine == home ? 'Home agent' : 'Work agent',
              availability: ConversationListAvailability.available,
              canCreateDraft: true,
            ),
        ],
      ),
    );
  }

  @override
  Future<EngineRef?> engineForConversation(int id) async => current;
  @override
  Future<EngineDraftResult> createDraft(EngineRef engine) async {
    created.add(engine);
    if (failSelection) throw StateError('private selection details');
    if (unconfirmed) return const EngineDraftResult.unconfirmed();
    if (unsaved) return EngineDraftResult.agent(engine as HermesEngine);
    return const EngineDraftResult.created(99);
  }
}

class Launch extends ConsumerWidget {
  const Launch({this.existingId, super.key});
  final int? existingId;
  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
    body: TextButton(
      onPressed: () =>
          openChatEnginePicker(context, ref, conversationId: existingId),
      child: const Text('Open engines'),
    ),
  );
}

Future<({GoRouter router, ProviderContainer scope})> mount(
  WidgetTester tester,
  Engines port, {
  int? existingId,
  List<Override> overrides = const [],
  Future<int> Function(HermesEngine, String)? starter,
}) async {
  final router = GoRouter(
    routes: [
      GoRoute(
        path: '/',
        builder: (_, _) => Launch(existingId: existingId),
      ),
      GoRoute(
        path: NewChatRoute.path,
        builder: (_, state) {
          final gateway = state.uri.queryParameters['gateway'];
          return gateway == null
              ? const Scaffold(body: Text('New model chat'))
              : NewAgentChatScreen(
                  key: ValueKey(gateway),
                  engine: HermesEngine(gatewayId: gateway),
                );
        },
      ),
      GoRoute(
        path: '/chat/:cid',
        builder: (_, state) =>
            Scaffold(body: Text('Chat ${state.pathParameters['cid']}')),
      ),
      GoRoute(
        path: ModelSelectionRoute.path,
        builder: (context, state) => ModelSelectionScreen(
          includeAgents:
              state.uri.queryParameters[ModelSelectionRoute.agentsParam] ==
              'true',
        ),
      ),
    ],
  );
  final setup = createTestOverrides();
  addTearDown(setup.db.close);
  final scope = ProviderContainer(
    overrides: [
      ...setup.overrides,
      ...overrides,
      chatEnginePortProvider.overrideWithValue(port),
      if (starter != null)
        agentConversationStarterProvider.overrideWithValue(starter),
    ],
  );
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
  await tester.tap(find.text('Open engines'));
  await tester.pumpAndSettle();
  return (router: router, scope: scope);
}

void main() {
  late List<String> errorLogs;
  setUp(() {
    errorLogs = [];
    AppLogger.instance.installSessionSink(errorLogs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  setUp(initTestPreferences);
  testWidgets('picker hands a live agent to a new chat and first Send', (
    tester,
  ) async {
    final port = Engines(unsaved: true);
    var saves = 0;
    final mounted = await mount(
      tester,
      port,
      starter: (engine, text) async {
        expect(engine, work);
        expect(text, 'First message');
        saves++;
        return 99;
      },
    );
    await tester.tap(find.text('Agents').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Work agent'));
    await tester.pumpAndSettle();
    expect(find.byType(NewAgentChatScreen), findsOneWidget);
    expect(find.text('Work agent'), findsOneWidget);
    expect(find.text('Unavailable'), findsNothing);
    expect(
      tester.widget<HermesChatHeader>(find.byType(HermesChatHeader)).connected,
      isTrue,
    );
    expect(
      tester.widget<HermesChatInput>(find.byType(HermesChatInput)).enabled,
      isTrue,
    );
    expect(
      port.catalogReads,
      1,
      reason: 'The live catalog must survive route handoff.',
    );
    expect(saves, 0);
    await tester.enterText(find.byType(EditableText), 'First message');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
    await tester.pumpAndSettle();
    expect(find.text('Chat 99'), findsOneWidget);
    expect(saves, 1);
    for (final event in [
      'model.agent_selection.started',
      'model.agent_selection.ok',
      'chat.agent_composer.started',
      'chat.agent_composer.observed',
      'chat.agent_creation.started',
      'chat.agent_creation.ok',
    ]) {
      expect(errorLogs.join(), contains('event=$event'));
    }
    expect(errorLogs.join(), isNot(contains('First message')));
    await tester.pumpWidget(const SizedBox.shrink());
    mounted.router.dispose();
    mounted.scope.dispose();
  });

  testWidgets('an unsaved agent chat can switch back to a model', (
    tester,
  ) async {
    final port = Engines(unsaved: true);
    final mounted = await mount(tester, port);
    await tester.tap(find.text('Agents').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Work agent'));
    await tester.pumpAndSettle();
    expect(find.byType(NewAgentChatScreen), findsOneWidget);
    await tester.tap(find.text('Work agent'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('GPT-4o'),
      160,
      scrollable: find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .last,
    );
    await tester.tap(find.text('GPT-4o').first);
    await tester.pumpAndSettle();
    expect(find.text('New model chat'), findsOneWidget);
    expect(find.byType(NewAgentChatScreen), findsNothing);
    expect(mounted.scope.read(selectedModelProvider)?.id, testModelGpt4o.id);
    expect(port.created, [work]);
    expect(port.savedHistory[7], 'Old private transcript');
    await tester.pumpWidget(const SizedBox.shrink());
    mounted.router.dispose();
    mounted.scope.dispose();
  });

  testWidgets('choosing the current gateway opens a fresh unsaved chat', (
    tester,
  ) async {
    final port = Engines(current: home, unsaved: true);
    final mounted = await mount(tester, port, existingId: 7);
    await tester.tap(find.text('Agents').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Home agent'));
    await tester.pumpAndSettle();
    expect(port.created, [home]);
    expect(port.savedHistory, {7: 'Old private transcript'});
    expect(find.byType(NewAgentChatScreen), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    mounted.router.dispose();
    mounted.scope.dispose();
  });

  testWidgets('agent selection failure writes a safe event', (tester) async {
    final port = Engines(failSelection: true);
    final mounted = await mount(tester, port);
    await tester.tap(find.text('Agents').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Work agent'));
    await tester.pumpAndSettle();
    expect(errorLogs.join(), contains('event=model.agent_selection.failed'));
    expect(errorLogs.join(), contains('errorCode=agent_selection_unavailable'));
    expect(errorLogs.join(), isNot(contains('private selection details')));
    await tester.pumpWidget(const SizedBox.shrink());
    mounted.router.dispose();
    mounted.scope.dispose();
  });

  for (final stale in [false, true]) {
    testWidgets(
      'unconfirmed/stale selection is logged and does not open a chat: stale=$stale',
      (tester) async {
        final port = Engines(
          unconfirmed: !stale,
          catalogState: stale
              ? ChatEngineCatalogState.unavailable
              : ChatEngineCatalogState.ready,
        );
        final mounted = await mount(tester, port);
        if (stale) {
          // A choice can settle after the gateway has gone unavailable.
          mounted.router.pop(work);
        } else {
          await tester.tap(find.text('Agents').first);
          await tester.pumpAndSettle();
          await tester.tap(find.text('Work agent'));
        }
        await tester.pumpAndSettle();
        expect(find.text('Chat 99'), findsNothing);
        expect(
          errorLogs.join(),
          contains('event=model.agent_selection.blocked'),
        );
        expect(
          errorLogs.join(),
          contains('errorCode=agent_selection_unavailable'),
        );
        expect(
          errorLogs.join(),
          isNot(contains('event=model.agent_selection.ok')),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        mounted.router.dispose();
        mounted.scope.dispose();
      },
    );
  }

  testWidgets('a missing saved engine is logged before the picker opens', (
    tester,
  ) async {
    final mounted = await mount(tester, Engines(), existingId: 7);
    expect(find.byType(ModelSelectionScreen), findsNothing);
    expect(errorLogs.join(), contains('event=model.agent_selection.blocked'));
    expect(errorLogs.join(), contains('operation=engine_lookup'));
    expect(errorLogs.join(), contains('errorCode=agent_selection_unavailable'));
    await tester.pumpWidget(const SizedBox.shrink());
    mounted.router.dispose();
    mounted.scope.dispose();
  });

  testWidgets('live engine failure writes a safe event', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          chatEngineCatalogProvider.overrideWithValue(
            AsyncError(
              StateError('private gateway labels'),
              StackTrace.current,
            ),
          ),
          boundedChatEngineCatalogProvider.overrideWith(
            (_) async => throw StateError('read failed'),
          ),
        ],
        child: Scaffold(
          body: ModelPickerAgents(searchQuery: '', onSelected: (_) {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      errorLogs,
      contains(
        allOf(
          contains('event=model.engine_catalog_load.failed'),
          contains('errorType=StateError'),
          contains('errorCode=async_read_failed'),
        ),
      ),
    );
    expect(errorLogs.join(), isNot(contains('private gateway labels')));
  });
  testWidgets('cold New Chat waits for saved agents before model admission', (
    tester,
  ) async {
    final catalog = Completer<ChatEngineCatalog>();
    bool? hasAgents;
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          chatEngineCatalogProvider.overrideWith(
            (ref) => Stream.fromFuture(catalog.future),
          ),
        ],
        child: Consumer(
          builder: (context, ref, _) => Scaffold(
            body: TextButton(
              onPressed: () async {
                hasAgents = await hasSavedChatAgentEngines(ref);
              },
              child: const Text('New chat'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('New chat'));
    await tester.pump();
    expect(hasAgents, isNull);
    catalog.complete(
      const ChatEngineCatalog(
        agents: [
          ChatAgentEngine(
            engine: home,
            label: 'Home',
            availability: ConversationListAvailability.unknown,
            canCreateDraft: false,
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(hasAgents, true);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final current in <EngineRef?>[
    null,
    const ByokEngine(providerId: 'openAi', modelId: 'old'),
    home,
  ]) {
    testWidgets(
      'agent selection saves a draft from $current and keeps history',
      (tester) async {
        final port = Engines(current: current);
        final mounted = await mount(
          tester,
          port,
          existingId: current == null ? null : 7,
        );
        await tester.tap(find.text('Agents').first);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Work agent'));
        await tester.pumpAndSettle();
        expect(port.created, [work]);
        expect(port.savedHistory, {7: 'Old private transcript'});
        expect(find.text('Chat 99'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        mounted.router.dispose();
        mounted.scope.dispose();
      },
    );
  }
  testWidgets(
    'Hermes to model creates a new chat, preserves the old transcript',
    (tester) async {
      final port = Engines(current: home);
      final mounted = await mount(tester, port, existingId: 7);
      await tester.scrollUntilVisible(
        find.text('GPT-4o'),
        160,
        scrollable: find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .last,
      );
      await tester.tap(find.text('GPT-4o').first);
      await tester.pumpAndSettle();
      expect(port.created, [
        ByokEngine(
          providerId: testModelGpt4o.provider.name,
          modelId: testModelGpt4o.id,
        ),
      ]);
      expect(port.savedHistory[7], 'Old private transcript');
      expect(find.text('Chat 99'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      mounted.router.dispose();
      mounted.scope.dispose();
    },
  );
  testWidgets('signed-out catalog does not admit draft creation', (
    tester,
  ) async {
    final port = Engines(catalogState: ChatEngineCatalogState.signedOut);
    final mounted = await mount(tester, port);
    await tester.tap(find.text('Agents').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Work agent'));
    await tester.pumpAndSettle();
    expect(port.created, isEmpty);
    expect(find.text('Work agent'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    mounted.router.dispose();
    mounted.scope.dispose();
  });
  testWidgets('account away-and-back retires an open engine picker', (
    tester,
  ) async {
    final port = Engines();
    final mounted = await mount(tester, port);
    final identity = mounted.scope.read(localDataIdentityProvider.notifier);
    identity.setForTesting(LocalDataIdentity.authenticated('synthetic-other'));
    await tester.pump();
    identity.setForTesting(const LocalDataIdentity.guest());
    await tester.pump();
    await tester.tap(find.text('Agents').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Home agent'));
    await tester.pumpAndSettle();
    expect(port.created, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    mounted.router.dispose();
    mounted.scope.dispose();
  });
}
