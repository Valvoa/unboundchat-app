// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/widgets/animated_message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  for (final state in ['idle', 'active', 'unknown', 'user', 'streaming']) {
    testWidgets(
      'latest answer gating $state: older messages get null callbacks',
      (tester) async {
        await initTestPreferences();
        final fixture = createTestOverrides();
        addTearDown(fixture.db.close);
        final scroll = ChatScrollController(
          scrollTargetMessageId: null,
          onScrolledToTarget: () {},
        );
        addTearDown(scroll.dispose);
        final messages = <Message>[
          buildTestMessage(
            id: 1,
            role: MessageRole.assistant,
            content: 'Older answer',
          ),
          buildTestMessage(
            id: 2,
            role: MessageRole.assistant,
            content: 'Newest answer',
          ),
          if (state == 'user' || state == 'streaming')
            buildTestMessage(
              id: 3,
              role: MessageRole.user,
              content: 'Sent reply',
              status: state == 'streaming'
                  ? MessageStatus.sending
                  : MessageStatus.sent,
            ),
        ];
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...fixture.overrides,
              ...streamOverrides(settled: true),
              runtimeTurnStateProvider(1).overrideWithValue(
                state == 'unknown'
                    ? const AsyncLoading()
                    : AsyncData(
                        RuntimeTurnState(
                          conversationId: 1,
                          active: state == 'active',
                        ),
                      ),
              ),
            ],
            child: Scaffold(
              body: ChatMessageList(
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
                historyActionsEnabled: true,
                onRefineResearch: (_, _) {},
                onResumeAgentRun: (_, _) async {},
                onUiBlockSend: (_) async => true,
              ),
            ),
          ),
        );
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        final bubbles = tester
            .widgetList<AnimatedMessageBubble>(
              find.byType(AnimatedMessageBubble),
            )
            .toList();
        expect(bubbles.map((b) => b.message.id), containsAll([1, 2]));
        expect(
          bubbles.singleWhere((b) => b.message.id == 1).onUiBlockSend,
          isNull,
        );
        expect(
          bubbles.singleWhere((b) => b.message.id == 2).onUiBlockSend,
          state == 'idle' ? isNotNull : isNull,
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  }
  testWidgets('text-only turn emissions do not rebuild the message list', (
    tester,
  ) async {
    await initTestPreferences();
    final fixture = createTestOverrides();
    addTearDown(fixture.db.close);
    final turns = StreamController<RuntimeTurnState>();
    addTearDown(turns.close);
    final scroll = ChatScrollController(
      scrollTargetMessageId: null,
      onScrolledToTarget: () {},
    );
    addTearDown(scroll.dispose);
    var builds = 0;
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...fixture.overrides,
          ...streamOverrides(settled: true),
          runtimeTurnStateProvider(1).overrideWith((ref) => turns.stream),
        ],
        child: Scaffold(
          body: ChatMessageList(
            messages: [
              buildTestMessage(
                id: 1,
                role: MessageRole.assistant,
                content: 'Answer',
              ),
            ],
            conversationId: 1,
            scroll: scroll,
            highlightQuery: null,
            searchNavigationTarget: null,
            onMessagesComputed: (_) => builds++,
            onTapImage: (_) {},
            onRetryFailedAssistant: (_) {},
            onDeleteMessage: (_) async {},
            onRegenerateAssistant: (_) {},
            onEditUserMessage: (_) {},
            historyActionsEnabled: true,
            onRefineResearch: (_, _) {},
            onResumeAgentRun: (_, _) async {},
            onUiBlockSend: (_) async => true,
          ),
        ),
      ),
    );
    turns.add(const RuntimeTurnState(conversationId: 1, active: true));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    final before = builds;
    for (var i = 0; i < 20; i++) {
      turns.add(
        RuntimeTurnState(
          conversationId: 1,
          active: true,
          streamingText: 'Delta $i',
        ),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(builds, before);
    turns.add(const RuntimeTurnState(conversationId: 1, active: false));
    await tester.pump();
    await tester.pump();
    expect(builds, before + 1);
    expect(
      tester
          .widget<AnimatedMessageBubble>(find.byType(AnimatedMessageBubble))
          .onUiBlockSend,
      isNotNull,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
