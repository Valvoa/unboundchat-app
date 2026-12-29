// SPDX-License-Identifier: MIT
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/utils/log_ref.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_port_bindings.dart';
import 'package:unboundchat/features/chat/presentation/screens/new_agent_chat_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_header.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';

import '../../../helpers/test_app.dart';

const engine = HermesEngine(
  gatewayId: 'gw-byoc-0123456789abcdef0123456789abcdef',
);

void main() {
  // Typed text is kept as the shared new-chat draft in preferences.
  setUp(initTestPreferences);

  testWidgets('chosen available agent is ready without choosing again', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
          chatEngineCatalogProvider.overrideWith(
            (_) => Stream.value(
              const ChatEngineCatalog(
                agents: [
                  ChatAgentEngine(
                    engine: engine,
                    label: 'Garden agent',
                    availability: ConversationListAvailability.available,
                    canCreateDraft: true,
                  ),
                ],
              ),
            ),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const NewAgentChatScreen(engine: engine),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Garden agent'), findsOneWidget);
    expect(
      tester.widget<HermesChatInput>(find.byType(HermesChatInput)).enabled,
      isTrue,
    );
    expect(
      tester.widget<HermesChatHeader>(find.byType(HermesChatHeader)).connected,
      isTrue,
    );
    expect(
      find.text('Choose an agent or a model to start a chat.'),
      findsNothing,
    );
    expect(find.text('Unavailable'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('offline header shares the banner truth without disabling send', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          networkStatusProvider.overrideWithValue(NetworkStatus.offline),
          chatEngineCatalogProvider.overrideWith(
            (_) => Stream.value(
              const ChatEngineCatalog(
                agents: [
                  ChatAgentEngine(
                    engine: engine,
                    label: 'Agent',
                    availability: ConversationListAvailability.available,
                    canCreateDraft: true,
                  ),
                ],
              ),
            ),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const NewAgentChatScreen(engine: engine),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text(lookupAppLocalizations(const Locale('en')).notConnected),
      findsOneWidget,
    );
    expect(
      tester.widget<HermesChatInput>(find.byType(HermesChatInput)).enabled,
      isTrue,
    );
    await tester.pumpWidget(const SizedBox());
  });

  for (final synchronous in [false, true, null]) {
    testWidgets(
      'first save failure is logged and keeps the draft: sync=$synchronous',
      (tester) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              networkStatusProvider.overrideWithValue(NetworkStatus.online),
              chatEngineCatalogProvider.overrideWith(
                (_) => Stream.value(
                  const ChatEngineCatalog(
                    agents: [
                      ChatAgentEngine(
                        engine: engine,
                        label: 'My agent',
                        availability: ConversationListAvailability.available,
                        canCreateDraft: true,
                      ),
                    ],
                  ),
                ),
              ),
              agentConversationStarterProvider.overrideWithValue((
                selectedEngine,
                text,
              ) {
                expect(selectedEngine.gatewayId, engine.gatewayId);
                if (synchronous == true) {
                  throw StateError('conversation_threads_unavailable');
                }
                return Future.error(
                  StateError(
                    synchronous == null
                        ? 'private creation details'
                        : 'conversation_threads_unavailable',
                  ),
                );
              }),
            ],
            child: MaterialApp(
              theme: AppTheme.light,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: const NewAgentChatScreen(engine: engine),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byType(EditableText),
          'Unsent private text',
        );
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
        await tester.pumpAndSettle();
        expect(logs.join(), contains('event=chat.agent_creation.failed'));
        expect(
          logs.join(),
          contains('gatewayId=${LogRef.opaque(engine.gatewayId).token}'),
        );
        expect(logs.join(), isNot(contains('gatewayId=malformed')));
        expect(logs.join(), contains('errorCode=agent_chat_creation_failed'));
        expect(
          logs.join(),
          contains(
            synchronous == null
                ? 'reason=creation_unclassified'
                : 'reason=conversation_threads_unavailable',
          ),
        );
        expect(logs.join(), contains('errorRuntimeType=StateError'));
        expect(logs.join(), isNot(contains('private creation details')));
        expect(logs.join(), isNot(contains('Unsent private text')));
        expect(
          tester
              .widget<EditableText>(find.byType(EditableText))
              .controller
              .text,
          'Unsent private text',
        );
        await tester.pumpWidget(const SizedBox());
        // Typed text is kept as the new-chat draft; let its save debounce run.
        await tester.pump(const Duration(seconds: 1));
      },
    );
  }

  for (final failure in ['missing', 'load', 'offline', 'admission']) {
    testWidgets('unavailable composer state is logged: $failure', (
      tester,
    ) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            networkStatusProvider.overrideWithValue(NetworkStatus.online),
            chatEngineCatalogProvider.overrideWith(
              (_) => switch (failure) {
                'missing' => Stream.value(const ChatEngineCatalog(agents: [])),
                'load' => Stream.error(StateError('private catalog details')),
                _ => Stream.value(
                  ChatEngineCatalog(
                    agents: [
                      ChatAgentEngine(
                        engine: engine,
                        label: 'My agent',
                        canCreateDraft: false,
                        availability: failure == 'offline'
                            ? ConversationListAvailability.unavailable
                            : ConversationListAvailability.available,
                      ),
                    ],
                  ),
                ),
              },
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const NewAgentChatScreen(engine: engine),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        logs.join(),
        contains(
          failure == 'load'
              ? 'event=chat.agent_composer.failed'
              : 'event=chat.agent_composer.degraded',
        ),
      );
      expect(
        logs.join(),
        contains(
          failure == 'load'
              ? 'errorCode=async_read_failed'
              : 'errorCode=agent_selection_unavailable',
        ),
      );
      expect(logs.join(), isNot(contains('private catalog details')));
      expect(
        tester.widget<HermesChatInput>(find.byType(HermesChatInput)).enabled,
        isFalse,
      );
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets(
    'a late first save keeps the text and cannot start a second chat',
    (tester) async {
      final saved = Completer<int>();
      var calls = 0;
      final scope = ProviderContainer(
        overrides: [
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
          chatEngineCatalogProvider.overrideWith(
            (_) => Stream.value(
              const ChatEngineCatalog(
                agents: [
                  ChatAgentEngine(
                    engine: engine,
                    label: 'My agent',
                    availability: ConversationListAvailability.available,
                    canCreateDraft: true,
                  ),
                ],
              ),
            ),
          ),
          agentConversationStarterProvider.overrideWithValue((engine, text) {
            calls++;
            expect(text, 'First text');
            return saved.future;
          }),
        ],
      );
      final router = GoRouter(
        initialLocation: '/new',
        routes: [
          GoRoute(
            path: '/new',
            builder: (_, _) => const NewAgentChatScreen(engine: engine),
          ),
          GoRoute(
            path: '/chat/:id',
            builder: (_, state) =>
                Scaffold(body: Text('Saved ${state.pathParameters['id']}')),
          ),
        ],
      );
      addTearDown(() {
        router.dispose();
        scope.dispose();
      });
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
      await tester.pumpAndSettle();
      expect(calls, 0);
      await tester.enterText(find.byType(EditableText), 'First text');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await tester.pump();
      expect(calls, 1);
      await tester.pump(
        InteractionBudgets.storage + const Duration(seconds: 1),
      );
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'First text',
      );
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await tester.pump();
      expect(calls, 1);
      saved.complete(42);
      await tester.pumpAndSettle();
      expect(find.text('Saved 42'), findsOneWidget);
      expect(calls, 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets(
    'account change retires the unsaved composer and fences an old result',
    (tester) async {
      final saved = Completer<int>();
      final scope = ProviderContainer(
        overrides: [
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
          chatEngineCatalogProvider.overrideWith(
            (_) => Stream.value(
              const ChatEngineCatalog(
                agents: [
                  ChatAgentEngine(
                    engine: engine,
                    label: 'My agent',
                    availability: ConversationListAvailability.available,
                    canCreateDraft: true,
                  ),
                ],
              ),
            ),
          ),
          agentConversationStarterProvider.overrideWithValue(
            (engine, text) => saved.future,
          ),
        ],
      );
      final router = GoRouter(
        initialLocation: '/new',
        routes: [
          GoRoute(
            path: '/new',
            builder: (_, _) => const NewAgentChatScreen(engine: engine),
          ),
          GoRoute(
            path: '/chat/:id',
            builder: (_, _) => const Text('Wrong owner'),
          ),
        ],
      );
      addTearDown(() {
        router.dispose();
        scope.dispose();
      });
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
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), 'Old text');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await tester.pump();
      scope
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated('other'));
      await tester.pump();
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        isEmpty,
      );
      saved.complete(42);
      await tester.pumpAndSettle();
      expect(router.routeInformationProvider.value.uri.path, '/new');
      expect(find.text('Wrong owner'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );
  testWidgets(
    'covered first save opens its chat once the original route returns',
    (tester) async {
      final saved = Completer<int>();
      var calls = 0;
      final scope = ProviderContainer(
        overrides: [
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
          chatEngineCatalogProvider.overrideWith(
            (_) => Stream.value(
              const ChatEngineCatalog(
                agents: [
                  ChatAgentEngine(
                    engine: engine,
                    label: 'My agent',
                    availability: ConversationListAvailability.available,
                    canCreateDraft: true,
                  ),
                ],
              ),
            ),
          ),
          agentConversationStarterProvider.overrideWithValue((engine, text) {
            calls++;
            return saved.future;
          }),
        ],
      );
      final router = GoRouter(
        initialLocation: '/new',
        routes: [
          GoRoute(
            path: '/new',
            builder: (_, _) => const NewAgentChatScreen(engine: engine),
          ),
          GoRoute(
            path: '/chat/:id',
            builder: (_, _) => const Scaffold(body: Text('Saved chat')),
          ),
        ],
      );
      addTearDown(() {
        router.dispose();
        scope.dispose();
      });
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
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), 'First text');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await tester.pump();
      unawaited(
        showDialog<void>(
          context: tester.element(find.byType(NewAgentChatScreen)),
          builder: (context) => AlertDialog(
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Close cover'),
              ),
            ],
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 350));
      saved.complete(42);
      await tester.pumpAndSettle();
      expect(router.routeInformationProvider.value.uri.path, '/new');
      await tester.tap(find.text('Close cover'));
      await tester.pumpAndSettle();
      expect(find.text('Saved chat'), findsOneWidget);
      expect(calls, 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  testWidgets('same-account data reload retires an old first-send result', (
    tester,
  ) async {
    final saved = Completer<int>();
    final scope = ProviderContainer(
      overrides: [
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        chatEngineCatalogProvider.overrideWith(
          (_) => Stream.value(
            const ChatEngineCatalog(
              agents: [
                ChatAgentEngine(
                  engine: engine,
                  label: 'My agent',
                  availability: ConversationListAvailability.available,
                  canCreateDraft: true,
                ),
              ],
            ),
          ),
        ),
        agentConversationStarterProvider.overrideWithValue(
          (engine, text) => saved.future,
        ),
      ],
    );
    final router = GoRouter(
      initialLocation: '/new',
      routes: [
        GoRoute(
          path: '/new',
          builder: (_, _) => const NewAgentChatScreen(engine: engine),
        ),
        GoRoute(
          path: '/chat/:id',
          builder: (_, _) => const Scaffold(body: Text('Old data result')),
        ),
      ],
    );
    addTearDown(() {
      router.dispose();
      scope.dispose();
    });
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
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), 'Old draft');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
    await tester.pump();
    final barrier = scope.read(localDataWorkAdmissionBarrierProvider);
    scope
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.switching);
    await tester.pump();
    await barrier.closeAndWait();
    barrier.open(scope.read(localDataIdentityProvider));
    scope
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.ready);
    await tester.pump();
    saved.complete(42);
    await tester.pumpAndSettle();
    expect(router.routeInformationProvider.value.uri.path, '/new');
    expect(find.text('Old data result'), findsNothing);
    expect(
      tester.widget<EditableText>(find.byType(EditableText)).controller.text,
      isEmpty,
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  for (final width in [320.0, 820.0, 1280.0]) {
    for (final dark in [false, true]) {
      testWidgets(
        'unsaved agent composer at $width, dark $dark, large text and RTL',
        (tester) async {
          tester.view.physicalSize = Size(width, 1100);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final scope = ProviderContainer(
            overrides: [
              networkStatusProvider.overrideWithValue(NetworkStatus.online),
              chatEngineCatalogProvider.overrideWith(
                (_) => Stream.value(
                  const ChatEngineCatalog(
                    agents: [
                      ChatAgentEngine(
                        engine: engine,
                        label:
                            'My long personal server name — اسم الخادم الشخصي الطويل',
                        availability: ConversationListAvailability.unknown,
                        canCreateDraft: false,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          );
          addTearDown(scope.dispose);
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: scope,
              child: MaterialApp(
                theme: AppTheme.fromSeed(
                  dark ? Colors.amber : Colors.indigo,
                  dark ? Brightness.dark : Brightness.light,
                ),
                locale: const Locale('ar'),
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    textScaler: const TextScaler.linear(2),
                    disableAnimations: width == 320,
                  ),
                  child: child!,
                ),
                home: const NewAgentChatScreen(engine: engine),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          final semantics = tester.ensureSemantics();
          expect(
            find.byKey(const ValueKey('hermes-send-button')),
            findsOneWidget,
          );
          semantics.dispose();
          await tester.pumpWidget(const SizedBox());
          await tester.pumpAndSettle();
        },
      );
    }
  }
}
