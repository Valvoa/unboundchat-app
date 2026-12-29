// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' show ConversationKind;
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_agent_badge.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/auth_method_screen.dart';

import '../../helpers/agent_home_fixtures.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  group('ChatSidebar', () {
    late AppDatabase db;
    late List<Override> overrides;

    setUp(() async {
      await initTestPreferences();
      final result = createTestOverrides();
      overrides = result.overrides;
      db = result.db;
    });

    tearDown(() async {
      await db.close();
    });

    Widget buildSubject({
      required List<Conversation> conversations,
      SidebarFilter filter = const SidebarAllChats(),
      ValueChanged<int>? onSelectConversation,
      List<Project> projects = const [],
      double height = 700,
    }) {
      return createTestApp(
        overrides: <Override>[
          ...overrides,
          ...streamOverrides(conversations: conversations, projects: projects),
          currentUserProvider.overrideWithValue(null),
          cachedAgentProfilesProvider.overrideWithValue(const {}),
          chatEngineCatalogProvider.overrideWith(
            (_) => Stream.value(const ChatEngineCatalog(agents: fixtureAgents)),
          ),
        ],
        child: SizedBox(
          width: 280,
          height: height,
          child: ChatSidebar(
            selectedConversationId: null,
            filter: filter,
            onSelectConversation: onSelectConversation ?? (_) {},
            onNewChat: () {},
            onOpenSearch: () {},
            onOpenSettings: () {},
            onOpenSyncSettings: () {},
            onFilterChanged: (_) {},
          ),
        ),
      );
    }

    Future<void> pumpFrames(WidgetTester tester) async {
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    void testSidebarWidgets(
      String description,
      WidgetTesterCallback callback,
    ) => testWidgets(description, (tester) async {
      try {
        await callback(tester);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      }
    });

    testSidebarWidgets('right-clicking a conversation opens the actions menu', (
      tester,
    ) async {
      final conversation = await insertTestConversation(
        db,
        title: 'Desktop Thread',
      );

      await tester.pumpWidget(buildSubject(conversations: [conversation]));
      await pumpFrames(tester);

      await tester.tap(
        find.text('Desktop Thread'),
        buttons: kSecondaryMouseButton,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('Rename'), findsOneWidget);
      expect(find.text('Delete'), findsOneWidget);
    });

    testSidebarWidgets('agent menu offers Show chats between its actions', (
      tester,
    ) async {
      await tester.pumpWidget(buildSubject(conversations: []));
      await pumpFrames(tester);
      await tester.tap(
        find.text(fixtureAgents.first.label),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();

      final newChat = find.text('New Chat').last;
      final showChats = find.text('Show chats');
      final settings = find.text('Agent settings');
      expect(settings, findsOneWidget);
      expect(showChats, findsOneWidget);
      expect(
        tester.getCenter(newChat).dy,
        lessThan(tester.getCenter(showChats).dy),
      );
      expect(
        tester.getCenter(showChats).dy,
        lessThan(tester.getCenter(settings).dy),
      );
      await tester.tap(showChats);
      await tester.pumpAndSettle();
      expect(showChats, findsOneWidget);
    });

    testSidebarWidgets('primary-clicking a conversation still selects it', (
      tester,
    ) async {
      final conversation = await insertTestConversation(
        db,
        title: 'Selectable Thread',
      );
      int? selectedConversationId;

      await tester.pumpWidget(
        buildSubject(
          conversations: [conversation],
          onSelectConversation: (id) => selectedConversationId = id,
        ),
      );
      await pumpFrames(tester);

      await tester.tap(find.text('Selectable Thread'));
      await tester.pump();

      expect(selectedConversationId, conversation.id);
    });

    testSidebarWidgets('agentic conversations show the agent badge', (
      tester,
    ) async {
      final conversation = await insertTestConversation(
        db,
        title: 'Agent Thread',
        isAgentic: true,
      );

      await tester.pumpWidget(buildSubject(conversations: [conversation]));
      await pumpFrames(tester);

      expect(find.text('Agent Thread'), findsOneWidget);
      expect(find.byTooltip('Agent Mode chat'), findsOneWidget);
    });

    testSidebarWidgets('a project filter pins favorites like the Chats tab', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      final project = await insertTestProject(db, name: 'Health');
      Future<Conversation> projectChat(
        String title, {
        bool isBookmarked = false,
      }) async => (await insertTestConversation(
        db,
        title: title,
        isBookmarked: isBookmarked,
      )).copyWith(projectId: Value(project.id));
      // Repository order: last message, newest first.
      final conversations = [
        await projectChat('Newest Plain'),
        await projectChat('Newer Favorite', isBookmarked: true),
        await insertTestConversation(db, title: 'Unfiled Plain'),
        await projectChat('Oldest Favorite', isBookmarked: true),
      ];
      List<String> rowOrder() {
        final present = [
          for (final conversation in conversations)
            if (find.text(conversation.title).evaluate().isNotEmpty)
              conversation.title,
        ];
        double y(String title) => tester.getTopLeft(find.text(title)).dy;
        return present..sort((a, b) => y(a).compareTo(y(b)));
      }

      await tester.pumpWidget(
        buildSubject(
          conversations: conversations,
          projects: [project],
          filter: SidebarProjectFilter(project.id),
          height: 1200,
        ),
      );
      await pumpFrames(tester);
      expect(rowOrder(), ['Newer Favorite', 'Oldest Favorite', 'Newest Plain']);

      await tester.pumpWidget(
        buildSubject(
          conversations: conversations,
          projects: [project],
          height: 1200,
        ),
      );
      await pumpFrames(tester);
      expect(rowOrder(), [
        'Newest Plain',
        'Newer Favorite',
        'Unfiled Plain',
        'Oldest Favorite',
      ], reason: 'All chats does not pin');
    });

    testSidebarWidgets('Hermes hides AI decoration but keeps its bookmark', (
      tester,
    ) async {
      final seeded = await insertTestConversation(db, title: 'Hermes Thread');
      await (db.update(
        db.conversations,
      )..where((row) => row.id.equals(seeded.id))).write(
        const ConversationsCompanion(
          kind: Value(ConversationKind.hermesRelay),
          emoji: Value('🤖'),
          isBookmarked: Value(true),
          isAgentic: Value(true),
        ),
      );
      final hermes = await (db.select(
        db.conversations,
      )..where((row) => row.id.equals(seeded.id))).getSingle();

      await tester.pumpWidget(buildSubject(conversations: [hermes]));
      await pumpFrames(tester);

      expect(find.text('Hermes Thread'), findsOneWidget);
      expect(find.byType(ConversationAgentBadge), findsNothing);
      expect(find.text('🤖'), findsNothing);
      // The bookmark is a device-local preference, not local-AI decoration:
      // it stays visible and the row belongs under Favorites.
      expect(find.byIcon(AppIcons.starFilled), findsOneWidget);

      await tester.pumpWidget(
        buildSubject(conversations: [hermes], filter: const SidebarFavorites()),
      );
      await pumpFrames(tester);
      expect(find.text('Hermes Thread'), findsOneWidget);
    });

    testSidebarWidgets('signed-out footer row is a button that opens sign-in', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(buildSubject(conversations: []));
      await pumpFrames(tester);

      expect(
        tester.getSemantics(find.text('Sign In')),
        matchesSemantics(label: 'Sign In', isButton: true, hasTapAction: true),
      );
      semantics.dispose();

      await tester.tap(find.text('Sign In'));
      await pumpFrames(tester);

      expect(find.byType(AuthMethodScreen), findsOneWidget);
    });
  });
}
