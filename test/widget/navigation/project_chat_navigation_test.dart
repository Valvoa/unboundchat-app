// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/navigation/app_router.dart';
import 'package:unboundchat/core/navigation/app_routes.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar_rail.dart';
import 'package:unboundchat/features/chat/presentation/desktop/desktop_chat_shell.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_app_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_project_detail_screen.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_projects_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';
import '../projects/runtime_projects_test_support.dart';

const _longName = '🧪 مشروع QA 01 — Very Long Project Name 0123456789_RENAMED';

Future<GoRouter> _pumpWorkspace(
  WidgetTester tester, {
  required AppLayoutClass layout,
  String initialLocation = '/',
  bool dark = true,
  bool reduced = true,
}) async {
  PlatformUI.debugIsDesktopOverride = layout == AppLayoutClass.desktop;
  AppLayoutClass.debugOverride = layout;
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = switch (layout) {
    AppLayoutClass.phone => const Size(412, 892),
    AppLayoutClass.splitTouch => const Size(884, 1104),
    AppLayoutClass.desktop => const Size(1200, 800),
  };
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  if (layout == AppLayoutClass.splitTouch) {
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 16);
    addTearDown(tester.view.resetPadding);
  }
  final (:overrides, :db) = createTestOverrides();
  final saved = await insertTestConversation(
    db,
    title: 'Reply OK only.',
    isBookmarked: true,
  );
  final message = await insertTestMessage(
    db,
    conversationId: saved.id,
    content: 'Saved project reply',
  );
  final chat = saved.copyWith(projectId: const Value(7));
  final project = testProject(7, _longName);
  final configuration = ProviderContainer();
  final actual = configuration.read(appRouterProvider);
  // Keep the production route tree, page builders and navigator observers.
  // Only startup/auth services are outside this navigation probe.
  final startup = actual.configuration.routes.single as ShellRoute;
  final router = GoRouter(
    routes: startup.routes,
    initialLocation: initialLocation,
  );
  addTearDown(() async {
    router.dispose();
    configuration.dispose();
    await db.close();
  });
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        ...overrides,
        ...runtimeProjectOverrides(
          store: FakeWorkspaceFileStore(),
          projects: [project],
          conversations: [chat, testConversation(20, 'LONG10K', projectId: 7)],
          chatCounts: {7: 2},
        ),
        liveConversationProvider(chat.id).overrideWithValue(AsyncData(chat)),
        messagesProvider(chat.id).overrideWith((_) => Stream.value([message])),
      ],
      child: MaterialApp.router(
        routerConfig: router,
        theme: dark ? AppTheme.dark : AppTheme.light,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
          child: child!,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return router;
}

void _expectFullWidthProject(WidgetTester tester) {
  expect(find.byType(ChatSidebar), findsNothing);
  expect(find.byType(ChatSidebarRail), findsNothing);
  final screen = find.byType(RuntimeProjectDetailScreen).evaluate().isNotEmpty
      ? find.byType(RuntimeProjectDetailScreen)
      : find.byType(RuntimeProjectsScreen);
  expect(tester.getTopLeft(screen).dx, 0);
  expect(tester.getTopLeft(screen).dy, 0);
  expect(tester.getSize(screen).width, tester.view.physicalSize.width);
  expect(tester.getSize(screen).height, tester.view.physicalSize.height);
}

void _expectProjectRows() {
  expect(find.byType(RuntimeProjectDetailScreen), findsOneWidget);
  expect(find.text(_longName), findsWidgets);
  expect(find.text('Reply OK only.'), findsOneWidget);
  expect(find.text('LONG10K'), findsOneWidget);
}

void main() {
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

  setUp(() async {
    await initTestPreferences();
    AppMotionFx.debugAmbientLoopsEnabled = false;
  });
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    AppLayoutClass.debugOverride = null;
    AppMotionFx.debugAmbientLoopsEnabled = true;
  });

  for (final layout in AppLayoutClass.values) {
    for (final newChat in [true, false]) {
      navigationTest(
        '${layout.name}: project ${newChat ? 'New chat' : 'attached chat'} '
        'renders and Back restores both rows',
        (tester) async {
          final router = await _pumpWorkspace(
            tester,
            layout: layout,
            dark: newChat,
            reduced: newChat,
          );
          final shell = layout.isSplit
              ? tester.state(find.byType(DesktopChatShell))
              : null;
          if (layout.isSplit) {
            // Filter state belongs to the shell, not a provider or the URL.
            tester
                .widget<ChatSidebar>(find.byType(ChatSidebar))
                .onFilterChanged(const SidebarFavorites());
            await tester.pumpAndSettle();
          } else {
            expect(find.byType(ConversationsListScreen), findsOneWidget);
          }
          // Use the real Projects entry and project tile, including the
          // imperative project-detail push used by the shipped screens.
          final projectsEntry = find.byKey(
            const ValueKey('runtimeProjects.navRow'),
          );
          await tester.ensureVisible(projectsEntry);
          await tester.tap(projectsEntry);
          await tester.pumpAndSettle();
          if (layout.isSplit) _expectFullWidthProject(tester);
          await tester.tap(find.text(_longName));
          await tester.pumpAndSettle();
          _expectProjectRows();
          if (layout.isSplit) _expectFullWidthProject(tester);

          await tester.tap(
            newChat
                ? find.byKey(RuntimeProjectDetailScreen.newChatKey)
                : find.text('Reply OK only.'),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(find.byType(ChatScreen), findsOneWidget);
          expect(find.byType(ChatAppBar), findsOneWidget);
          expect(find.byType(ChatInput), findsOneWidget);
          expect(
            find.descendant(
              of: find.byType(ChatInput),
              matching: find.byType(EditableText),
            ),
            findsOneWidget,
          );
          final screen = tester.widget<ChatScreen>(find.byType(ChatScreen));
          if (newChat) {
            expect(screen.initialProjectId, 7);
          } else {
            expect(screen.conversationId, 1);
            expect(
              find.descendant(
                of: find.byType(ChatScreen),
                matching: find.text('Saved project reply'),
              ),
              findsOneWidget,
            );
          }
          if (layout.isSplit) {
            expect(tester.state(find.byType(DesktopChatShell)), same(shell));
            final sidebar = tester.widget<ChatSidebar>(
              find.byType(ChatSidebar),
            );
            expect(sidebar.filter, isA<SidebarFavorites>());
            expect(sidebar.selectedConversationId, newChat ? null : 1);
          }

          // System Back must pop the routed chat before the imperative detail.
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
          _expectProjectRows();
          if (layout.isSplit) {
            _expectFullWidthProject(tester);
            expect(tester.state(find.byType(DesktopChatShell)), same(shell));
          }
          expect(tester.takeException(), isNull);
          expect(router.canPop(), isTrue);
        },
      );
    }
  }

  navigationTest('cold /projects keeps Home beneath Projects', (tester) async {
    final router = await _pumpWorkspace(
      tester,
      layout: AppLayoutClass.phone,
      initialLocation: const ProjectsRoute().location,
    );
    expect(find.byType(RuntimeProjectsScreen), findsOneWidget);
    expect(router.canPop(), isTrue);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(ConversationsListScreen), findsOneWidget);
    expect(router.canPop(), isFalse);
    expect(tester.takeException(), isNull);
  });
}
