// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_streaming_controller.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/features/chat/presentation/widgets/animated_message_bubble.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx_host.dart';
import 'package:unboundchat/shared/widgets/open_rail/wait_indicator.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

class _WaitingStream extends ChatStreamingController {
  @override
  ChatStreamingState build() => const ChatStreamingState(isStreaming: true);
}

void main() {
  setUp(initTestPreferences);

  for (final reduced in [false, true]) {
    testWidgets('send trail follows a new user bubble reduced=$reduced', (
      tester,
    ) async {
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      final scroll = ChatScrollController(
        scrollTargetMessageId: null,
        onScrolledToTarget: () {},
      );
      addTearDown(scroll.dispose);
      var messages = <Message>[
        buildTestMessage(id: 1, content: 'Earlier question'),
      ];
      late StateSetter update;

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            chatStreamingControllerProvider.overrideWith(_WaitingStream.new),
          ],
          child: MediaQuery(
            data: MediaQueryData(disableAnimations: reduced),
            child: PixelFxHost(
              child: Scaffold(
                body: StatefulBuilder(
                  builder: (context, setState) {
                    update = setState;
                    return ChatMessageList(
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
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final host = tester.state<PixelFxHostState>(find.byType(PixelFxHost));
      expect(host.debugParticleCount, 0);

      update(() {
        messages = [
          ...messages,
          buildTestMessage(id: 2, content: 'New question'),
        ];
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      final count = host.debugParticleCount;
      final latestBubble = tester
          .widgetList<AnimatedMessageBubble>(find.byType(AnimatedMessageBubble))
          .firstWhere((bubble) => bubble.message.id == 2);
      final sourceRect = latestBubble.bubbleGeometry!.rectOf(2)!;
      final sourceX = sourceRect.left + sourceRect.width * .1;
      final rowRect = tester.getRect(
        find.byWidgetPredicate(
          (widget) => widget is AnimatedMessageBubble && widget.message.id == 2,
        ),
      );
      expect(sourceRect.width, lessThan(rowRect.width));
      expect(sourceX, greaterThan(rowRect.center.dx));
      final sourceMounted = tester
          .widgetList<AnimatedMessageBubble>(find.byType(AnimatedMessageBubble))
          .any((bubble) => bubble.message.id == 2);
      final waitMounted = find.byType(PixelHopIndicator).evaluate().isNotEmpty;
      await tester.pumpWidget(const SizedBox.shrink());
      for (var frame = 0; frame < 5; frame++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(sourceMounted, isTrue);
      expect(waitMounted, isTrue);
      expect(count, reduced ? 0 : 16);
    });
  }
}
