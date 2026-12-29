// SPDX-License-Identifier: MIT
import 'package:unboundchat/shared/widgets/app_canvas.dart';
import '../../helpers/fake_workspace_file_store.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_unread_divider.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import '../../helpers/design_golden_harness.dart';
// Regression coverage derived from the rejected jump delivery probe.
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
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/animated_message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/jump_to_latest_button.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../scenarios/_harness/scenario_harness.dart';

final _start = DateTime(2026, 9, 20, 10);
Finder _message(int id) => find.byWidgetPredicate(
  (w) => w is AnimatedMessageBubble && w.message.id == id,
);
Future<void> _settle(WidgetTester tester, {int frames = 40}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 25));
  }
}

double _jumpOpacity(WidgetTester tester) {
  final f = find.descendant(
    of: find.byType(JumpToLatestButton),
    matching: find.byType(AnimatedOpacity),
  );
  if (f.evaluate().isEmpty) return -1;
  return tester.widget<AnimatedOpacity>(f.first).opacity;
}

void _expectNewest(WidgetTester tester) {
  final list = tester.getRect(find.byType(ScrollablePositionedList));
  final height = tester
      .widget<ChatMessageList>(find.byType(ChatMessageList))
      .composerHeight;
  expect(
    tester.getRect(_message(240)).bottom,
    closeTo(list.bottom - height - 8, 2),
  );
  expect(_jumpOpacity(tester), 0);
}

void _expectMessageVisible(WidgetTester tester) {
  final list = tester.getRect(find.byType(ScrollablePositionedList));
  expect(
    find
        .byType(AnimatedMessageBubble)
        .evaluate()
        .any((e) => tester.getRect(find.byWidget(e.widget)).overlaps(list)),
    isTrue,
  );
}

void main() {
  setUp(() async {
    await initTestPreferences();
    AppMotionFx.debugAmbientLoopsEnabled = false;
  });
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    AppMotionFx.debugAmbientLoopsEnabled = true;
  });

  Future<(GoRouter, int)> mount(
    WidgetTester tester, {
    required bool desktop,
    DateTime? lastReadAt,
    String? location,
    Object? extra,
    ThemeData? theme,
    double textScale = 1,
    int messageCount = 240,
    bool animations = false,
  }) async {
    PlatformUI.debugIsDesktopOverride = desktop;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = desktop
        ? const Size(1280, 800)
        : const Size(412, 892);
    addTearDown(tester.view.reset);
    final fixture = createTestOverrides();
    addTearDown(() => tester.runAsync(fixture.db.close));
    final conversation = await insertTestConversation(
      fixture.db,
      title: 'Notes',
    );
    await fixture.db.transaction(() async {
      for (var i = 0; i < messageCount; i++) {
        await fixture.db
            .into(fixture.db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: conversation.id,
                role: i.isEven ? MessageRole.user : MessageRole.assistant,
                status: MessageStatus.sent,
                content: i == 199
                    ? 'Here is a longer reply where the needle sits in the middle of a sentence, and a second needle follows later so current and other matches can be compared.'
                    : 'Line $i. ${List.filled(i % 3 + 1, 'Short reply.').join(' ')}',
                createdAt: Value(_start.add(Duration(minutes: i))),
              ),
            );
      }
      await (fixture.db.update(fixture.db.conversations)
            ..where((row) => row.id.equals(conversation.id)))
          .write(ConversationsCompanion(lastReadAt: Value(lastReadAt)));
    });
    final router = GoRouter(
      initialLocation: location ?? '/',
      initialExtra: extra,
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const Scaffold(body: Text('Home')),
        ),
        GoRoute(
          path: '/chat/:id',
          // Like the app router's page Builder, this depends on layout, so a
          // resize rebuilds it and a URI-only link yields a NEW target object.
          builder: (_, state) => Builder(
            builder: (context) {
              MediaQuery.sizeOf(context);
              return ChatScreen(
                conversationId: int.parse(state.pathParameters['id']!),
                searchNavigationTarget: state.extra is SearchNavigationTarget
                    ? state.extra as SearchNavigationTarget
                    : state.uri.queryParameters['message'] != null
                    ? SearchNavigationTarget(
                        conversationId: int.parse(state.pathParameters['id']!),
                        messageId: int.tryParse(
                          state.uri.queryParameters['message']!,
                        ),
                      )
                    : null,
              );
            },
          ),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...fixture.overrides,
          ...streamOverrides(settled: true),
          ...workspaceOverrides(FakeWorkspaceFileStore()),
        ],
        child: MaterialApp.router(
          debugShowCheckedModeBanner: false,
          routerConfig: router,
          theme: theme ?? AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              disableAnimations: !animations,
              textScaler: TextScaler.linear(textScale),
            ),
            child: AppCanvas(child: child!),
          ),
        ),
      ),
    );
    await _settle(tester);
    return (router, conversation.id);
  }

  for (final desktop in [false, true]) {
    for (final animations in [false, true]) {
      testWidgets(
        'Latest from message 200 has no duplicate keys and clears composer '
        'desktop=$desktop animations=$animations',
        (tester) async {
          await loadDesignGoldenFonts();
          final (router, cid) = await mount(
            tester,
            desktop: desktop,
            animations: animations,
          );
          router.go('/chat/$cid?message=200');
          await _settle(tester);
          expect(_jumpOpacity(tester), 1);
          await tester.tap(find.byType(JumpToLatestButton));
          await _settle(tester);
          expect(tester.takeException(), isNull);
          _expectNewest(tester);
          if (animations) {
            await expectLater(
              find.byType(MaterialApp),
              matchesGoldenFile(
                'goldens/latest_landing_light_${desktop ? 'desktop' : 'phone'}.png',
              ),
            );
          }
          await drainAnimations(tester);
        },
      );
    }
  }

  for (final desktop in [false, true]) {
    testWidgets('P1 notification for newest reply desktop=$desktop', (
      tester,
    ) async {
      final (router, cid) = await mount(tester, desktop: desktop);
      router.go(
        '/chat/$cid',
        extra: SearchNavigationTarget(conversationId: cid, messageId: 240),
      );
      await _settle(tester);
      _expectNewest(tester);
      // Reader scrolls toward newest as far as possible.
      await tester.drag(
        find.byType(ScrollablePositionedList),
        const Offset(0, -3000),
      );
      await _settle(tester);
      _expectMessageVisible(tester);
      await drainAnimations(tester);
    });

    testWidgets('P2 two unread replies desktop=$desktop', (tester) async {
      final (router, cid) = await mount(
        tester,
        desktop: desktop,
        lastReadAt: _start.add(const Duration(minutes: 236, seconds: 30)),
      );
      router.go('/chat/$cid');
      await _settle(tester);
      _expectNewest(tester);
      final divider = find.byType(HermesUnreadDivider);
      expect(
        tester.getRect(divider).top,
        greaterThanOrEqualTo(
          tester.getRect(find.byType(ScrollablePositionedList)).top,
        ),
      );
      expect(
        tester.getRect(divider).bottom,
        lessThanOrEqualTo(tester.getRect(_message(238)).top),
      );
      await tester.drag(
        find.byType(ScrollablePositionedList),
        const Offset(0, -3000),
      );
      await _settle(tester);
      _expectMessageVisible(tester);
      await drainAnimations(tester);
    });
  }

  testWidgets('clearing the unread divider keeps the first unread bubble', (
    tester,
  ) async {
    final (router, cid) = await mount(
      tester,
      desktop: false,
      lastReadAt: _start.add(const Duration(minutes: 200, seconds: 30)),
    );
    router.go('/chat/$cid');
    await _settle(tester, frames: 80);
    expect(find.byType(HermesUnreadDivider), findsOneWidget);
    final before = tester.state(_message(202));
    router.go(
      '/chat/$cid',
      extra: SearchNavigationTarget(conversationId: cid, messageId: 202),
    );
    await _settle(tester, frames: 80);
    expect(find.byType(HermesUnreadDivider), findsNothing);
    expect(identical(before, tester.state(_message(202))), isTrue);
    await drainAnimations(tester);
  });

  for (final desktop in [false, true]) {
    testWidgets('animated Latest after a manual scroll-up does not snap '
        'desktop=$desktop', (tester) async {
      final (router, cid) = await mount(
        tester,
        desktop: desktop,
        animations: true,
      );
      router.go('/chat/$cid');
      await _settle(tester);
      final list = find.byType(ScrollablePositionedList);
      final gesture = await tester.startGesture(tester.getCenter(list));
      for (var i = 0; i < 20; i++) {
        await gesture.moveBy(const Offset(0, 35));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await gesture.up();
      await _settle(tester);
      await tester.tap(find.byType(JumpToLatestButton));
      double? last;
      var largestStep = 0.0;
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        final bubble = _message(240);
        if (bubble.evaluate().isEmpty) continue;
        final bottom = tester.getRect(bubble).bottom;
        if (last != null && (bottom - last).abs() > largestStep) {
          largestStep = (bottom - last).abs();
        }
        last = bottom;
      }
      await _settle(tester);
      expect(largestStep, lessThan(100));
      _expectNewest(tester);
      await drainAnimations(tester);
    });
  }

  testWidgets('P4 remount of bubbles when the target changes', (tester) async {
    final (router, cid) = await mount(tester, desktop: false);
    router.go(
      '/chat/$cid',
      extra: SearchNavigationTarget(conversationId: cid, messageId: 200),
    );
    await _settle(tester);
    final before = tester.state(_message(201));
    router.go(
      '/chat/$cid',
      extra: SearchNavigationTarget(conversationId: cid, messageId: 201),
    );
    await _settle(tester);
    final after = tester.state(_message(201));
    expect(identical(before, after), isTrue);
    await drainAnimations(tester);
  });

  testWidgets(
    'P3 response completion leaves no anchor and keeps Latest hidden',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(400, 600);
      addTearDown(tester.view.reset);
      final messages = List.generate(
        20,
        (i) => buildTestMessage(
          id: i + 1,
          role: i.isEven ? MessageRole.user : MessageRole.assistant,
          content: 'm$i',
        ),
      );
      final c = ChatScrollController(
        scrollTargetMessageId: null,
        onScrolledToTarget: () {},
        reduceMotion: () => true,
      );
      addTearDown(c.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LayoutBuilder(
              builder: (context, constraints) {
                c.setViewportExtent(constraints.maxHeight);
                return NotificationListener<ScrollMetricsNotification>(
                  onNotification: c.onScrollMetricsNotification,
                  child: NotificationListener<ScrollNotification>(
                    onNotification: c.onScrollNotification,
                    child: ScrollablePositionedList.builder(
                      reverse: true,
                      itemCount: messages.length,
                      itemScrollController: c.itemScrollController,
                      itemPositionsListener: c.itemPositionsListener,
                      scrollOffsetController: c.scrollOffsetController,
                      itemBuilder: (context, index) {
                        final m = messages[messages.length - 1 - index];
                        return SizedBox(
                          key: ValueKey<int>(m.id),
                          height: 60,
                          child: Text(m.content),
                        );
                      },
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      );
      for (var i = 0; i < 10; i++) {
        tester.binding.scheduleFrame();
        await tester.pump(const Duration(milliseconds: 50));
      }
      c.pendingScrollToUserMessageId = 19; // user message, reply id 20 below it
      c.scrollToResponseStart(getMessages: () => messages);
      for (var i = 0; i < 10; i++) {
        tester.binding.scheduleFrame();
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(c.anchoredMessageId, isNull);
      expect(c.messageAnchor.value, isFalse);
      expect(c.distanceFromLatest.value, lessThanOrEqualTo(400));
      final scrollable = find.byType(Scrollable).first;
      final position = tester.state<ScrollableState>(scrollable).position;
      position.jumpTo(position.pixels + 120);
      await tester.pump();
      c.followStreamingGrowth();
      await tester.pumpAndSettle();
      expect(c.distanceFromLatest.value, 0);
      c.dispose();
    },
  );

  testWidgets('P5 Hermes history remount with the same controller', (
    tester,
  ) async {
    final controller = HermesMessageHistoryController();
    addTearDown(controller.dispose);
    final msgs = List.generate(
      30,
      (i) => buildTestMessage(
        id: i + 1,
        role: MessageRole.assistant,
        content: 'Reply $i',
      ),
    );
    Widget app(bool show) => createTestApp(
      overrides: const [],
      child: Scaffold(
        body: show
            ? HermesMessageHistory(messages: msgs, controller: controller)
            : const Text('failed'),
      ),
    );
    await tester.pumpWidget(app(true));
    await tester.pumpAndSettle();
    await tester.pumpWidget(app(false)); // e.g. a transient rich-stream error
    await tester.pumpAndSettle();
    await tester.pumpWidget(app(true)); // stream recovers, same controller
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    controller.scrollToMessage(
      messageIndex: 3,
      messageCount: msgs.length,
      duration: Duration.zero,
    );
    await tester.pumpAndSettle();
    final top = tester
        .getTopLeft(find.byKey(const ValueKey('hermes-message-4')))
        .dy;
    expect(top, closeTo(0, 18));
  });

  testWidgets('P6 non-pointer scroll while anchored', (tester) async {
    final handle = tester.ensureSemantics();
    final (router, cid) = await mount(tester, desktop: false);
    router.go(
      '/chat/$cid',
      extra: SearchNavigationTarget(conversationId: cid, messageId: 200),
    );
    await _settle(tester);
    final scrollable = find
        .descendant(
          of: find.byType(ScrollablePositionedList),
          matching: find.byType(Scrollable),
        )
        .first;
    final position = tester.state<ScrollableState>(scrollable).position;
    final start = position.pixels;
    // What keyboard ScrollAction / a TalkBack scroll action / ensureVisible do:
    position.jumpTo(start + 300);
    await _settle(tester);
    expect(position.pixels, closeTo(start + 300, 2));
    handle.dispose();
    await drainAnimations(tester);
  });
  for (final action in ['semantics', 'keyboard', 'focus']) {
    testWidgets('$action scrolling releases a settling jump', (tester) async {
      final handle = tester.ensureSemantics();

      final (router, cid) = await mount(tester, desktop: action == 'keyboard');
      router.go('/chat/$cid?message=200');
      await _settle(tester, frames: 8);
      final list = find.byType(ScrollablePositionedList);
      final scrollable = find
          .descendant(of: list, matching: find.byType(Scrollable))
          .first;
      final position = tester.state<ScrollableState>(scrollable).position;
      final before = position.pixels;
      if (action == 'semantics') {
        tester.semantics.performAction(
          find.semantics.byAction(SemanticsAction.scrollUp).first,
          SemanticsAction.scrollUp,
        );
      } else if (action == 'keyboard') {
        final context = tester.element(_message(200));
        Actions.invoke(
          context,
          const ScrollIntent(
            direction: AxisDirection.up,
            type: ScrollIncrementType.page,
          ),
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      } else {
        await Scrollable.ensureVisible(
          tester.element(_message(203)),
          alignment: .5,
        );
      }
      await _settle(tester, frames: 8);
      final moved = position.pixels;
      expect((moved - before).abs(), greaterThan(20));
      expect(
        tester
            .widget<ChatMessageList>(find.byType(ChatMessageList))
            .scroll
            .anchoredMessageId,
        isNull,
      );
      await _settle(tester);
      expect(position.pixels, closeTo(moved, 2));
      handle.dispose();
      await drainAnimations(tester);
    });
  }

  testWidgets('Latest uses actual distance after a newest notification jump', (
    tester,
  ) async {
    final (router, cid) = await mount(tester, desktop: true);
    router.go('/chat/$cid?message=240');
    await _settle(tester, frames: 8);
    final scroll = tester
        .widget<ChatMessageList>(find.byType(ChatMessageList))
        .scroll;
    final position = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position;
    position.jumpTo(position.pixels + 350);
    await _settle(tester, frames: 8);
    expect(scroll.distanceFromLatest.value, closeTo(350, 2));
    expect(_jumpOpacity(tester), 0);
    position.jumpTo(position.pixels + 100);
    await _settle(tester, frames: 8);
    expect(scroll.distanceFromLatest.value, closeTo(450, 2));
    expect(_jumpOpacity(tester), 1);
    await drainAnimations(tester);
  });

  testWidgets('an equal URI-only target stays consumed after a route rebuild', (
    tester,
  ) async {
    final (router, cid) = await mount(tester, desktop: true);
    router.go('/chat/$cid?message=200');
    await _settle(tester);
    final scrollable = find.byType(Scrollable).first;
    final position = tester.state<ScrollableState>(scrollable).position;
    position.jumpTo(position.pixels + 120);
    await _settle(tester, frames: 8);
    final before = position.pixels;
    // A layout change rebuilds the route page, as AppLayoutClass does.
    tester.view.physicalSize = const Size(1270, 800);
    await _settle(tester);
    expect(position.pixels, closeTo(before, 2));
    await drainAnimations(tester);
  });

  testWidgets('unread opening stops after ten automatic pages', (tester) async {
    final (router, cid) = await mount(
      tester,
      desktop: false,
      messageCount: 750,
      lastReadAt: _start,
    );
    router.go('/chat/$cid');
    await _settle(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ChatMessageList)),
    );
    final page = container.read(paginatedMessagesProvider(cid));
    expect(page.messages.length, 550);
    expect(page.hasMoreMessages, isTrue);
    expect(find.byType(HermesUnreadDivider), findsOneWidget);
    final divider = tester.getRect(find.byType(HermesUnreadDivider));
    expect(
      divider.top,
      closeTo(
        tester.getRect(find.byType(ScrollablePositionedList)).top +
            AppSpacing.m,
        2,
      ),
    );
    await drainAnimations(tester);
  });

  for (final dark in [false, true]) {
    for (final desktop in [false, true]) {
      testWidgets('real find landing dark=$dark desktop=$desktop', (
        tester,
      ) async {
        await loadDesignGoldenFonts();
        // Cached themes retain the platform density from their first use.
        PlatformUI.debugIsDesktopOverride = desktop;
        final (router, cid) = await mount(
          tester,
          desktop: desktop,
          theme: dark ? AppTheme.buildDark() : AppTheme.buildLight(),
          textScale: desktop ? 1 : 2,
        );
        const text =
            'Here is a longer reply where the needle sits in the middle of a sentence, and a second needle follows later so current and other matches can be compared.';
        final at = text.indexOf('needle');
        router.go(
          '/chat/$cid',
          extra: SearchNavigationTarget(
            conversationId: cid,
            messageId: 200,
            query: 'needle',
            contentRange: SearchTextRange(start: at, end: at + 6),
          ),
        );
        await _settle(tester);
        expect(
          Theme.of(tester.element(_message(200))).brightness,
          dark ? Brightness.dark : Brightness.light,
        );
        expect(SearchHighlightKey.currentKey?.currentContext, isNotNull);
        if (desktop) {
          expect(
            tester
                .getSize(find.byKey(const ValueKey('chat-message-frame-200')))
                .width,
            AppLayout.chatMeasure - 2 * AppLayout.chatTranscriptGutter,
          );
        }
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            'goldens/message_landing_${dark ? 'dark' : 'light'}_${desktop ? 'desktop' : 'phone'}.png',
          ),
        );
        await drainAnimations(tester);
      });
    }
  }
}
