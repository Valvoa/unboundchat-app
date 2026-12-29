// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart'
    show MessageRole, MessageStatus;
import 'package:unboundchat/features/agent/data/runtime/runtime_resend_rewinder.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';

import '../../../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late DriftSessionStore store;
  late RuntimeResendRewinder rewinder;
  late int conversationId;

  setUp(() async {
    db = createTestDatabase();
    store = DriftSessionStore(db);
    rewinder = RuntimeResendRewinder(store);
    conversationId = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Resend'));
  });
  tearDown(() => db.close());

  Future<int> chatRow(MessageRole role, String content) => db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          conversationId: conversationId,
          role: role,
          content: content,
          status: MessageStatus.sent,
        ),
      );

  SessionMessageDraft row(
    SessionRole role,
    String text, {
    int? chatMessageId,
    List<SessionToolCall> toolCalls = const [],
  }) => SessionMessageDraft(
    role: role,
    kind: SessionMessageKind.normal,
    content: [SessionTextPart(text)],
    chatMessageId: chatMessageId,
    toolCalls: toolCalls,
    toolCallId: role == SessionRole.tool ? 'call-1' : null,
    toolName: role == SessionRole.tool ? 'read_file' : null,
  );

  test('a tool-free turn rewinds from its user row onward', () async {
    final firstUser = await chatRow(MessageRole.user, 'first');
    final firstReply = await chatRow(MessageRole.assistant, 'one');
    final secondUser = await chatRow(MessageRole.user, 'second');
    final secondReply = await chatRow(MessageRole.assistant, 'two');
    final session = await store.openChatSession(conversationId);
    await store.append(session.id, [
      row(SessionRole.user, 'first', chatMessageId: firstUser),
      row(SessionRole.assistant, 'one', chatMessageId: firstReply),
      row(SessionRole.user, 'second', chatMessageId: secondUser),
      row(SessionRole.assistant, 'two', chatMessageId: secondReply),
    ]);

    final plan = await rewinder.plan(
      conversationId: conversationId,
      userMessageId: secondUser,
    );
    expect(plan.isAllowed, isTrue);
    expect(await rewinder.rewind(plan), 2);
    expect((await store.activeMessages(session.id)).map((m) => m.text), [
      'first',
      'one',
    ]);
  });

  test('a turn followed by any tool use is refused', () async {
    final user = await chatRow(MessageRole.user, 'do it');
    final session = await store.openChatSession(conversationId);
    await store.append(session.id, [
      row(SessionRole.user, 'do it', chatMessageId: user),
      row(
        SessionRole.assistant,
        '',
        toolCalls: const [
          SessionToolCall(id: 'call-1', name: 'read_file', argumentsJson: '{}'),
        ],
      ),
      row(SessionRole.tool, 'file body'),
      row(SessionRole.assistant, 'done'),
    ]);

    final plan = await rewinder.plan(
      conversationId: conversationId,
      userMessageId: user,
    );
    expect(plan.status, RuntimeResendStatus.usedTools);
    expect(() => rewinder.rewind(plan), throwsStateError);
    expect(await store.activeMessages(session.id), hasLength(4));
  });

  test('a chat that never ran on v2 is seeded before the rewind', () async {
    final earlier = await chatRow(MessageRole.user, 'earlier');
    await chatRow(MessageRole.assistant, 'earlier answer');
    final user = await chatRow(MessageRole.user, 'again');
    await chatRow(MessageRole.assistant, 'old answer');

    final plan = await rewinder.plan(
      conversationId: conversationId,
      userMessageId: user,
    );
    expect(plan.isAllowed, isTrue);
    await rewinder.rewind(plan);
    final session = await store.getChatSession(conversationId);
    final active = await store.activeMessages(session!.id);
    // History before the resent turn survives; the turn itself is replaced.
    expect(active.map((m) => m.text), ['earlier', 'earlier answer']);
    expect(active.first.chatMessageId, earlier);
  });

  test('a compacted-away turn cannot be rewound', () async {
    final user = await chatRow(MessageRole.user, 'gone');
    final session = await store.openChatSession(conversationId);
    final rows = await store.append(session.id, [
      row(SessionRole.user, 'gone', chatMessageId: user),
      row(SessionRole.assistant, 'answer'),
    ]);
    await store.compact(
      session.id,
      deactivateIds: rows.map((r) => r.id).toList(),
      replacement: const [
        SessionMessageDraft(
          role: SessionRole.user,
          kind: SessionMessageKind.compactionSummary,
          content: [SessionTextPart('summary')],
        ),
      ],
    );

    final plan = await rewinder.plan(
      conversationId: conversationId,
      userMessageId: user,
    );
    expect(plan.status, RuntimeResendStatus.turnNotFound);
  });

  test(
    'names the run the chat can continue, and nothing without one',
    () async {
      expect(await rewinder.resumableRunSyncId(conversationId), isNull);
      final session = await store.openChatSession(conversationId);
      await store.patchSession(
        session.id,
        const AgentSessionStatePatch(
          stateUpdates: {'interruptedRunSyncId': 'run-7'},
        ),
      );

      expect(await rewinder.resumableRunSyncId(conversationId), 'run-7');
    },
  );
}
