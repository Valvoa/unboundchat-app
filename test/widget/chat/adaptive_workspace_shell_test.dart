// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar_rail.dart';
import 'package:unboundchat/features/chat/presentation/desktop/desktop_chat_shell.dart';
import 'package:unboundchat/features/chat/presentation/widgets/adaptive_workspace_shell.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_icon.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/list_stagger.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/kbd_badge.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  void testWorkspaceWidgets(String description, WidgetTesterCallback callback) {
    testWidgets(description, (tester) async {
      try {
        await callback(tester);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      }
    });
  }

  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    AppLayoutClass.debugOverride = null;
  });

  testWorkspaceWidgets('mobile contributes no duplicate workspace chrome', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = false;
    AppLayoutClass.debugOverride = AppLayoutClass.phone;
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: AdaptiveWorkspaceShell(
          location: Uri.parse('/chat/42'),
          child: const Text('Routed workspace child'),
        ),
      ),
    );

    expect(find.text('Routed workspace child'), findsOneWidget);
    expect(find.byType(DesktopChatShell), findsNothing);
    expect(find.byType(ChatSidebar), findsNothing);
  });

  testWorkspaceWidgets('desktop keeps one sidebar around the routed child', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = true;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 800);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final (overrides: overrides, db: db) = createTestOverrides();
    addTearDown(db.close);

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ...streamOverrides(conversations: [buildTestConversation()]),
        ],
        child: AdaptiveWorkspaceShell(
          location: Uri.parse('/chat/42'),
          child: const ColoredBox(
            color: Colors.transparent,
            child: Center(child: Text('Routed workspace child')),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(DesktopChatShell), findsOneWidget);
    expect(find.byType(ChatSidebar), findsOneWidget);
    expect(find.text('Routed workspace child'), findsOneWidget);
  });

  testWorkspaceWidgets('touch tablet keeps the chat beside a 320 px sidebar', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = false;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(884, 1104);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final (overrides: overrides, db: db) = createTestOverrides();
    addTearDown(db.close);

    await tester.pumpWidget(
      createTestApp(
        overrides: [...overrides, ...streamOverrides()],
        child: AdaptiveWorkspaceShell(
          location: Uri.parse('/chat/42'),
          child: const Text('Open chat 42'),
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(ChatSidebar), findsOneWidget);
    expect(find.text('Open chat 42'), findsOneWidget);
    expect(tester.getSize(find.byType(ChatSidebar)).width, 320);
  });

  testWorkspaceWidgets(
    'open chat stays routed while a fold narrows and opens again',
    (tester) async {
      PlatformUI.debugIsDesktopOverride = false;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(884, 1104);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      final router = GoRouter(
        initialLocation: '/chat/42',
        routes: [
          GoRoute(
            path: '/',
            builder: (_, state) => AdaptiveWorkspaceShell(
              location: state.uri,
              child: const Text('Conversation list'),
            ),
            routes: [
              GoRoute(
                path: 'chat/:cid',
                builder: (_, state) => AdaptiveWorkspaceShell(
                  location: state.uri,
                  child: const Text('Chat 42'),
                ),
              ),
            ],
          ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [...overrides, ...streamOverrides()],
          child: MaterialApp.router(
            routerConfig: router,
            theme: AppTheme.light,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ChatSidebar), findsOneWidget);
      expect(find.text('Chat 42'), findsOneWidget);
      tester.view.physicalSize = const Size(344, 882);
      await tester.pumpAndSettle();
      expect(router.routeInformationProvider.value.uri.path, '/chat/42');
      expect(find.byType(ChatSidebar), findsNothing);
      expect(find.text('Chat 42'), findsOneWidget);
      router.pop();
      await tester.pumpAndSettle();
      expect(find.text('Conversation list'), findsOneWidget);
      router.go('/chat/42');
      tester.view.physicalSize = const Size(884, 1104);
      await tester.pumpAndSettle();
      expect(find.byType(ChatSidebar), findsOneWidget);
      expect(find.text('Chat 42'), findsOneWidget);
    },
  );

  testWorkspaceWidgets(
    'touch tablet consumes system padding in the chat pane',
    (tester) async {
      PlatformUI.debugIsDesktopOverride = false;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(884, 1104);
      tester.view.padding = const FakeViewPadding(top: 24, bottom: 16);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetPadding);
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      double? topPadding;
      await tester.pumpWidget(
        createTestApp(
          overrides: [...overrides, ...streamOverrides()],
          child: AdaptiveWorkspaceShell(
            location: Uri.parse('/chat/42'),
            child: Builder(
              builder: (context) {
                topPadding = MediaQuery.paddingOf(context).top;
                return const Align(
                  alignment: Alignment.topLeft,
                  child: Text('Open chat 42'),
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();
      expect(topPadding, 0);
      expect(tester.getTopLeft(find.text('Open chat 42')).dy, 24);
      expect(find.byType(KbdBadge), findsNothing);
    },
  );

  testWorkspaceWidgets('auto collapse ends at 900 without a manual toggle', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = true;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(899, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [...overrides, ...streamOverrides()],
        child: AdaptiveWorkspaceShell(
          location: Uri.parse('/chat/42'),
          child: const Text('Open chat 42'),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(ChatSidebarRail), findsOneWidget);
    tester.view.physicalSize = const Size(900, 800);
    await tester.pump();
    expect(find.byType(ChatSidebar), findsOneWidget);
  });

  testWorkspaceWidgets('RTL rail mirrors the expand glyph', (tester) async {
    PlatformUI.debugIsDesktopOverride = true;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(840, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('ar'),
        overrides: [...overrides, ...streamOverrides()],
        child: AdaptiveWorkspaceShell(
          location: Uri.parse('/chat/1'),
          child: const Text('Pane'),
        ),
      ),
    );
    await tester.pump();
    final icon = find.byIcon(AppIcons.panelLeftOpen);
    expect(icon, findsOneWidget);
    expect(
      tester
          .widgetList<Transform>(
            find.ancestor(of: icon, matching: find.byType(Transform)),
          )
          .any((transform) => transform.transform.storage[0] < 0),
      isTrue,
    );
  });

  testWorkspaceWidgets('touch tablet row opens its menu on long press', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = false;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(884, 1104);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ...streamOverrides(
            conversations: [buildTestConversation(title: 'Press me')],
          ),
        ],
        child: AdaptiveWorkspaceShell(
          location: Uri.parse('/chat/1'),
          child: const Text('Open chat 1'),
        ),
      ),
    );
    await tester.pump();
    await tester.longPress(find.text('Press me'));
    await tester.pumpAndSettle();
    expect(find.text('Rename'), findsOneWidget);
  });

  testWorkspaceWidgets('desktop rail collapses below 900 and expands at 900', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = true;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(899, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final (overrides: overrides, db: db) = createTestOverrides();
    addTearDown(db.close);

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ...streamOverrides(conversations: [buildTestConversation()]),
        ],
        child: AdaptiveWorkspaceShell(
          location: Uri.parse('/chat/42'),
          child: const Text('Open chat 42'),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(ChatSidebarRail), findsOneWidget);
    expect(tester.getSize(find.byType(ChatSidebarRail)).width, 64);
    expect(
      tester.getCenter(find.byType(ConversationIconTile).first).dx,
      tester.getRect(find.byType(ChatSidebarRail)).center.dx,
    );

    await tester.tap(find.byIcon(AppIcons.panelLeftOpen));
    await tester.pump();
    expect(find.byType(ChatSidebar), findsOneWidget);
    expect(tester.getSize(find.byType(ChatSidebar)).width, 280);

    tester.view.physicalSize = const Size(900, 800);
    await tester.pump();
    expect(find.byType(ChatSidebar), findsOneWidget);
    expect(tester.getSize(find.byType(ChatSidebar)).width, 280);
    expect(find.text('Open chat 42'), findsOneWidget);
  });

  testWorkspaceWidgets(
    'manual collapse keeps at most nine conversation tiles',
    (tester) async {
      PlatformUI.debugIsDesktopOverride = true;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final (overrides: overrides, db: db) = createTestOverrides();
      addTearDown(db.close);
      final conversations = [
        for (var i = 0; i < 27; i++)
          buildTestConversation(id: i + 1, title: 'Chat $i'),
      ];
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            ...streamOverrides(conversations: conversations),
          ],
          child: AdaptiveWorkspaceShell(
            location: Uri.parse('/chat/1'),
            child: const Text('Open chat 1'),
          ),
        ),
      );
      await tester.pump();

      expect(find.bySemanticsLabel('Collapse sidebar'), findsOneWidget);
      await tester.tap(find.byIcon(AppIcons.panelLeftClose));
      await tester.pump();
      expect(find.byType(ChatSidebarRail), findsOneWidget);
      expect(find.byType(ConversationIconTile), findsNWidgets(9));
      expect(find.bySemanticsLabel('Expand sidebar'), findsOneWidget);
      await tester.tap(find.byIcon(AppIcons.panelLeftOpen));
      await tester.pump();
      expect(find.byType(ChatSidebar), findsOneWidget);
      expect(find.text('Open chat 1'), findsOneWidget);
    },
  );

  testWorkspaceWidgets('sidebar rows reveal only on the first mount', (
    tester,
  ) async {
    FirstViewOnce.clearForTesting();
    PlatformUI.debugIsDesktopOverride = true;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final (overrides: overrides, db: db) = createTestOverrides();
    addTearDown(db.close);
    final conversation = buildTestConversation(title: 'First view');
    Widget workspace() => createTestApp(
      overrides: [
        ...overrides,
        ...streamOverrides(conversations: [conversation]),
      ],
      child: AdaptiveWorkspaceShell(
        location: Uri.parse('/chat/1'),
        child: const Text('Open chat 1'),
      ),
    );

    await tester.pumpWidget(workspace());
    await tester.pump();
    expect(
      tester.widget<StaggeredReveal>(find.byType(StaggeredReveal)).enabled,
      isTrue,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(workspace());
    await tester.pump();
    expect(
      tester.widget<StaggeredReveal>(find.byType(StaggeredReveal)).enabled,
      isFalse,
    );
  });

  testWorkspaceWidgets(
    'sidebar rows built after first reveal are fully visible',
    (tester) async {
      FirstViewOnce.clearForTesting();
      PlatformUI.debugIsDesktopOverride = true;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      final conversations = [
        for (var i = 0; i < 60; i++)
          buildTestConversation(id: i + 1, title: 'Row $i'),
      ];
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            ...streamOverrides(conversations: conversations),
          ],
          child: AdaptiveWorkspaceShell(
            location: Uri.parse('/chat/1'),
            child: const Text('Open chat 1'),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      await tester.drag(find.text('Row 3'), const Offset(0, -1500));
      await tester.pump();
      final reveals = find.byType(StaggeredReveal);
      expect(
        tester.widgetList<StaggeredReveal>(reveals).every((r) => !r.enabled),
        isTrue,
      );
      expect(
        tester
            .widgetList<Opacity>(
              find.descendant(of: reveals, matching: find.byType(Opacity)),
            )
            .every((opacity) => opacity.opacity == 1),
        isTrue,
      );
    },
  );
}
