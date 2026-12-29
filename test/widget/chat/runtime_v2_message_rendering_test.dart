// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart'
    show AsyncData, AsyncError, ProviderScope;
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_live_trace.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/runtime_v2_streaming_answer.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../helpers/fake_agent_runtime_facade.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

const _v2Answer = '{"agentRuntimeVersion":2,"agentRunSyncId":"run-1"}';

void main() {
  testWidgets('streaming answer failure writes a safe event', (tester) async {
    await initTestPreferences();
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          runtimeTurnStateProvider(7).overrideWithValue(
            AsyncError(StateError('private answer'), StackTrace.current),
          ),
        ],
        child: const Scaffold(
          body: RuntimeV2StreamingAnswer(conversationId: 7, runSyncId: 'run-1'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      lines,
      contains(
        allOf(
          contains('event=chat.streaming_answer_load.failed'),
          contains('errorType=StateError'),
          contains('errorCode=async_read_failed'),
        ),
      ),
    );
    expect(lines.join(), isNot(contains('private answer')));
  });

  late FakeAgentRuntimeFacade facade;
  late List<Override> overrides;

  setUp(() async {
    await initTestPreferences();
    facade = FakeAgentRuntimeFacade();
    overrides = [
      agentRuntimeFacadeProvider.overrideWithValue(facade),
      // The run card above the answer is lane R9b's; keep it inert here.
      agentRunTimelineProvider.overrideWith(
        (_, syncId) => Stream.value(AgentRunTimelineState.missing(syncId)),
      ),
      agentRunLiveTraceProvider.overrideWith(
        (_, syncId) => Stream.value(AgentRunLiveTraceSnapshot.empty(syncId)),
      ),
      messageAttachmentsProvider.overrideWith(
        (_, _) => Stream.value(const <Attachment>[]),
      ),
    ];
  });

  tearDown(() => facade.dispose());

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  }

  Message answer({
    MessageStatus status = MessageStatus.streaming,
    String content = '',
  }) => buildTestMessage(
    id: 2,
    conversationId: 7,
    role: MessageRole.assistant,
    status: status,
    content: content,
    requestMetadata: _v2Answer,
  );

  SessionMessage interimToolRow() => SessionMessage(
    id: 1,
    sessionId: 1,
    seq: 1,
    role: SessionRole.assistant,
    kind: SessionMessageKind.normal,
    content: const [SessionTextPart('Let me check.')],
    toolCalls: const [
      SessionToolCall(id: 'read-1', name: 'read_file', argumentsJson: '{}'),
    ],
    active: true,
    createdAt: DateTime(2026),
  );

  Future<void> pumpBubble(
    WidgetTester tester,
    Message message, {
    ThemeData? theme,
  }) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        theme: theme,
        child: Scaffold(
          body: SingleChildScrollView(child: MessageBubble(message: message)),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  for (final (label, theme) in [
    ('light', AppTheme.light),
    ('dark', AppTheme.buildDark()),
  ]) {
    testWidgets('a streaming v2 row shows the live answer ($label)', (
      tester,
    ) async {
      await pumpBubble(tester, answer(), theme: theme);
      expect(find.byType(RuntimeV2StreamingAnswer), findsOneWidget);
      // No live turn (e.g. after a crash): nothing, not "No response".
      expect(find.text(AppLocalizationsEn().noResponse), findsNothing);

      facade.emit(
        const RuntimeTurnState(
          conversationId: 7,
          active: true,
          runSyncId: 'run-1',
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text(AppLocalizationsEn().thinking), findsOneWidget);

      facade.emit(
        const RuntimeTurnState(
          conversationId: 7,
          active: true,
          runSyncId: 'run-1',
          streamingText: 'Heat pumps win on running cost',
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(
        find.textContaining('Heat pumps win on running cost'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await unmount(tester);
    });
  }

  testWidgets('another run streaming in the chat is not shown on this row', (
    tester,
  ) async {
    await pumpBubble(tester, answer());
    facade.emit(
      const RuntimeTurnState(
        conversationId: 7,
        active: true,
        runSyncId: 'run-2',
        streamingText: 'Other answer',
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Other answer'), findsNothing);
    await unmount(tester);
  });

  testWidgets('new prompt cannot show prior reasoning before its run is linked', (
    tester,
  ) async {
    // A new row is tagged v2 before asynchronous bootstrap supplies its run ID.
    // A retained provider snapshot may still describe the cancelled request.
    facade.emit(
      const RuntimeTurnState(
        conversationId: 7,
        active: true,
        runSyncId: 'run-1',
        reasoningText: 'Look up museum opening hours',
        streamingText: 'Old museum answer',
      ),
    );
    await pumpBubble(tester, answer());
    expect(find.textContaining('Look up museum opening hours'), findsOneWidget);

    await facade.stop(7);
    await pumpBubble(
      tester,
      answer().copyWith(
        id: 4,
        requestMetadata: const Value('{"agentRuntimeVersion":2}'),
      ),
    );
    expect(find.textContaining('Look up museum opening hours'), findsNothing);
    expect(find.textContaining('Old museum answer'), findsNothing);

    // Leaving and returning can mount a fresh observer of the retained state.
    await unmount(tester);
    await pumpBubble(
      tester,
      answer().copyWith(
        id: 4,
        requestMetadata: const Value('{"agentRuntimeVersion":2}'),
      ),
    );
    expect(find.textContaining('Look up museum opening hours'), findsNothing);
    await pumpBubble(
      tester,
      answer().copyWith(
        id: 4,
        requestMetadata: const Value(
          '{"agentRuntimeVersion":2,"agentRunSyncId":"run-2"}',
        ),
      ),
    );
    facade.emit(
      const RuntimeTurnState(
        conversationId: 7,
        active: true,
        runSyncId: 'run-2',
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Look up museum opening hours'), findsNothing);
    facade.emit(
      const RuntimeTurnState(
        conversationId: 7,
        active: true,
        runSyncId: 'run-2',
        reasoningText: 'Compute the sum of squares',
        streamingText: 'The sum is 55',
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Compute the sum of squares'), findsOneWidget);
    expect(find.textContaining('The sum is 55'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('refreshing the live turn hides retained reasoning', (
    tester,
  ) async {
    final turns = StreamController<RuntimeTurnState>.broadcast();
    addTearDown(turns.close);
    overrides.add(
      runtimeTurnStateProvider(7).overrideWith((_) => turns.stream),
    );
    await pumpBubble(tester, answer());
    turns.add(
      const RuntimeTurnState(
        conversationId: 7,
        active: true,
        runSyncId: 'run-1',
        reasoningText: 'Retained museum reasoning',
        streamingText: 'Retained museum answer',
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Retained museum reasoning'), findsOneWidget);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(MessageBubble)),
    );
    container.invalidate(runtimeTurnStateProvider(7));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Retained museum reasoning'), findsNothing);
    expect(find.textContaining('Retained museum answer'), findsNothing);
    await unmount(tester);
  });

  testWidgets('a v2 answer leaves interim tool text in the activity feed', (
    tester,
  ) async {
    overrides.add(
      sessionRunMessagesProvider((
        conversationId: 7,
        runId: 41,
      )).overrideWithValue(AsyncData([interimToolRow()])),
    );
    await pumpBubble(tester, answer());
    facade.emit(
      const RuntimeTurnState(
        conversationId: 7,
        active: true,
        runId: 41,
        runSyncId: 'run-1',
        // The facade resets streaming text when the next model call starts.
        streamingText: 'The answer is 4.',
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.textContaining('The answer is 4.'), findsOneWidget);
    expect(find.textContaining('Let me check.'), findsNothing);
    await unmount(tester);
  });

  testWidgets('a v2 answer waits for activity rows before showing text', (
    tester,
  ) async {
    final rows = StreamController<List<SessionMessage>>();
    addTearDown(rows.close);
    overrides.add(
      sessionRunMessagesProvider((
        conversationId: 7,
        runId: 41,
      )).overrideWith((_) => rows.stream),
    );
    await pumpBubble(tester, answer());
    facade.emit(
      const RuntimeTurnState(
        conversationId: 7,
        active: true,
        runId: 41,
        runSyncId: 'run-1',
        // The facade resets streaming text when the next model call starts.
        streamingText: 'The answer is 4.',
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Let me check.'), findsNothing);

    rows.add([interimToolRow()]);
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('The answer is 4.'), findsOneWidget);
    expect(find.textContaining('Let me check.'), findsNothing);
    await unmount(tester);
  });

  testWidgets('a finished v2 row renders its stored answer', (tester) async {
    await pumpBubble(
      tester,
      answer(status: MessageStatus.sent, content: 'Final answer here'),
    );
    expect(find.byType(RuntimeV2StreamingAnswer), findsNothing);
    expect(find.textContaining('Final answer here'), findsWidgets);
    await unmount(tester);
  });

  testWidgets('the transcript keeps a streaming v2 row visible', (
    tester,
  ) async {
    final scroll = ChatScrollController(
      scrollTargetMessageId: null,
      onScrolledToTarget: () {},
    );
    addTearDown(scroll.dispose);
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: Scaffold(
          body: ChatMessageList(
            messages: [
              buildTestMessage(
                id: 1,
                conversationId: 7,
                content: 'Which is cheaper?',
                requestMetadata: '{"agentRuntimeVersion":2}',
              ),
              answer(),
              // A legacy streaming row still belongs to the separate bubble.
              buildTestMessage(
                id: 3,
                conversationId: 7,
                role: MessageRole.assistant,
                status: MessageStatus.streaming,
              ),
            ],
            conversationId: 7,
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
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byType(RuntimeV2StreamingAnswer), findsOneWidget);
    expect(find.byType(MessageBubble), findsNWidgets(2));
    await unmount(tester);
  });
}
