// SPDX-License-Identifier: MIT
import 'dart:ui' show SemanticsAction;
import 'package:drift/drift.dart' show Value;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';
import 'package:unboundchat/features/chat/presentation/widgets/jump_to_latest_button.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';
import 'helpers/hermes_rich_message_fixture.dart';

late List<Override> _overrides;

final _start = DateTime.utc(2026, 1, 2);
List<Message> _messages(int count) => [
  for (var i = 1; i <= count; i++)
    buildTestMessage(
      id: i,
      role: MessageRole.assistant,
      createdAt: _start.add(Duration(minutes: i)),
      content: 'Message $i. A representative reply with enough text to wrap.',
    ),
];

Future<void> _pump(
  WidgetTester tester,
  HermesMessageHistoryController controller, {
  List<Message>? messages,
  bool ready = true,
  bool reduced = true,
  SearchNavigationTarget? target,
  DateTime? unreadSince,
  TextDirection direction = TextDirection.ltr,
  double siblingHeight = 0,
}) async {
  await tester.pumpWidget(
    createTestApp(
      overrides: _overrides,
      child: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
          child: Directionality(
            textDirection: direction,
            child: Scaffold(
              body: Column(
                children: [
                  Expanded(
                    child: HermesMessageHistory(
                      controller: controller,
                      messages: messages ?? _messages(60),
                      historyReady: ready,
                      searchNavigationTarget: target,
                      unreadSince: unreadSince,
                    ),
                  ),
                  SizedBox(
                    key: const ValueKey('sibling'),
                    height: siblingHeight,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

void _visible(WidgetTester tester, bool visible) {
  expect(find.byType(JumpToLatestButton), findsOneWidget);
  expect(
    tester
        .widget<IgnorePointer>(
          find.descendant(
            of: find.byType(JumpToLatestButton),
            matching: find.byType(IgnorePointer),
          ),
        )
        .ignoring,
    !visible,
  );
  expect(
    tester
        .widget<AnimatedOpacity>(
          find.descendant(
            of: find.byType(JumpToLatestButton),
            matching: find.byType(AnimatedOpacity),
          ),
        )
        .opacity,
    visible ? 1 : 0,
  );
}

void _newest(WidgetTester tester, int id) {
  final list = tester.widget<ScrollablePositionedList>(
    find.byType(ScrollablePositionedList),
  );
  expect(
    list.itemPositionsNotifier!.itemPositions.value.any((p) => p.index == 0),
    isTrue,
  );
  final viewport = tester.getRect(find.byType(ScrollablePositionedList));
  final bubble = tester.getRect(find.byKey(ValueKey('hermes-message-$id')));
  expect(bubble.top, greaterThanOrEqualTo(viewport.top));
  expect(bubble.bottom, lessThanOrEqualTo(viewport.bottom));
  _visible(tester, false);
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async {
    await initTestPreferences();
    final setup = createTestOverrides();
    _overrides = setup.overrides;
    addTearDown(setup.db.close);
  });

  testWidgets('old Hermes review target shows Latest', (tester) async {
    final semantics = tester.ensureSemantics();
    final controller = HermesMessageHistoryController();
    addTearDown(controller.dispose);
    await _pump(tester, controller);
    await tester.pumpAndSettle();
    controller.scrollToMessage(
      messageIndex: 3,
      messageCount: 60,
      duration: Duration.zero,
      revealDelivery: true,
    );
    await tester.pumpAndSettle();
    _visible(tester, true);
    expect(find.bySemanticsLabel('Jump to latest'), findsOneWidget);
    semantics.dispose();
  });

  for (final reduced in [false, true]) {
    testWidgets(
      'one Latest tap releases search and follows arrivals reduced=$reduced',
      (tester) async {
        final controller = HermesMessageHistoryController();
        addTearDown(controller.dispose);
        const target = SearchNavigationTarget(conversationId: 1, messageId: 4);
        await _pump(tester, controller, reduced: reduced, target: target);
        await tester.pumpAndSettle();
        _visible(tester, true);
        await tester.tap(find.byType(JumpToLatestButton));
        await tester.pumpAndSettle();
        _newest(tester, 60);
        await _pump(tester, controller, reduced: reduced, target: target);
        await tester.pumpAndSettle();
        _newest(tester, 60);
        await _pump(
          tester,
          controller,
          reduced: reduced,
          target: target,
          messages: _messages(61),
        );
        await tester.pumpAndSettle();
        _newest(tester, 61);
      },
    );
  }

  testWidgets('bottom has no Latest semantics', (tester) async {
    final semantics = tester.ensureSemantics();
    final controller = HermesMessageHistoryController();
    addTearDown(controller.dispose);
    await _pump(tester, controller);
    await tester.pumpAndSettle();
    _newest(tester, 60);
    expect(find.bySemanticsLabel('Jump to latest'), findsNothing);
    semantics.dispose();
  });

  testWidgets('loading never builds Latest or flashes it after data arrives', (
    tester,
  ) async {
    final controller = HermesMessageHistoryController();
    addTearDown(controller.dispose);
    await _pump(tester, controller);
    await tester.pumpAndSettle();
    controller.scrollToMessage(
      messageIndex: 3,
      messageCount: 60,
      duration: Duration.zero,
    );
    await tester.pumpAndSettle();
    _visible(tester, true);
    await _pump(tester, controller, messages: [], ready: false);
    expect(find.byType(JumpToLatestButton), findsNothing);
    await _pump(tester, controller);
    for (var frame = 0; frame < 10; frame++) {
      await tester.pump(const Duration(milliseconds: 20));
      _visible(tester, false);
    }
  });

  testWidgets('unloaded search stays hidden until the target lands', (
    tester,
  ) async {
    final controller = HermesMessageHistoryController();
    addTearDown(controller.dispose);
    const target = SearchNavigationTarget(conversationId: 1, messageId: 5);
    await _pump(
      tester,
      controller,
      messages: _messages(300).sublist(280),
      target: target,
    );
    await tester.pumpAndSettle();
    _visible(tester, false);
    await _pump(tester, controller, messages: _messages(300), target: target);
    await tester.pumpAndSettle();
    _visible(tester, true);
  });

  for (final far in [false, true]) {
    testWidgets('unread distance chooses visibility far=$far', (tester) async {
      final controller = HermesMessageHistoryController();
      addTearDown(controller.dispose);
      await _pump(
        tester,
        controller,
        messages: _messages(far ? 60 : 2),
        unreadSince: _start.add(const Duration(seconds: 30)),
      );
      await tester.pumpAndSettle();
      _visible(tester, far);
    });
  }

  for (final desktop in [false, true]) {
    testWidgets('Hermes uses the pixel threshold desktop=$desktop', (
      tester,
    ) async {
      PlatformUI.debugIsDesktopOverride = desktop;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      final controller = HermesMessageHistoryController();
      addTearDown(controller.dispose);
      await _pump(tester, controller);
      await tester.pumpAndSettle();
      await tester.drag(
        find.byType(ScrollablePositionedList),
        const Offset(0, 300),
      );
      await tester.pumpAndSettle();
      _visible(tester, false);
      await tester.drag(
        find.byType(ScrollablePositionedList),
        const Offset(0, 250),
      );
      await tester.pumpAndSettle();
      _visible(tester, true);
    });
  }

  for (final direction in TextDirection.values) {
    testWidgets('Latest clears the lower sibling direction=$direction', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      addTearDown(tester.view.reset);
      final controller = HermesMessageHistoryController();
      addTearDown(controller.dispose);
      await _pump(
        tester,
        controller,
        direction: direction,
        siblingHeight: 64,
        target: const SearchNavigationTarget(conversationId: 1, messageId: 4),
      );
      await tester.pumpAndSettle();
      _visible(tester, true);
      final button = tester.getRect(find.byType(JumpToLatestButton));
      final sibling = tester.getRect(find.byKey(const ValueKey('sibling')));
      expect(button.bottom, closeTo(sibling.top - 16, .01));
      expect(
        direction == TextDirection.ltr ? 1280 - button.right : button.left,
        16,
      );
      expect(
        direction == TextDirection.ltr ? button.left : 1280 - button.right,
        greaterThan(1000),
      );
    });
  }

  testWidgets('Hermes Latest semantics tap reaches newest', (tester) async {
    final semantics = tester.ensureSemantics();
    final controller = HermesMessageHistoryController();
    addTearDown(controller.dispose);
    await _pump(
      tester,
      controller,
      target: const SearchNavigationTarget(conversationId: 1, messageId: 4),
    );
    await tester.pumpAndSettle();
    final node = tester.getSemantics(find.bySemanticsLabel('Jump to latest'));
    expect(node.flagsCollection.isButton, isTrue);
    expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    tester.semantics.tap(find.semantics.byLabel('Jump to latest'));
    await tester.pumpAndSettle();
    _newest(tester, 60);
    semantics.dispose();
  });
  for (final brightness in Brightness.values) {
    for (final form in DesignGoldenFormFactor.values) {
      for (final rtl in [
        false,
        if (brightness == Brightness.light && !form.isDesktop) true,
      ]) {
        final suffix = '${brightness.name}_${form.name}${rtl ? '_rtl' : ''}';
        testWidgets('Hermes Latest golden $suffix', (tester) async {
          prepareDesignGoldenViewport(tester, form);
          PlatformUI.debugIsDesktopOverride = form.isDesktop;
          addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
          final fixture = await HermesRichTestFixture.create();
          addTearDown(fixture.dispose);
          await fixture.repository.applyRemoteEventBatch(
            gatewayId: 'rich-gateway',
            nextCursor: 45,
            events: [
              for (var i = 25; i < 45; i++)
                HermesRemoteEvent(
                  kind: HermesRemoteEventKind.message,
                  channelId: 'rich-channel',
                  eventId: 'latest-event-$i',
                  relayMessageId: 'latest-message-$i',
                  sequence: i + 1,
                  direction: HermesMessageDirection.inbound,
                  text:
                      'Representative reply $i with enough content for a full transcript.',
                  createdAt: _start.add(Duration(minutes: i)),
                ),
            ],
          );
          await fixture.db
              .update(fixture.db.hermesOutboxItems)
              .write(
                const HermesOutboxItemsCompanion(
                  state: Value(HermesOutboxState.needsReview),
                  reasonCode: Value(
                    HermesOutboxReasonCode.restoredDeliveryUnknown,
                  ),
                ),
              );
          const boundary = ValueKey('latest-golden');
          final screen = AppCanvas(
            child: ChatScreen(
              conversationId: fixture.conversation.id,
              desktopEmbedded: form.isDesktop,
            ),
          );
          await tester.pumpWidget(
            createTestApp(
              overrides: fixture.overrides,
              theme: AppTheme.fromSeed(AccentPresets.defaultSeed, brightness),
              child: Builder(
                builder: (context) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    disableAnimations: true,
                    accessibleNavigation: true,
                    textScaler: TextScaler.noScaling,
                  ),
                  child: Directionality(
                    textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
                    child: RepaintBoundary(
                      key: boundary,
                      child: form.isDesktop ? Scaffold(body: screen) : screen,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final history = tester.widget<HermesMessageHistory>(
            find.byType(HermesMessageHistory),
          );
          expect(history.messages.length, greaterThanOrEqualTo(40));
          final index = history.messages.indexWhere(
            (m) => m.id == fixture.queuedMessageId,
          );
          history.controller.scrollToMessage(
            messageIndex: index,
            messageCount: history.messages.length,
            duration: Duration.zero,
            revealDelivery: true,
          );
          await tester.pumpAndSettle();
          _visible(tester, true);
          expect(
            find.byKey(const ValueKey('hermes-review-button')),
            findsOneWidget,
          );
          await expectLater(
            find.byKey(boundary),
            matchesGoldenFile('goldens/hermes_jump_to_latest_$suffix.png'),
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
        });
      }
    }
  }
}
