// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/animated_message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_arrival_animation.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  final now = DateTime(2026, 9, 26, 12);

  test('older pages and a large append do not become arrivals', () {
    final tracker = MessageArrivalTracker([10, 11]);
    tracker.update([8, 9, 10, 11]);
    expect(tracker.shouldAnimate(8), isFalse);
    expect(tracker.shouldAnimate(9), isFalse);
    tracker.update([8, 9, 10, 11, 12, 13, 14]);
    expect(tracker.shouldAnimate(12), isFalse);
    expect(tracker.shouldAnimate(14), isFalse);
    tracker.update([8, 9, 10, 11, 12, 13, 14, 15]);
    expect(tracker.shouldAnimate(15), isTrue);
    tracker.complete(15);
    expect(tracker.shouldAnimate(15), isFalse);
  });

  testWidgets('ordinary history stays still and a live append enters', (
    tester,
  ) async {
    await initTestPreferences();
    final fixture = createTestOverrides();
    addTearDown(fixture.db.close);
    final scroll = ChatScrollController(
      scrollTargetMessageId: null,
      onScrolledToTarget: () {},
    );
    addTearDown(scroll.dispose);
    var messages = <Message>[
      buildTestMessage(id: 1, content: 'Loaded now', createdAt: now),
    ];
    late StateSetter update;
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...fixture.overrides,
          ...streamOverrides(settled: true),
          chatNowProvider.overrideWithValue(now),
        ],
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
    );
    expect(
      tester
          .widget<AnimatedMessageBubble>(find.byType(AnimatedMessageBubble))
          .isNewMessage,
      isFalse,
    );
    expect(
      find.byKey(const ValueKey('message-arrival-animation')),
      findsNothing,
    );

    update(() {
      messages = [
        ...messages,
        buildTestMessage(
          id: 2,
          content: 'Live reply',
          role: MessageRole.assistant,
          createdAt: now.subtract(const Duration(days: 1)),
        ),
      ];
    });
    await tester.pump();
    expect(
      tester
          .widgetList<AnimatedMessageBubble>(find.byType(AnimatedMessageBubble))
          .singleWhere((bubble) => bubble.message.id == 2)
          .isNewMessage,
      isTrue,
    );
    expect(
      find.byKey(const ValueKey('message-arrival-animation')),
      findsOneWidget,
    );
    await tester.pumpAndSettle();
  });

  testWidgets(
    'Hermes history stays still, live append enters, burst stays still',
    (tester) async {
      await initTestPreferences();
      final controller = HermesMessageHistoryController();
      var messages = <Message>[
        buildTestMessage(id: 1, content: 'Saved Hermes', createdAt: now),
      ];
      late StateSetter update;
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                update = setState;
                return HermesMessageHistory(
                  messages: messages,
                  controller: controller,
                );
              },
            ),
          ),
        ),
      );
      expect(
        find.byKey(const ValueKey('message-arrival-animation')),
        findsNothing,
      );

      update(() {
        messages = [
          ...messages,
          buildTestMessage(
            id: 2,
            content: 'Live Hermes',
            role: MessageRole.assistant,
            createdAt: now.subtract(const Duration(days: 1)),
          ),
        ];
      });
      await tester.pump();
      expect(
        find.byKey(const ValueKey('message-arrival-animation')),
        findsOneWidget,
      );
      await tester.pumpAndSettle();

      update(() {
        messages = [
          ...messages,
          for (var id = 3; id <= 6; id++)
            buildTestMessage(id: id, content: 'Catch-up $id', createdAt: now),
        ];
      });
      await tester.pump();
      expect(
        find.byKey(const ValueKey('message-arrival-animation')),
        findsNothing,
      );
    },
  );

  testWidgets('reduced motion shows a Hermes arrival immediately', (
    tester,
  ) async {
    await initTestPreferences();
    var messages = <Message>[
      buildTestMessage(id: 1, content: 'Saved Hermes', createdAt: now),
    ];
    late StateSetter update;
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  update = setState;
                  return HermesMessageHistory(
                    messages: messages,
                    controller: HermesMessageHistoryController(),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
    update(() {
      messages = [
        ...messages,
        buildTestMessage(id: 2, content: 'Immediate Hermes', createdAt: now),
      ];
    });
    await tester.pump();
    expect(find.text('Immediate Hermes'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('message-arrival-animation')),
      findsNothing,
    );
  });

  testWidgets('Hermes loading and reconnect replay stay still', (tester) async {
    await initTestPreferences();
    final controller = HermesMessageHistoryController();
    var messages = <Message>[];
    var historyReady = false;
    var catchingUp = false;
    late StateSetter update;
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return HermesMessageHistory(
                messages: messages,
                controller: controller,
                historyReady: historyReady,
                catchingUp: catchingUp,
              );
            },
          ),
        ),
      ),
    );
    update(() {
      messages = [
        buildTestMessage(id: 1, content: 'Loaded later', createdAt: now),
      ];
      historyReady = true;
    });
    await tester.pump();
    expect(
      find.byKey(const ValueKey('message-arrival-animation')),
      findsNothing,
    );

    update(() {
      catchingUp = true;
      messages = [
        ...messages,
        buildTestMessage(id: 2, content: 'Replayed', createdAt: now),
      ];
    });
    await tester.pump();
    expect(
      find.byKey(const ValueKey('message-arrival-animation')),
      findsNothing,
    );

    update(() {
      catchingUp = false;
    });
    await tester.pump();
    update(() {
      messages = [
        ...messages,
        buildTestMessage(id: 3, content: 'Live again', createdAt: now),
      ];
    });
    await tester.pump();
    expect(
      find.byKey(const ValueKey('message-arrival-animation')),
      findsOneWidget,
    );
    await tester.pumpAndSettle();
  });
}
