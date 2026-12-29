// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_live_trace.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
  });

  testWidgets('linked message shows unavailable copy when run is missing', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: _agentOverrides(AgentRunTimelineState.missing('run-1')),
        child: Scaffold(body: MessageBubble(message: _message(linked: true))),
      ),
    );
    await tester.pump();

    expect(
      find.text(
        "Agent response isn't available on this device yet. "
        'It will sync from the device that ran it.',
      ),
      findsOneWidget,
    );
    expect(find.text('(No response)'), findsNothing);
    await _disposeWidget(tester);
  });

  testWidgets('present run renders result once without unavailable copy', (
    tester,
  ) async {
    const result = 'Synced agent answer';
    final run = _run(resultMarkdown: result);
    final state = AgentRunTimelineState(
      syncId: 'run-1',
      status: AgentRunFeatureStatus.completed,
      run: run,
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: _agentOverrides(state),
        child: Scaffold(body: MessageBubble(message: _message(linked: true))),
      ),
    );
    await tester.pump();

    expect(find.text(result), findsOneWidget);
    expect(
      find.textContaining('isn\'t available on this device'),
      findsNothing,
    );
    await _disposeWidget(tester);
  });

  testWidgets('ordinary empty assistant message keeps no-response fallback', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          messageAttachmentsProvider.overrideWith(
            (_, _) => Stream.value(const <Attachment>[]),
          ),
        ],
        child: Scaffold(body: MessageBubble(message: _message(linked: false))),
      ),
    );
    await tester.pump();

    expect(find.text('(No response)'), findsOneWidget);
    expect(
      find.textContaining('isn\'t available on this device'),
      findsNothing,
    );
    await _disposeWidget(tester);
  });
}

Future<void> _disposeWidget(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 1));
}

List<Override> _agentOverrides(AgentRunTimelineState state) {
  return [
    agentRunTimelineProvider.overrideWith((_, _) => Stream.value(state)),
    agentRunLiveTraceProvider.overrideWith(
      (_, syncId) => Stream.value(AgentRunLiveTraceSnapshot.empty(syncId)),
    ),
    messageAttachmentsProvider.overrideWith(
      (_, _) => Stream.value(const <Attachment>[]),
    ),
  ];
}

Message _message({required bool linked}) {
  return Message(
    id: 1,
    conversationId: 1,
    content: '',
    role: MessageRole.assistant,
    status: MessageStatus.sent,
    createdAt: DateTime(2026, 7, 27),
    webSearchUsed: false,
    requestMetadata: linked ? '{"agentRunSyncId":"run-1"}' : null,
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

AgentRun _run({required String resultMarkdown}) {
  final now = DateTime(2026, 7, 27);
  return AgentRun(
    id: 1,
    title: 'Agent run',
    query: 'Agent request',
    runType: 'agent_orchestrator',
    status: AgentRunStatus.completed,
    resultMarkdown: resultMarkdown,
    createdAt: now,
    updatedAt: now,
    completedAt: now,
    syncId: 'run-1',
    localRevision: 1,
    pendingSync: false,
    isDeleted: false,
  );
}
