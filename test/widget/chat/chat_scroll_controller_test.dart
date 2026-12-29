// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:unboundchat/core/database/database.dart' show Message;
import 'package:unboundchat/core/database/tables.dart' show MessageRole;
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart'
    show SearchHighlightKey;

import '../../helpers/test_data_builders.dart';

/// Viewport the transcript is measured in. Every expectation below is a
/// pixel figure inside this box, so the numbers stay readable.
const double _viewportHeight = 600;
const double _viewportWidth = 400;

/// Mixed-height transcript. Every fifth message is taller than half the
/// viewport, which is exactly where leading-edge alignment goes wrong:
/// aligning a reversed list's item at 0.5 places its BOTTOM edge on the
/// viewport centre, so anything taller than 300px hangs off the top.
/// Messages 0 (the oldest) and 20 are taller than the whole viewport
/// and cannot be centred.
double _heightFor(int messageIndex) {
  if (messageIndex == 0 || messageIndex == 20) return _viewportHeight + 100;
  return messageIndex % 5 == 0 ? 380 : 64;
}

const Key _viewportKey = Key('chat-scroll-viewport');

List<Message> _transcript(int count) => List<Message>.generate(
  count,
  (index) => buildTestMessage(
    id: index + 1,
    content: 'Message $index',
    role: index.isEven ? MessageRole.user : MessageRole.assistant,
    createdAt: DateTime(2026, 1, 1).add(Duration(minutes: index)),
  ),
);

Widget _harness(
  ChatScrollController controller,
  List<Message> messages, {
  Map<int, double> heights = const {},
}) {
  controller.setViewportExtent(_viewportHeight);
  return _ControllerOwner(
    controller: controller,
    child: MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            key: _viewportKey,
            height: _viewportHeight,
            width: _viewportWidth,
            child: NotificationListener<ScrollMetricsNotification>(
              onNotification: controller.onScrollMetricsNotification,
              child: NotificationListener<ScrollNotification>(
                onNotification: controller.onScrollNotification,
                child: ScrollablePositionedList.builder(
                  reverse: true,
                  itemCount: messages.length,
                  itemScrollController: controller.itemScrollController,
                  itemPositionsListener: controller.itemPositionsListener,
                  scrollOffsetController: controller.scrollOffsetController,
                  itemBuilder: (context, displayIndex) {
                    final messageIndex = messages.length - 1 - displayIndex;
                    return SizedBox(
                      key: ValueKey<int>(messages[messageIndex].id),
                      height:
                          heights[messages[messageIndex].id] ??
                          _heightFor(messageIndex),
                      child: Text('Message $messageIndex'),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// Drives the controller's deferred work to completion.
///
/// Both the initial scroll and the centring correction are posted as
/// post-frame callbacks, which only run when a frame is actually
/// scheduled. In the app a frame is always in flight when search
/// navigates; in a test nothing else asks for one.
Future<void> _settle(WidgetTester tester) async {
  for (var round = 0; round < 15; round++) {
    tester.binding.scheduleFrame();
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Rect _viewportRect(WidgetTester tester) =>
    tester.getRect(find.byKey(_viewportKey));

Rect _messageRect(WidgetTester tester, List<Message> messages, int index) {
  final finder = find.byKey(ValueKey<int>(messages[index].id));
  expect(
    finder,
    findsOneWidget,
    reason: 'message $index was not rendered at all',
  );
  return tester.getRect(finder);
}

ChatScrollController _controller({
  int? targetMessageId,
  bool reduceMotion = true,
}) => ChatScrollController(
  scrollTargetMessageId: targetMessageId,
  onScrolledToTarget: () {},
  reduceMotion: () => reduceMotion,
);

/// A message taller than the viewport reads from its start: its top
/// sits on the viewport top and the rest runs off the bottom.
void _expectTopAligned(
  WidgetTester tester,
  List<Message> messages,
  int index, {
  double tolerance = 2,
}) {
  final viewport = _viewportRect(tester);
  final rect = _messageRect(tester, messages, index);
  expect(
    (rect.top - viewport.top).abs(),
    lessThanOrEqualTo(tolerance),
    reason: 'message $index top is not aligned with the viewport top',
  );
}

void main() {
  setUp(SearchHighlightKey.clear);

  Future<(ChatScrollController, List<Message>)> pumpTranscript(
    WidgetTester tester, {
    int? targetMessageId,
    bool reduceMotion = true,
  }) async {
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final messages = _transcript(240);
    final controller = _controller(
      targetMessageId: targetMessageId,
      reduceMotion: reduceMotion,
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(_harness(controller, messages));
    await tester.pumpAndSettle();
    return (controller, messages);
  }

  group('search match navigation', () {
    testWidgets('top aligns a tall match near the top of the transcript', (
      tester,
    ) async {
      final (controller, messages) = await pumpTranscript(tester);

      controller.scrollToMessage(5, messages);
      await _settle(tester);

      _expectTopAligned(tester, messages, 5);
    });

    for (final reduceMotion in [true, false]) {
      final mode = reduceMotion ? 'jump' : 'animated';

      testWidgets('aligns the top of a match taller than the viewport '
          '($mode)', (tester) async {
        final (controller, messages) = await pumpTranscript(
          tester,
          reduceMotion: reduceMotion,
        );

        controller.scrollToMessage(20, messages);
        await _settle(tester);

        _expectTopAligned(tester, messages, 20);
      });

      testWidgets('aligns the top of the oldest message when it is taller '
          'than the viewport ($mode)', (tester) async {
        final (controller, messages) = await pumpTranscript(
          tester,
          reduceMotion: reduceMotion,
        );

        controller.scrollToMessage(0, messages);
        await _settle(tester);

        _expectTopAligned(tester, messages, 0);
      });

      testWidgets('top aligns a tall match near the bottom ($mode)', (
        tester,
      ) async {
        final (controller, messages) = await pumpTranscript(
          tester,
          reduceMotion: reduceMotion,
        );

        controller.scrollToMessage(235, messages);
        await _settle(tester);

        _expectTopAligned(tester, messages, 235);
      });
    }

    testWidgets('top aligns a short match', (tester) async {
      final (controller, messages) = await pumpTranscript(tester);

      controller.scrollToMessage(32, messages);
      await _settle(tester);

      _expectTopAligned(tester, messages, 32);
    });
  });

  group('landing scroll from a search result', () {
    testWidgets('top aligns a tall target message', (tester) async {
      expect(_heightFor(10), 380, reason: 'target must be a tall message');

      final (controller, messages) = await pumpTranscript(
        tester,
        targetMessageId: _transcript(240)[10].id,
      );

      controller.scrollToTargetMessage(messages);
      await _settle(tester);

      expect(controller.hasScrolledToTarget, isTrue);
      _expectTopAligned(tester, messages, 10);
    });
  });
  testWidgets('a new send releases the old message anchor', (tester) async {
    final (controller, messages) = await pumpTranscript(tester);
    controller.scrollToMessage(5, messages);
    await _settle(tester);
    controller.pendingScrollToUserMessageId = messages.last.id;
    controller.scrollToBottom(isStreaming: true, instant: true);
    await _settle(tester);
    expect(controller.anchoredMessageId, isNull);
    expect(
      _messageRect(tester, messages, 239).bottom,
      closeTo(_viewportRect(tester).bottom, 2),
    );
  });

  for (final index in [0, 239]) {
    testWidgets('aligns edge message $index within real bounds', (
      tester,
    ) async {
      final (controller, messages) = await pumpTranscript(tester);
      controller.scrollToMessage(index, messages);
      await _settle(tester);
      if (index == 239) {
        expect(
          _messageRect(tester, messages, index).bottom,
          closeTo(_viewportRect(tester).bottom, 2),
        );
        expect(controller.distanceFromLatest.value, 0);
      } else {
        _expectTopAligned(tester, messages, index);
      }
    });
  }
  testWidgets('the same target survives new rows and delayed content growth', (
    tester,
  ) async {
    final (controller, messages) = await pumpTranscript(tester);
    controller.scrollToMessage(32, messages);
    await _settle(tester);
    final next = [...messages, buildTestMessage(id: 999, content: 'New reply')];
    controller.updateMessages(next);
    await tester.pumpWidget(_harness(controller, next, heights: {33: 900}));
    await _settle(tester);
    _expectTopAligned(tester, next, 32);
    expect(controller.anchoredMessageId, 33);
  });

  testWidgets('touch cancels a target that has not arrived yet', (
    tester,
  ) async {
    final (controller, messages) = await pumpTranscript(
      tester,
      targetMessageId: 5,
    );
    controller.pointerDown();
    controller.scrollToTargetMessage(messages);
    await _settle(tester);
    expect(controller.hasPendingTarget, isFalse);
    expect(controller.anchoredMessageId, isNull);
    expect(
      _messageRect(tester, messages, 239).bottom,
      closeTo(_viewportRect(tester).bottom, 2),
    );
    controller.pointerUp();
  });

  testWidgets('touch releases the anchor without moving the message', (
    tester,
  ) async {
    final (controller, messages) = await pumpTranscript(tester);
    controller.scrollToMessage(32, messages);
    await _settle(tester);
    final before = _messageRect(tester, messages, 32).top;
    controller.pointerDown();
    await _settle(tester);
    expect(_messageRect(tester, messages, 32).top, closeTo(before, 2));
    controller.pointerUp();
  });

  testWidgets('streaming cannot steal an anchor and Latest can leave it', (
    tester,
  ) async {
    final (controller, messages) = await pumpTranscript(tester);
    controller.scrollToMessage(5, messages);
    await _settle(tester);
    controller.scrollToBottom(isStreaming: true, instant: true);
    controller.followStreamingGrowth();
    await _settle(tester);
    _expectTopAligned(tester, messages, 5);
    controller.scrollToLatest();
    await _settle(tester);
    expect(controller.anchoredMessageId, isNull);
    expect(
      _messageRect(tester, messages, 239).bottom,
      closeTo(_viewportRect(tester).bottom, 2),
    );
  });
  for (final reduceMotion in [true, false]) {
    testWidgets(
      'a completed reply still scrolls to its start after send-time scrolls '
      '(reduceMotion=$reduceMotion)',
      (tester) async {
        final (controller, messages) = await pumpTranscript(
          tester,
          reduceMotion: reduceMotion,
        );
        // The reader is somewhere above latest when they send.
        final position = tester
            .state<ScrollableState>(find.byType(Scrollable).first)
            .position;
        position.jumpTo(position.pixels + 300);
        await _settle(tester);
        // The send path: remember the question, then return to latest. The
        // streaming follow that runs while the reply grows scrolls as well.
        controller.pendingScrollToUserMessageId = messages[230].id;
        controller.scrollToBottom(isStreaming: true);
        await tester.pumpAndSettle();
        position.jumpTo(position.pixels + 40);
        await tester.pump();
        controller.followStreamingGrowth();
        await tester.pumpAndSettle();

        controller.scrollToResponseStart(getMessages: () => messages);
        await tester.pumpAndSettle();

        // Unchanged from before message navigation existed: a one-shot
        // scroll that parks the question's bottom edge on the viewport top,
        // so the reply reads from its first line. No anchor is installed.
        expect(
          _messageRect(tester, messages, 231).top,
          closeTo(_viewportRect(tester).top, 2),
        );
        expect(controller.anchoredMessageId, isNull);
        expect(controller.messageAnchor.value, isFalse);
      },
    );
  }

  testWidgets('a settled jump releases after one stable second', (
    tester,
  ) async {
    final (controller, messages) = await pumpTranscript(tester);
    controller.scrollToMessage(32, messages);
    await _settle(tester);
    expect(controller.messageAnchor.value, isTrue);
    await tester.pump(const Duration(seconds: 1));
    expect(controller.anchoredMessageId, isNull);
    expect(controller.messageAnchor.value, isFalse);
  });

  testWidgets(
    'Latest distance stays exact after newest leaves the lazy cache',
    (tester) async {
      final (controller, messages) = await pumpTranscript(tester);
      final position = tester
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position;
      position.jumpTo(position.pixels + 350);
      await _settle(tester);
      expect(controller.distanceFromLatest.value, closeTo(350, 2));
      position.jumpTo(position.pixels + 100);
      await _settle(tester);
      expect(controller.distanceFromLatest.value, closeTo(450, 2));
    },
  );

  testWidgets('only a reader who scrolled away keeps the scroll', (
    tester,
  ) async {
    final (controller, messages) = await pumpTranscript(tester);
    expect(controller.readerScrolledAway, isFalse);
    final position = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position;
    position.jumpTo(ChatScrollController.followDistance - 10);
    await _settle(tester);
    expect(controller.readerScrolledAway, isFalse);
    position.jumpTo(ChatScrollController.followDistance + 10);
    await _settle(tester);
    expect(controller.readerScrolledAway, isTrue);

    controller.scrollToLatest();
    await _settle(tester);
    expect(controller.readerScrolledAway, isFalse);
    // Navigation (for example, a notification that opened a run) holds its
    // target; that is not the reader scrolling away.
    controller.scrollToMessage(100, messages);
    await _settle(tester);
    expect(controller.anchoredMessageId, messages[100].id);
    expect(
      controller.distanceFromLatest.value,
      greaterThan(ChatScrollController.followDistance),
    );
    expect(controller.readerScrolledAway, isFalse);
  });

  testWidgets('rows read the reader state from the transcript scope', (
    tester,
  ) async {
    final controller = _controller();
    addTearDown(controller.dispose);
    late BuildContext outside;
    late BuildContext inside;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Column(
          children: [
            Builder(
              builder: (context) {
                outside = context;
                return const SizedBox.shrink();
              },
            ),
            ChatScrollScope(
              controller: controller,
              child: Builder(
                builder: (context) {
                  inside = context;
                  return const SizedBox.shrink();
                },
              ),
            ),
          ],
        ),
      ),
    );

    // Nothing is known about a reader outside a transcript.
    expect(ChatScrollScope.maybeOf(outside), isNull);
    expect(chatReaderScrolledAway(outside), isFalse);
    expect(ChatScrollScope.maybeOf(inside), same(controller));
    controller.reportDistance(ChatScrollController.followDistance + 1);
    expect(chatReaderScrolledAway(inside), isTrue);
    controller.reportDistance(0);
    expect(chatReaderScrolledAway(inside), isFalse);
  });
}

class _ControllerOwner extends StatefulWidget {
  const _ControllerOwner({required this.controller, required this.child});
  final ChatScrollController controller;
  final Widget child;
  @override
  State<_ControllerOwner> createState() => _ControllerOwnerState();
}

class _ControllerOwnerState extends State<_ControllerOwner> {
  @override
  void dispose() {
    widget.controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
