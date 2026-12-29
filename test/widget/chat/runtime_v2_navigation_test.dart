// SPDX-License-Identifier: MIT
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/navigation/app_router.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/features/tasks/presentation/screens/tasks_screen.dart';
import 'package:unboundchat/features/tasks/presentation/widgets/tasks_nav_row.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../projects/runtime_projects_test_support.dart';
import '../tasks/tasks_test_support.dart';

void main() {
  late AppDatabase db;
  late List<Override> base;
  late FakeTasksRepository tasks;
  final now = DateTime(2026, 9, 28, 9);

  final folder = Folder(
    id: 5,
    name: 'Old folder',
    createdAt: DateTime(2026),
    updatedAt: DateTime(2026),
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
  final project = testProject(1, 'Croatia trip', legacyFolderId: 5);
  final chat = testConversation(10, 'Ferry times', projectId: 1, folderId: 5);

  setUp(() async {
    await initTestPreferences();
    final result = createTestOverrides();
    base = result.overrides;
    db = result.db;
    // The unified list now reads the real projection; metadata overrides do
    // not stand in for saved rows.
    await db.into(db.folders).insert(folder.toCompanion(true));
    await db.into(db.projects).insert(project.toCompanion(true));
    await db.into(db.conversations).insert(chat.toCompanion(true));
    tasks = FakeTasksRepository(now: now);
    await tasks.apply([
      TaskCreate(
        title: 'Due today',
        dueAt: DateTime(2026, 9, 28),
        allDay: true,
      ),
      TaskCreate(title: 'Missed', dueAt: DateTime(2026, 9, 20), allDay: true),
      const TaskCreate(title: 'Someday'),
    ], actor: TaskActor.user);
  });

  tearDown(() async => db.close());

  List<Override> overrides() => [
    ...base,
    ...streamOverrides(
      conversations: [chat],
      conversationsWithoutFolder: const [],
      folders: [folder],
      projects: [project],
    ),
    ...taskOverrides(repository: tasks, now: now),
  ];

  Future<void> pumpFrames(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Widget sidebar() {
    final configuration = ProviderContainer();
    final production = configuration.read(appRouterProvider);
    final tasksRoute = production.configuration
        .findMatch(Uri.parse('/tasks'))
        .routes
        .whereType<GoRoute>()
        .last;
    final sidebar = SizedBox(
      width: 280,
      height: 800,
      child: ChatSidebar(
        selectedConversationId: null,
        filter: const SidebarAllChats(),
        onSelectConversation: (_) {},
        onNewChat: () {},
        onOpenSearch: () {},
        onOpenSettings: () {},
        onOpenSyncSettings: () {},
        onFilterChanged: (_) {},
      ),
    );
    // This isolated sidebar still uses the production Tasks page builder.
    // Full workspace-stack behavior is covered by task_chat_navigation_test.
    final router = GoRouter(
      routes: [
        GoRoute(path: '/', builder: (_, _) => sidebar, routes: [tasksRoute]),
      ],
    );
    addTearDown(() {
      router.dispose();
      configuration.dispose();
    });
    return ProviderScope(
      overrides: overrides(),
      child: MaterialApp.router(
        routerConfig: router,
        theme: AppTheme.light,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
      ),
    );
  }

  group('desktop sidebar', () {
    testWidgets('flag on drops folders, adds Tasks and groups by project', (
      tester,
    ) async {
      await tester.pumpWidget(sidebar());
      await pumpFrames(tester);
      expect(find.text('Old folder'), findsNothing);
      expect(find.byType(TasksNavRow), findsOneWidget);
      // The badge counts what is overdue or due today.
      expect(
        find.descendant(of: find.byType(TasksNavRow), matching: find.text('2')),
        findsOneWidget,
      );
      expect(find.text('Croatia trip'), findsOneWidget);
      expect(find.text('All projects'), findsOneWidget);

      await tester.tap(find.byType(TasksNavRow));
      await pumpFrames(tester);
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(TasksScreen), findsOneWidget);
    });

    testWidgets('the chat menu offers projects instead of folders', (
      tester,
    ) async {
      await tester.pumpWidget(sidebar());
      await pumpFrames(tester);
      await tester.tap(
        find.text('Ferry times'),
        buttons: kSecondaryMouseButton,
      );
      await pumpFrames(tester);
      expect(find.text('Move to project…'), findsOneWidget);
      expect(find.text('Move to folder'), findsNothing);
    });
  });

  group('mobile chat list', () {
    Widget list() => createTestApp(
      overrides: overrides(),
      child: const ConversationsListScreen(),
    );

    testWidgets('flag on shows Tasks and projects, no folders', (tester) async {
      await tester.pumpWidget(list());
      await pumpFrames(tester);
      expect(find.text('Old folder'), findsNothing);
      expect(find.byType(TasksNavRow), findsOneWidget);
      expect(find.text('Croatia trip'), findsOneWidget);
      expect(find.text('All projects'), findsOneWidget);
    });
  });
}
