// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/agent/data/providers/agent_engagement_provider.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/navigation/app_router.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/features/tasks/presentation/screens/tasks_screen.dart';
import 'package:unboundchat/features/tasks/presentation/widgets/task_editor_sheet.dart';
import 'package:unboundchat/features/tasks/presentation/widgets/tasks_nav_row.dart';
import 'package:unboundchat/home_shell_gate.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';
import 'tasks_test_support.dart';

Future<({GoRouter router, StreamController<int> reminders})> _pumpWorkspace(
  WidgetTester tester, {
  required AppLayoutClass layout,
  void Function(String)? recordFeature,
  String initialLocation = '/',
  bool reminderOnLaunch = false,
  bool dark = false,
}) async {
  PlatformUI.debugIsDesktopOverride = layout == AppLayoutClass.desktop;
  AppLayoutClass.debugOverride = layout;
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = layout == AppLayoutClass.phone
      ? const Size(412, 892)
      : const Size(1200, 900);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final (:overrides, :db) = createTestOverrides();
  final chat = await insertTestConversation(db, title: 'Trip planning');
  final message = await insertTestMessage(
    db,
    conversationId: chat.id,
    content: 'Saved task reply',
  );
  final now = DateTime(2026, 10, 16, 8);
  final tasks = FakeTasksRepository(now: now);
  await tasks.apply(
    [TaskCreate(title: 'Book the ferry', dueAt: now, allDay: true)],
    actor: TaskActor.agent,
    sourceConversationId: chat.id,
  );
  final reminders = StreamController<int>.broadcast();
  StreamSubscription<int>? subscription;
  final configuration = ProviderContainer();
  final actual = configuration.read(appRouterProvider);
  final startup = actual.configuration.routes.single as ShellRoute;
  // Keep the real workspace routes, pages and observers. Replace only the
  // startup services, with the real reminder listener at the same outer shell.
  final router = GoRouter(
    initialLocation: initialLocation,
    routes: [
      ShellRoute(
        builder: (context, state, child) {
          if (subscription == null) {
            subscription = listenForTaskNotificationTaps(
              context,
              reminders.stream,
            );
            if (reminderOnLaunch) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                reminders.add(tasks.items.single.id);
              });
            }
          }
          return child;
        },
        routes: startup.routes,
      ),
    ],
  );
  addTearDown(() async {
    await subscription?.cancel();
    await reminders.close();
    router.dispose();
    configuration.dispose();
    await db.close();
  });
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        ...overrides,
        if (recordFeature != null)
          agentEngagementProvider.overrideWithValue(recordFeature),
        ...streamOverrides(conversations: [chat]),
        ...taskOverrides(repository: tasks, now: now, chats: {chat.id: chat}),
        messagesProvider(chat.id).overrideWith((_) => Stream.value([message])),
      ],
      child: MaterialApp.router(
        routerConfig: router,
        theme: dark ? AppTheme.dark : AppTheme.light,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: child!,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (router: router, reminders: reminders);
}

Future<void> _openTasks(WidgetTester tester) async {
  final entry = find.byKey(TasksNavRow.rowKey);
  await tester.ensureVisible(entry);
  await tester.tap(entry);
  await tester.pumpAndSettle();
  expect(find.byType(TasksScreen), findsOneWidget);
}

Future<void> _openChatAndBack(
  WidgetTester tester,
  GoRouter router, {
  bool editor = false,
  bool menu = false,
  String previousLocation = '/',
  bool previousCanPop = false,
}) async {
  if (editor) {
    await tester.tap(find.text('Book the ferry'));
    await tester.pumpAndSettle();
    expect(find.byType(TaskEditorSheet), findsOneWidget);
    await tester.ensureVisible(find.text('Open chat'));
    await tester.tap(find.text('Open chat'));
  } else if (menu) {
    await tester.tap(find.byTooltip('More actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open chat'));
  } else {
    await tester.tap(find.text('From “Trip planning”'));
  }
  await tester.pumpAndSettle();
  expect(find.byType(TasksScreen), findsNothing);
  expect(find.byType(TaskEditorSheet), findsNothing);
  expect(find.byType(ChatScreen), findsOneWidget);
  expect(find.byType(ChatInput), findsOneWidget);
  expect(find.text('Saved task reply'), findsOneWidget);
  expect(tester.widget<ChatScreen>(find.byType(ChatScreen)).conversationId, 1);

  await tester.binding.handlePopRoute();
  await tester.pumpAndSettle();
  expect(find.byType(TasksScreen), findsOneWidget);
  expect(find.text('Book the ferry'), findsOneWidget);
  await tester.binding.handlePopRoute();
  await tester.pumpAndSettle();
  expect(find.byType(TasksScreen), findsNothing);
  expect(router.routerDelegate.state.uri.path, previousLocation);
  expect(router.canPop(), previousCanPop);
  expect(tester.takeException(), isNull);
}

void main() {
  testWidgets('Tasks navigation records fixed screen interest', (tester) async {
    await initTestPreferences();
    final features = <String>[];
    await _pumpWorkspace(
      tester,
      layout: AppLayoutClass.phone,
      recordFeature: features.add,
    );
    await _openTasks(tester);
    expect(features, contains('tasks_opened'));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  setUp(() async {
    await initTestPreferences();
    AppMotionFx.debugAmbientLoopsEnabled = false;
  });
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    AppLayoutClass.debugOverride = null;
    AppMotionFx.debugAmbientLoopsEnabled = true;
  });

  void navigationTest(String name, WidgetTesterCallback callback) {
    testWidgets(name, (tester) async {
      try {
        await callback(tester);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      }
    });
  }

  for (final layout in AppLayoutClass.values) {
    for (final editor in [false, true]) {
      navigationTest(
        '${layout.name} Tasks ${editor ? 'editor' : 'list'} → chat → '
        'Back → Tasks → Back → home',
        (tester) async {
          final (:router, :reminders) = await _pumpWorkspace(
            tester,
            layout: layout,
            dark: editor,
          );
          if (layout.isSplit) {
            expect(find.byType(ChatSidebar), findsOneWidget);
          } else {
            expect(find.byType(ConversationsListScreen), findsOneWidget);
          }
          await _openTasks(tester);
          await _openChatAndBack(tester, router, editor: editor);
          expect(
            find.byType(layout.isSplit ? ChatSidebar : ConversationsListScreen),
            findsOneWidget,
          );
        },
      );
    }
  }

  navigationTest('Tasks row menu opens chat above Tasks', (tester) async {
    final (:router, :reminders) = await _pumpWorkspace(
      tester,
      layout: AppLayoutClass.phone,
    );
    await _openTasks(tester);
    await _openChatAndBack(tester, router, menu: true);
  });

  for (final cold in [false, true]) {
    navigationTest(
      '${cold ? 'cold-start' : 'warm'} reminder → Tasks → chat → Back twice',
      (tester) async {
        final (:router, :reminders) = await _pumpWorkspace(
          tester,
          layout: AppLayoutClass.phone,
          reminderOnLaunch: cold,
        );
        if (!cold) {
          reminders.add(1);
          await tester.pumpAndSettle();
        }
        expect(find.byType(TasksScreen), findsOneWidget);
        await _openChatAndBack(tester, router);
        expect(find.byType(ConversationsListScreen), findsOneWidget);
      },
    );
  }

  navigationTest('cold /tasks deep link keeps home under Tasks', (
    tester,
  ) async {
    final (:router, :reminders) = await _pumpWorkspace(
      tester,
      layout: AppLayoutClass.phone,
      initialLocation: '/tasks',
    );
    expect(find.byType(TasksScreen), findsOneWidget);
    await _openChatAndBack(tester, router);
    expect(find.byType(ConversationsListScreen), findsOneWidget);
  });

  for (final previous in ['/chat/1', '/settings']) {
    navigationTest('reminder returns to $previous after chat and Tasks', (
      tester,
    ) async {
      final (:router, :reminders) = await _pumpWorkspace(
        tester,
        layout: AppLayoutClass.phone,
        initialLocation: previous,
      );
      reminders.add(1);
      await tester.pumpAndSettle();
      expect(find.byType(TasksScreen), findsOneWidget);
      await _openChatAndBack(
        tester,
        router,
        previousLocation: previous,
        previousCanPop: previous == '/chat/1',
      );
    });
  }

  navigationTest('a second reminder does not add a hidden Tasks page', (
    tester,
  ) async {
    final (:router, :reminders) = await _pumpWorkspace(
      tester,
      layout: AppLayoutClass.desktop,
    );
    await _openTasks(tester);
    reminders.add(1);
    await tester.pumpAndSettle();
    await _openChatAndBack(tester, router);
    expect(find.byType(ChatSidebar), findsOneWidget);
  });
}
