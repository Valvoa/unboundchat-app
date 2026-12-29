// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar_rail.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/shortcuts/keyboard_shortcuts.dart';
import 'package:unboundchat/features/chat/presentation/desktop/desktop_chat_shell.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_row.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    PlatformUI.debugIsMacOSOverride = null;
  });

  for (final macOS in [false, true]) {
    testWidgets(
      '${macOS ? 'Meta' : 'Ctrl'} K pushes search over the current chat',
      (tester) async {
        PlatformUI.debugIsDesktopOverride = true;
        PlatformUI.debugIsMacOSOverride = macOS;
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1200, 800);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        final router = GoRouter(
          initialLocation: '/chat/42',
          routes: [
            GoRoute(path: '/', builder: (_, _) => const Text('Home')),
            GoRoute(
              path: '/chat/:id',
              builder: (_, state) => DesktopChatShell(
                location: state.uri,
                selectedConversationId: null,
                child: const Text('Chat 42'),
              ),
            ),
            GoRoute(
              path: '/search',
              builder: (context, _) => TextButton(
                onPressed: () => context.go('/chat/43'),
                child: const Text('Search palette'),
              ),
            ),
            GoRoute(
              path: '/settings',
              builder: (_, _) => const Text('Settings'),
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
        await tester.pump();
        if (macOS) {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        } else {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        }
        await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
        await tester.sendKeyUpEvent(
          macOS ? LogicalKeyboardKey.metaLeft : LogicalKeyboardKey.controlLeft,
        );
        await tester.pumpAndSettle();
        expect(find.text('Search palette'), findsOneWidget);
        expect(
          GoRouterState.of(
            tester.element(find.text('Search palette')),
          ).uri.path,
          '/search',
        );
        router.pop();
        await tester.pumpAndSettle();
        expect(router.routeInformationProvider.value.uri.path, '/chat/42');
        expect(find.text('Chat 42'), findsOneWidget);

        unawaited(router.push('/search'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Search palette'));
        await tester.pumpAndSettle();
        expect(router.routeInformationProvider.value.uri.path, '/chat/43');

        await tester.tap(find.bySemanticsLabel('Collapse sidebar'));
        await tester.pump();
        expect(find.byType(ChatSidebarRail), findsOneWidget);
        router.go('/settings');
        await tester.pumpAndSettle();
        router.go('/chat/42');
        await tester.pumpAndSettle();
        expect(find.byType(ChatSidebarRail), findsOneWidget);
      },
    );
  }

  testWidgets('Ctrl K opens search', (tester) async {
    var opened = 0;
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: AppShortcutsWrapper(
          onNewConversation: () {},
          onOpenSettings: () {},
          onOpenSearch: () => opened++,
          child: const Scaffold(body: Text('Workspace')),
        ),
      ),
    );

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(opened, 1);
  });

  testWidgets('swipe toward end bookmarks; short swipe does nothing', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = false;
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final conversation = buildTestConversation(title: 'Swipe target');
    var bookmarkCount = 0;
    var deleteCount = 0;
    await tester.pumpWidget(
      createTestApp(
        overrides: [...overrides, ...streamOverrides()],
        child: Scaffold(
          body: ConversationRow(
            conversation: conversation,
            onTap: () {},
            onContextMenu: (_) {},
            onDelete: () async {
              deleteCount++;
              return true;
            },
            onBookmark: () async => bookmarkCount++,
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.drag(find.byType(ConversationRow), const Offset(50, 0));
    await tester.pump(const Duration(milliseconds: 400));
    expect(bookmarkCount, 0);
    expect(deleteCount, 0);

    await tester.drag(find.byType(ConversationRow), const Offset(160, 0));
    await tester.pump(const Duration(milliseconds: 400));
    expect(bookmarkCount, 1);
    expect(deleteCount, 0);
  });

  testWidgets('RTL mirrors bookmark swipe', (tester) async {
    PlatformUI.debugIsDesktopOverride = false;
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    var bookmarks = 0;
    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('ar'),
        overrides: [...overrides, ...streamOverrides()],
        child: Scaffold(
          body: ConversationRow(
            conversation: buildTestConversation(title: 'RTL swipe'),
            onTap: () {},
            onContextMenu: (_) {},
            onDelete: () async => false,
            onBookmark: () async => bookmarks++,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.drag(find.byType(ConversationRow), const Offset(-160, 0));
    await tester.pump(const Duration(milliseconds: 400));
    expect(bookmarks, 1);
  });

  testWidgets('swipe toward start asks before deleting', (tester) async {
    PlatformUI.debugIsDesktopOverride = false;
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    var deletes = 0;
    await tester.pumpWidget(
      createTestApp(
        overrides: [...overrides, ...streamOverrides()],
        child: Scaffold(
          body: ConversationRow(
            conversation: buildTestConversation(title: 'Delete target'),
            onTap: () {},
            onContextMenu: (_) {},
            onDelete: () async {
              deletes++;
              return true;
            },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.drag(find.byType(ConversationRow), const Offset(-160, 0));
    await tester.pumpAndSettle();

    final l10n = lookupAppLocalizations(const Locale('en'));
    expect(find.text(l10n.deleteConversation), findsOneWidget);
    expect(deletes, 0);
    await tester.tap(find.text(l10n.cancel));
    await tester.pumpAndSettle();
    expect(deletes, 0);
  });
}
