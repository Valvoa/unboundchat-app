// SPDX-License-Identifier: MIT
import 'package:unboundchat/core/config/spacing.dart';
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/animated_message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_unread_divider.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/home_shell_gate.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';

import '../../helpers/test_data_builders.dart';
import '../../widget/chat/helpers/search_span_inspection.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_search_bar.dart';
import '../_harness/scenario_harness.dart';

final _start = DateTime(2026, 9, 20, 10);

Finder _message(int id) => find.byWidgetPredicate(
  (widget) => widget is AnimatedMessageBubble && widget.message.id == id,
);

void _expectAtTop(WidgetTester tester, int id) {
  expect(_message(id), findsOneWidget);
  expect(
    tester.getTopLeft(_message(id)).dy,
    closeTo(
      tester.getTopLeft(find.byType(ScrollablePositionedList)).dy +
          AppSpacing.m,
      2,
    ),
    reason: 'message $id must START at the viewport top',
  );
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 40; i++) {
    // Notification target validation reads real Drift I/O before routing.
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 25));
  }
}

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
    AppMotionFx.debugAmbientLoopsEnabled = false;
  });
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    AppMotionFx.debugAmbientLoopsEnabled = true;
  });

  Future<(GoRouter, AgentRunNotificationService, int, AppDatabase)> mount(
    WidgetTester tester, {
    String initialLocation = '/',
    DateTime? lastReadAt,
    bool coldTap = false,
  }) async {
    final fixture = createTestOverrides();
    addTearDown(() => tester.runAsync(fixture.db.close));
    final conversation = await insertTestConversation(
      fixture.db,
      title: 'Notes',
    );
    await fixture.db.transaction(() async {
      for (var i = 0; i < 240; i++) {
        await fixture.db
            .into(fixture.db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: conversation.id,
                role: MessageRole.assistant,
                status: MessageStatus.sent,
                content: i == 4
                    ? 'A needle here, then another needle.'
                    : 'Line $i. ${List.filled(i % 5 + 1, 'A varied height reply.').join(' ')}',
                createdAt: Value(_start.add(Duration(minutes: i))),
              ),
            );
      }
      await (fixture.db.update(fixture.db.conversations)
            ..where((row) => row.id.equals(conversation.id)))
          .write(ConversationsCompanion(lastReadAt: Value(lastReadAt)));
    });

    late BuildContext rootContext;
    final router = GoRouter(
      initialLocation: initialLocation,
      routes: [
        GoRoute(
          path: '/',
          builder: (context, state) {
            rootContext = context;
            return const Scaffold(body: Text('Home'));
          },
        ),
        GoRoute(path: '/search', builder: (_, _) => const SearchScreen()),
        GoRoute(
          path: '/chat/:id',
          builder: (_, state) => ChatScreen(
            conversationId: int.parse(state.pathParameters['id']!),
            searchNavigationTarget: state.extra is SearchNavigationTarget
                ? state.extra as SearchNavigationTarget
                : null,
          ),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [...fixture.overrides, ...streamOverrides(settled: true)],
        child: MaterialApp.router(
          routerConfig: router,
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: child!,
          ),
        ),
      ),
    );

    await _settle(tester);

    late AgentRunNotificationService notifications;
    await tester.runAsync(() async {
      notifications = AgentRunNotificationService(
        runs: const Stream<List<AgentRun>>.empty(),
        resolveMessageTarget: (id) async {
          final message = await (fixture.db.select(
            fixture.db.messages,
          )..where((row) => row.id.equals(id))).getSingleOrNull();
          return message == null || message.isDeleted
              ? null
              : SearchNavigationTarget(
                  conversationId: message.conversationId,
                  messageId: message.id,
                );
        },
        decodeMetadata: (_) => {},
        notify: (_, _, _) async {},
        isSupportedPlatform: () => true,
      );
      addTearDown(notifications.dispose);
      if (initialLocation == '/') {
        final subscription = listenForChatNotificationTaps(
          rootContext,
          notifications,
        );
        addTearDown(subscription.cancel);
        if (coldTap) {
          BackgroundStreamingService.handleNotificationPayload(
            'chat:${conversation.id}:5',
          );
        }
      }
      await notifications.initialize();
    });
    return (router, notifications, conversation.id, fixture.db);
  }

  for (final cold in [false, true]) {
    testWidgets('notification payload routes to message start, cold=$cold', (
      tester,
    ) async {
      final (_, _, cid, _) = await mount(tester, coldTap: cold);
      if (!cold) {
        await tester.runAsync(() async {
          BackgroundStreamingService.handleNotificationPayload('chat:$cid:5');
          await Future<void>.delayed(Duration.zero);
        });
      }

      await _settle(tester);

      _expectAtTop(tester, 5);
      expect(SearchHighlightKey.currentKey, isNull);
      await drainAnimations(tester);
    });
  }

  testWidgets('already posted scheduled delivery routes to message start', (
    tester,
  ) async {
    final (_, notifications, _, _) = await mount(tester);
    await tester.runAsync(() async {
      BackgroundStreamingService.handleNotificationPayload(
        'agentCron:job-uuid:5',
      );
      await notifications.flushPendingNotifications();
      await Future<void>.delayed(Duration.zero);
    });
    await _settle(tester);
    _expectAtTop(tester, 5);
    await drainAnimations(tester);
  });

  testWidgets('unread opens FIRST unread across older pages', (tester) async {
    await mount(
      tester,
      initialLocation: '/chat/1',
      lastReadAt: _start.add(const Duration(minutes: 3)),
    );
    await _settle(tester);
    final divider = find.byType(HermesUnreadDivider);
    expect(
      tester.getRect(divider).top,
      closeTo(
        tester.getRect(find.byType(ScrollablePositionedList)).top +
            AppSpacing.m,
        2,
      ),
    );
    expect(
      tester.getRect(divider).bottom,
      lessThanOrEqualTo(tester.getRect(_message(5)).top),
    );
    await drainAnimations(tester);
  });

  testWidgets('Messages search result opens exact row with current highlight', (
    tester,
  ) async {
    await mount(tester, initialLocation: '/search');
    await tester.enterText(find.byType(TextField).first, 'needle');
    await tester.pump(const Duration(milliseconds: 350));
    await _settle(tester);
    await tester.tap(find.text('Messages').first);
    await _settle(tester);
    await tester.tap(find.text('Notes').first);
    await _settle(tester);
    expect(find.byType(ConversationSearchBar), findsOneWidget);
    expect(find.text('1 of 2'), findsOneWidget);
    expect(SearchHighlightKey.currentKey?.currentContext, isNotNull);
    expect(searchSpans(tester, 'needle'), hasLength(2));
    await drainAnimations(tester);
  });

  testWidgets('missing target stays readable and can arrive later', (
    tester,
  ) async {
    final (router, _, cid, db) = await mount(tester);
    router.go(
      '/chat/$cid',
      extra: SearchNavigationTarget(conversationId: cid, messageId: 999),
    );
    await _settle(tester);
    expect(tester.takeException(), isNull);
    expect(find.byType(ScrollablePositionedList), findsOneWidget);
    expect(_message(240), findsOneWidget);
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            id: const Value(999),
            conversationId: cid,
            role: MessageRole.assistant,
            status: MessageStatus.sent,
            content: 'A late synced reply.',
            createdAt: Value(_start.add(const Duration(days: 1))),
          ),
        );
    await _settle(tester);
    expect(_message(999), findsOneWidget);
    expect(
      tester.getRect(_message(999)).bottom,
      lessThanOrEqualTo(
        tester.getRect(find.byType(ScrollablePositionedList)).bottom,
      ),
    );
    await drainAnimations(tester);
  });

  for (final mark in [null, _start.add(const Duration(days: 1))]) {
    testWidgets('no unread boundary keeps latest, lastReadAt=$mark', (
      tester,
    ) async {
      await mount(tester, initialLocation: '/chat/1', lastReadAt: mark);
      await _settle(tester);
      expect(_message(240), findsOneWidget);
      expect(_message(5), findsNothing);
      expect(tester.takeException(), isNull);
      await drainAnimations(tester);
    });
  }

  testWidgets('notification target wins over an earlier unread boundary', (
    tester,
  ) async {
    final (_, _, cid, _) = await mount(
      tester,
      lastReadAt: _start.add(const Duration(minutes: 1)),
    );
    await tester.runAsync(() async {
      BackgroundStreamingService.handleNotificationPayload('chat:$cid:6');
      await Future<void>.delayed(Duration.zero);
    });
    await _settle(tester);
    _expectAtTop(tester, 6);
    await drainAnimations(tester);
  });

  testWidgets('a new target in the already open chat still jumps', (
    tester,
  ) async {
    final (router, _, cid, _) = await mount(tester);
    router.go(
      '/chat/$cid?message=5',
      extra: SearchNavigationTarget(conversationId: cid, messageId: 5),
    );
    await _settle(tester);
    _expectAtTop(tester, 5);
    router.go(
      '/chat/$cid?message=6',
      extra: SearchNavigationTarget(conversationId: cid, messageId: 6),
    );
    await _settle(tester);
    _expectAtTop(tester, 6);
    await drainAnimations(tester);
  });
}
