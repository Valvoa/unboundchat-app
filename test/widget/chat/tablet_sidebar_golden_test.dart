// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/config/page_transitions.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/navigation/app_router.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/desktop/sidebar_toggle.dart';
import 'package:unboundchat/features/chat/presentation/desktop/workspace_expand_strip.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/system_prompt_selector.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_header.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/chat/presentation/widgets/adaptive_workspace_shell.dart';
import 'package:unboundchat/features/hermes/data/hermes_simple_mode_notice_store.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_management_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/settings_screen.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/features/tasks/presentation/screens/tasks_screen.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';
import '../e2e/migration_removal_test_support.dart';
import '../tasks/tasks_test_support.dart';
import 'helpers/hermes_rich_message_fixture.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  for (final (orientation, size) in [
    ('portrait', const Size(800, 1280)),
    ('landscape', const Size(1280, 800)),
  ]) {
    for (final brightness in Brightness.values) {
      for (final hidden in [false, true]) {
        final state = hidden ? 'hidden' : 'shown';
        testWidgets(
          'Android tablet $orientation ${brightness.name} $state',
          (tester) async {
            tester.view.devicePixelRatio = 1;
            tester.view.physicalSize = size;
            addTearDown(tester.view.resetDevicePixelRatio);
            addTearDown(tester.view.resetPhysicalSize);
            final (:db, :overrides) = createTestOverrides();
            addTearDown(db.close);
            try {
              final conversations = _representativeConversations();
              final openChat = conversations.first;
              final streams = streamOverrides(
                conversations: conversations,
                conversationsWithoutFolder: conversations,
                settled: true,
              )..removeLast(); // Replace the default empty preview fixture.
              await pumpDesignGolden(
                tester,
                brightness: brightness,
                tickerModeEnabled: true,
                formFactor: DesignGoldenFormFactor.mobile,
                overrides: [
                  ...overrides,
                  ...streams,
                  ...workspaceOverrides(FakeWorkspaceFileStore()),
                  chatClockProvider.overrideWithValue(() => _now),
                  selectedModelKeyProvider.overrideWithBuild(
                    (_, _) => testModelGpt4o.uniqueKey,
                  ),
                  conversationProvider(
                    openChat.id,
                  ).overrideWithValue(AsyncData(openChat)),
                  liveConversationProvider(
                    openChat.id,
                  ).overrideWithValue(AsyncData(openChat)),
                  conversationSystemPromptProvider(
                    openChat.id,
                  ).overrideWithValue(const AsyncData(null)),
                  paginatedMessagesProvider(openChat.id).overrideWithBuild(
                    (_, _) => PaginatedMessagesState(
                      messages: _representativeMessages(openChat.id),
                      hasMoreMessages: false,
                    ),
                  ),
                  for (final chat in conversations)
                    lastMessagePreviewProvider(chat.id).overrideWithValue(
                      const AsyncData(
                        'Notes and next steps from the conversation',
                      ),
                    ),
                ],
                home: AdaptiveWorkspaceShell(
                  location: Uri.parse('/chat/${openChat.id}'),
                  child: ChatScreen(
                    conversationId: openChat.id,
                    desktopEmbedded: true,
                  ),
                ),
              );
              expect(
                Theme.of(tester.element(find.byType(ChatScreen))).platform,
                TargetPlatform.android,
              );
              final collapse = find.byTooltip('Collapse sidebar');
              expect(collapse, findsOneWidget);
              if (hidden) {
                await tester.tap(collapse);
                await tester.pump();
                expect(find.byTooltip('Expand sidebar'), findsOneWidget);
              }
              expect(find.textContaining('weekend itinerary'), findsWidgets);
              await expectLater(
                find.byType(AdaptiveWorkspaceShell),
                matchesGoldenFile(
                  'goldens/tablet_sidebar/'
                  'kru7l-tablet-$orientation-${brightness.name}-$state.png',
                ),
              );
            } finally {
              await tester.pumpWidget(const SizedBox.shrink());
              await tester.pump(const Duration(milliseconds: 1));
            }
          },
          variant: TargetPlatformVariant.only(TargetPlatform.android),
        );
      }
    }
  }

  for (final brightness in Brightness.values) {
    testWidgets(
      'Android tablet landscape ${brightness.name} hidden Agents',
      (tester) async {
        _setLandscape(tester);
        await initTestPreferences(values: {'sidebar_manual_collapse_v1': true});
        FlutterSecureStorage.setMockInitialValues({});
        final (:db, :overrides) = createTestOverrides();
        addTearDown(db.close);
        try {
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            tickerModeEnabled: true,
            formFactor: DesignGoldenFormFactor.mobile,
            overrides: [
              ...overrides,
              ...migrationManagementOverrides(
                MigrationRemote(),
                access: HermesManagementAccess.signedOut,
              ),
            ],
            home: AdaptiveWorkspaceShell(
              location: Uri.parse('/chat/42'),
              child: Navigator(
                pages: const [
                  MaterialPage<void>(child: SizedBox.shrink()),
                  MaterialPage<void>(child: HermesManagementScreen()),
                ],
                onDidRemovePage: (_) {},
              ),
            ),
          );
          expect(find.byTooltip('Expand sidebar'), findsOneWidget);
          expect(find.byType(BackButton), findsOneWidget);
          expect(find.byTooltip('Collapse sidebar'), findsNothing);
          await expectLater(
            find.byType(AdaptiveWorkspaceShell),
            matchesGoldenFile(
              'goldens/tablet_sidebar/'
              'kru7l-tablet-landscape-${brightness.name}-hidden-agents.png',
            ),
          );
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'Android tablet landscape ${brightness.name} hidden Search',
      (tester) async {
        _setLandscape(tester);
        await initTestPreferences(values: {'sidebar_manual_collapse_v1': true});
        FlutterSecureStorage.setMockInitialValues({});
        final (:db, :overrides) = createTestOverrides();
        addTearDown(db.close);
        // Representative local conversation and message results.
        final chat = await insertTestConversation(
          db,
          title: 'Ferry schedule for Split',
          updatedAt: _now,
        );
        final message = await insertTestMessage(
          db,
          conversationId: chat.id,
          content: 'The ferry leaves at nine. Bring the printed tickets.',
        );
        await (db.update(db.messages)
              ..where((row) => row.id.equals(message.id)))
            .write(MessagesCompanion(createdAt: Value(_now)));

        final configuration = ProviderContainer();
        addTearDown(configuration.dispose);
        final startup =
            configuration.read(appRouterProvider).configuration.routes.single
                as ShellRoute;
        final router = GoRouter(
          initialLocation: '/search',
          routes: startup.routes,
        );
        addTearDown(router.dispose);
        try {
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            tickerModeEnabled: true,
            formFactor: DesignGoldenFormFactor.mobile,
            overrides: [
              ...overrides,
              ...streamOverrides(conversations: [chat], settled: true),
              chatEngineCatalogProvider.overrideWith(
                (_) => Stream.value(const ChatEngineCatalog(agents: [])),
              ),
            ],
            home: Router.withConfig(config: router),
          );
          final search = find.byType(SearchScreen);
          final expand = find.byTooltip('Expand sidebar');
          expect(find.descendant(of: search, matching: expand), findsOneWidget);
          expect(find.byTooltip('Collapse sidebar'), findsNothing);
          await tester.enterText(
            find.descendant(of: search, matching: find.byType(TextField)),
            'ferry',
          );
          await tester.pump(const Duration(milliseconds: 350));
          await tester.pumpAndSettle();
          expect(
            find.textContaining('Ferry schedule for Split', findRichText: true),
            findsWidgets,
          );
          expect(
            find.textContaining(
              'Bring the printed tickets.',
              findRichText: true,
            ),
            findsOneWidget,
          );
          await expectLater(
            find.byType(AdaptiveWorkspaceShell),
            matchesGoldenFile(
              'goldens/tablet_sidebar/'
              'kru7l-tablet-landscape-${brightness.name}-hidden-search.png',
            ),
          );
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'Android tablet landscape ${brightness.name} hidden Hermes',
      (tester) async {
        _setLandscape(tester);
        await initTestPreferences(
          values: {
            'sidebar_manual_collapse_v1': true,
            HermesSimpleModeNoticeStore.storageKey: true,
          },
        );
        FlutterSecureStorage.setMockInitialValues({});
        // Representative saved transcript and delivery states from the local
        // Hermes fixture. The test does not create a relay session.
        final hermes = await HermesRichTestFixture.create();
        addTearDown(hermes.dispose);
        final base = createTestOverrides();
        addTearDown(base.db.close);
        final chat = hermes.conversation;
        final hermesProviders = hermes.overrides
            .map((item) => item.origin)
            .toSet();
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          tickerModeEnabled: true,
          formFactor: DesignGoldenFormFactor.mobile,
          overrides: [
            ...base.overrides.where(
              (item) => !hermesProviders.contains(item.origin),
            ),
            ...hermes.overrides,
            ...streamOverrides(settled: true),
            hermesRelaySessionProvider.overrideWith((_) async => null),
            liveConversationProvider(
              chat.id,
            ).overrideWithValue(AsyncData(chat)),
          ],
          home: AdaptiveWorkspaceShell(
            location: Uri.parse('/chat/${chat.id}'),
            child: ChatScreen(conversationId: chat.id, desktopEmbedded: true),
          ),
        );
        try {
          final expand = find.byTooltip('Expand sidebar');
          final collapse = find.byTooltip('Collapse sidebar');
          expect(
            find.descendant(
              of: find.byType(HermesChatHeader),
              matching: expand,
            ),
            findsOneWidget,
          );
          expect(collapse, findsNothing);
          expect(
            find.textContaining('Representative Hermes transcript'),
            findsWidgets,
          );
          await expectLater(
            find.byType(AdaptiveWorkspaceShell),
            matchesGoldenFile(
              'goldens/tablet_sidebar/'
              'kru7l-tablet-landscape-${brightness.name}-hidden-hermes.png',
            ),
          );
          await tester.tap(expand);
          await tester.pump();
          expect(expand, findsNothing);
          expect(collapse, findsOneWidget);
          await tester.tap(collapse);
          await tester.pump();
          expect(expand, findsOneWidget);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'Android tablet landscape ${brightness.name} hidden Tasks',
      (tester) async {
        _setLandscape(tester);
        await initTestPreferences(values: {'sidebar_manual_collapse_v1': true});
        final (:db, :overrides) = createTestOverrides();
        addTearDown(db.close);
        final tasks = FakeTasksRepository(now: _now);
        // Representative tasks place rows in both Overdue and Today.
        await tasks.apply([
          TaskCreate(
            title: 'Return the library books',
            dueAt: _now.subtract(const Duration(days: 1)),
            allDay: true,
          ),
          TaskCreate(title: 'Book the ferry', dueAt: _now, allDay: true),
          TaskCreate(title: 'Send the itinerary', dueAt: _now, allDay: true),
        ], actor: TaskActor.user);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          tickerModeEnabled: true,
          formFactor: DesignGoldenFormFactor.mobile,
          overrides: [
            ...overrides,
            ...taskOverrides(repository: tasks, now: _now),
          ],
          home: AdaptiveWorkspaceShell(
            location: Uri.parse('/tasks'),
            child: Navigator(
              pages: const [
                MaterialPage<void>(child: SizedBox.shrink()),
                MaterialPage<void>(child: TasksScreen()),
              ],
              onDidRemovePage: (_) {},
            ),
          ),
        );
        try {
          expect(find.byTooltip('Expand sidebar'), findsOneWidget);
          expect(find.byTooltip('Collapse sidebar'), findsNothing);
          expect(find.text('Book the ferry'), findsOneWidget);
          await expectLater(
            find.byType(AdaptiveWorkspaceShell),
            matchesGoldenFile(
              'goldens/tablet_sidebar/'
              'kru7l-tablet-landscape-${brightness.name}-hidden-tasks.png',
            ),
          );
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }

  for (final (name, brightness, locale, shown) in [
    ('light-hidden-settings', Brightness.light, const Locale('en'), false),
    ('dark-hidden-settings', Brightness.dark, const Locale('en'), false),
    ('light-shown-settings', Brightness.light, const Locale('en'), true),
    ('light-hidden-settings-rtl', Brightness.light, const Locale('ar'), false),
  ]) {
    testWidgets(
      'Android tablet landscape pushed Settings $name',
      (tester) async {
        _setLandscape(tester);
        await initTestPreferences(values: {'sidebar_manual_collapse_v1': true});
        FlutterSecureStorage.setMockInitialValues({});
        final (:db, :overrides) = createTestOverrides();
        addTearDown(db.close);
        final configuration = ProviderContainer();
        addTearDown(configuration.dispose);
        final startup =
            configuration.read(appRouterProvider).configuration.routes.single
                as ShellRoute;
        final router = GoRouter(initialLocation: '/', routes: startup.routes);
        addTearDown(router.dispose);
        try {
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            locale: locale,
            tickerModeEnabled: true,
            formFactor: DesignGoldenFormFactor.mobile,
            overrides: [
              ...overrides,
              ...streamOverrides(settled: true),
              chatEngineCatalogProvider.overrideWith(
                (_) => Stream.value(const ChatEngineCatalog(agents: [])),
              ),
            ],
            home: Router.withConfig(config: router),
          );
          await tester.pumpAndSettle();
          final workspace = Navigator.of(
            tester.element(find.byType(ChatScreen)),
          );
          unawaited(
            workspace.push<void>(
              platformPageRoute(builder: (_) => const SettingsScreen()),
            ),
          );
          await tester.pumpAndSettle();
          final strip = find.byType(WorkspaceExpandStrip);
          final expand = find.descendant(
            of: strip,
            matching: find.byType(SidebarToggle),
          );
          expect(expand, findsOneWidget);
          if (shown) {
            await tester.tap(expand);
            await tester.pumpAndSettle();
            expect(tester.getSize(strip).width, 0);
            expect(find.byType(ChatSidebar), findsOneWidget);
          }
          expect(find.byType(SettingsScreen), findsOneWidget);
          await expectLater(
            find.byType(AdaptiveWorkspaceShell),
            matchesGoldenFile('goldens/tablet_sidebar/1873-tablet-$name.png'),
          );
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }
}

void _setLandscape(WidgetTester tester) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 800);
  addTearDown(tester.view.reset);
}

final _now = DateTime(2026, 7, 14, 18);

/// Representative conversation data for layout review.
List<Conversation> _representativeConversations() {
  const titles = [
    'Weekend in Zagreb with a flexible walking plan',
    'Research notes for the upcoming community garden meeting',
    'Options for a quieter workspace and a better desk setup',
    'A week of easy lunches and a shared grocery list',
    'Planning a small home renovation around work hours',
    'Book club questions about the last three chapters',
    'Packing for a hiking trip with unpredictable weather',
    'Comparing train routes and connections for a summer trip',
    'Ideas for keeping a small balcony garden alive in August',
    'Questions to bring to the next apartment viewing',
    'Reading notes on the history of public libraries',
    'Drafting a workshop for first-time community volunteers',
    'How to plan a low-key birthday dinner for eight people',
    'Keeping track of repairs and receipts for an old bicycle',
    'Better ways to explain a project handoff to new teammates',
    'Sorting out the photos and notes from last spring',
    'Preparing for a short talk about neighborhood history',
    'Feedback on the first draft of the monthly newsletter',
    'An easy plan for using the vegetables in the fridge',
    'Collecting questions for a weekend photography class',
    'Making a rough budget for a two-week holiday',
    'Finding time to practice piano during a busy week',
    'Setting up a shared calendar for the family visits',
    'Organizing materials from the volunteer orientation',
  ];
  const icons = ['🗺️', '🌿', '💻', '🥗', '🏡', '📚'];
  return [
    for (var i = 0; i < titles.length; i++)
      buildTestConversation(
        id: i + 1,
        title: titles[i],
        emoji: icons[i % icons.length],
        updatedAt: _now.subtract(Duration(minutes: i * 20)),
        lastReadAt: _now,
        modelId: testModelGpt4o.id,
        providerId: testModelGpt4o.provider.name,
      ),
  ];
}

List<Message> _representativeMessages(int conversationId) {
  const transcript = [
    (
      MessageRole.user,
      'Can you sketch a relaxed weekend itinerary in Zagreb? We would '
          'like to walk between stops and leave time for coffee.',
    ),
    (
      MessageRole.assistant,
      'Start Saturday at Dolac Market, then take the lanes up to the '
          'Upper Town. Leave the afternoon open for a museum or a long '
          'coffee on Tkalčićeva.',
    ),
    (MessageRole.user, 'That sounds good. What would you save for Sunday?'),
    (
      MessageRole.assistant,
      'Save Maksimir Park for Sunday morning. Pick up a picnic nearby, '
          'then follow one of the lake paths and head back whenever you feel '
          'ready.',
    ),
  ];
  return [
    for (final (index, (role, content)) in transcript.indexed)
      buildTestMessage(
        id: index + 1,
        conversationId: conversationId,
        role: role,
        content: content,
        createdAt: _now.subtract(Duration(minutes: 9 - index)),
      ),
  ];
}
