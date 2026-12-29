// SPDX-License-Identifier: MIT
import 'dart:ui' show SemanticsAction;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:unboundchat/features/chat/presentation/widgets/jump_to_latest_button.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

Future<ChatScrollController> pumpTranscript(
  WidgetTester tester,
  List<Message> messages, {
  bool reduced = true,
}) async {
  await initTestPreferences();
  final (:overrides, :db) = createTestOverrides();
  addTearDown(db.close);
  final scroll = ChatScrollController(
    scrollTargetMessageId: null,
    onScrolledToTarget: () {},
    reduceMotion: () => reduced,
  );
  addTearDown(scroll.dispose);
  await tester.pumpWidget(
    createTestApp(
      overrides: [...overrides, ...streamOverrides(settled: true)],
      child: Scaffold(
        body: Stack(
          children: [
            ChatMessageList(
              messages: messages,
              conversationId: 1,
              scroll: scroll,
              highlightQuery: null,
              searchNavigationTarget: null,
              onMessagesComputed: (_) {},
              onTapImage: (_) {},
              onRetryFailedAssistant: (_) {},
              onDeleteMessage: (_) async {},
              onRegenerateAssistant: (_) {},
              onEditUserMessage: (_) {},
              historyActionsEnabled: false,
              onRefineResearch: (_, _) {},
              onResumeAgentRun: (_, _) async {},
            ),
            PositionedDirectional(
              end: 16,
              bottom: 16,
              child: JumpToLatestButton(scroll: scroll),
            ),
          ],
        ),
      ),
    ),
  );
  await tester.pump();
  return scroll;
}

void main() {
  testWidgets('normal Latest semantics tap reaches newest', (tester) async {
    final semantics = tester.ensureSemantics();
    final scroll = await pumpTranscript(tester, [
      for (var i = 0; i < 60; i++)
        buildTestMessage(id: i + 1, content: 'Message $i ' * 6),
    ]);
    scroll.itemScrollController.jumpTo(index: 50);
    await tester.pumpAndSettle();
    final node = tester.getSemantics(find.bySemanticsLabel('Jump to latest'));
    expect(node.flagsCollection.isButton, isTrue);
    expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    tester.semantics.tap(find.semantics.byLabel('Jump to latest'));
    await tester.pumpAndSettle();
    expect(scroll.distanceFromLatest.value, lessThanOrEqualTo(400));
    semantics.dispose();
  });

  testWidgets('Latest keeps its controls through scroll pixels in one zone', (
    tester,
  ) async {
    final scroll = await pumpTranscript(tester, [
      buildTestMessage(id: 1, content: 'Question'),
    ]);
    await tester.pumpAndSettle();
    scroll.reportDistance(500);
    await tester.pumpAndSettle();
    final control = find.descendant(
      of: find.byType(JumpToLatestButton),
      matching: find.byType(InkWell),
    );
    var previous = tester.widget<InkWell>(control);
    var replacements = 0;
    for (var distance = 501; distance <= 600; distance++) {
      scroll.reportDistance(distance.toDouble());
      await tester.pump(const Duration(milliseconds: 9));
      final next = tester.widget<InkWell>(control);
      if (!identical(previous, next)) replacements++;
      previous = next;
    }
    expect(replacements, 0);
    scroll.reportDistance(400);
    await tester.pumpAndSettle();
    expect(tester.widget<InkWell>(control).onTap, isNull);
  });

  testWidgets('a reader interrupts Latest without a delayed snap back', (
    tester,
  ) async {
    final scroll = await pumpTranscript(tester, [
      buildTestMessage(id: 1, content: 'Question'),
      buildTestMessage(
        id: 2,
        role: MessageRole.assistant,
        content: List.filled(400, 'long answer word').join(' '),
      ),
    ], reduced: false);
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ChatMessageList), const Offset(0, 650));
    await tester.pumpAndSettle();
    scroll.scrollToLatest();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    scroll.pointerDown();
    final position = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position;
    position.jumpTo(position.pixels + 450);
    await tester.pumpAndSettle();
    expect(scroll.distanceFromLatest.value, greaterThan(400));
    scroll.pointerUp();
  });

  for (final reduced in [false, true]) {
    testWidgets('Latest clears composer reduced=$reduced', (tester) async {
      final scroll = await pumpTranscript(tester, [
        buildTestMessage(id: 1, content: 'Question'),
        buildTestMessage(
          id: 2,
          role: MessageRole.assistant,
          content: List.filled(400, 'long answer word').join(' '),
        ),
      ], reduced: reduced);
      await tester.pumpAndSettle();
      await tester.drag(find.byType(ChatMessageList), const Offset(0, 650));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(JumpToLatestButton));
      await tester.pumpAndSettle();
      final listHeight = tester
          .getSize(find.byType(ScrollablePositionedList))
          .height;
      final newest = scroll.itemPositionsListener.itemPositions.value
          .firstWhere((item) => item.index == 0);
      expect(
        newest.itemLeadingEdge * listHeight,
        closeTo(scroll.bottomInset, 2),
      );
      expect(scroll.distanceFromLatest.value, closeTo(0, 2));
    });
  }

  testWidgets(
    'resizing a partly visible newest item does not notify in build',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final scroll = await pumpTranscript(tester, [
        buildTestMessage(id: 1, content: 'Question'),
        buildTestMessage(
          id: 2,
          role: MessageRole.assistant,
          content: List.filled(400, 'long answer word').join(' '),
        ),
      ]);
      await tester.drag(find.byType(ChatMessageList), const Offset(0, 300));
      await tester.pump();
      expect(scroll.distanceFromLatest.value, greaterThan(0));
      await tester.binding.setSurfaceSize(const Size(800, 420));
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('jump reaches the edge of a tall newest answer', (tester) async {
    final scroll = await pumpTranscript(tester, [
      buildTestMessage(id: 1, content: 'Question'),
      buildTestMessage(
        id: 2,
        role: MessageRole.assistant,
        content: List.filled(400, 'long answer word').join(' '),
      ),
    ]);
    final latestEdge = scroll.itemPositionsListener.itemPositions.value
        .firstWhere((item) => item.index == 0)
        .itemLeadingEdge;
    await tester.drag(find.byType(ChatMessageList), const Offset(0, 650));
    await tester.pump();
    final before = scroll.itemPositionsListener.itemPositions.value
        .firstWhere((item) => item.index == 0)
        .itemLeadingEdge;
    expect(before, lessThan(-.1));
    await tester.pump();
    await tester.tap(find.byType(JumpToLatestButton));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    final after = scroll.itemPositionsListener.itemPositions.value
        .firstWhere((item) => item.index == 0)
        .itemLeadingEdge;
    // The composer reserve is part of the reversed list's newest edge.
    expect(after, closeTo(latestEdge, .02));
  });

  testWidgets('programmatic navigation makes jump visible', (tester) async {
    final scroll = await pumpTranscript(tester, [
      for (var i = 0; i < 60; i++)
        buildTestMessage(id: i + 1, content: 'Message $i ' * 6),
    ]);
    scroll.itemScrollController.jumpTo(index: 50);
    await tester.pump();
    await tester.pump();
    expect(scroll.distanceFromLatest.value, greaterThan(400));
    final visibility = find.descendant(
      of: find.byType(JumpToLatestButton),
      matching: find.byType(IgnorePointer),
    );
    expect(tester.widget<IgnorePointer>(visibility).ignoring, isFalse);
  });

  testWidgets('jump control appears after 400 px and returns to newest row', (
    tester,
  ) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final scroll = ChatScrollController(
      scrollTargetMessageId: null,
      onScrolledToTarget: () {},
      reduceMotion: () => true,
    );
    addTearDown(scroll.dispose);
    final messages = [
      for (var i = 0; i < 50; i++)
        buildTestMessage(id: i + 1, content: 'Message $i ' * 6),
    ];
    await tester.pumpWidget(
      createTestApp(
        overrides: [...overrides, ...streamOverrides(settled: true)],
        child: Scaffold(
          body: Stack(
            children: [
              ChatMessageList(
                messages: messages,
                conversationId: 1,
                scroll: scroll,
                highlightQuery: null,
                searchNavigationTarget: null,
                onMessagesComputed: (_) {},
                onTapImage: (_) {},
                onRetryFailedAssistant: (_) {},
                onDeleteMessage: (_) async {},
                onRegenerateAssistant: (_) {},
                onEditUserMessage: (_) {},
                historyActionsEnabled: false,
                onRefineResearch: (_, _) {},
                onResumeAgentRun: (_, _) async {},
              ),
              PositionedDirectional(
                end: 16,
                bottom: 16,
                child: JumpToLatestButton(scroll: scroll),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    final button = find.bySemanticsLabel(AppLocalizationsEn().jumpToLatest);
    final visibility = find.descendant(
      of: find.byType(JumpToLatestButton),
      matching: find.byType(IgnorePointer),
    );
    expect(tester.widget<IgnorePointer>(visibility).ignoring, isTrue);

    await tester.drag(find.byType(ChatMessageList), const Offset(0, 650));
    await tester.pump();
    expect(scroll.distanceFromLatest.value, greaterThan(400));
    await tester.pump();
    expect(tester.widget<IgnorePointer>(visibility).ignoring, isFalse);
    await tester.pump(const Duration(milliseconds: 220));
    await tester.tap(button);
    await tester.pump(const Duration(milliseconds: 100));
    expect(scroll.distanceFromLatest.value, lessThanOrEqualTo(400));
  });
}
