// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:drift/drift.dart' show Value;

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart'
    show AttachmentType, MessageRole, MessageStatus;
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';

import '../../../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late DriftSessionStore store;
  late int conversationId;
  setUp(() async {
    db = createTestDatabase();
    store = DriftSessionStore(db);
    conversationId = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Session test'));
  });
  tearDown(() => db.close());

  SessionMessageDraft user(String text, {int? copyOfId}) => SessionMessageDraft(
    role: SessionRole.user,
    kind: SessionMessageKind.normal,
    content: [SessionTextPart(text)],
    copyOfId: copyOfId,
  );

  for (final path in ['append', 'update', 'compact']) {
    test('$path bounds all display lists and preserves the body', () async {
      final session = await store.openChatSession(conversationId);
      final display = SessionDisplayMetadata(
        citations: List.generate(
          150,
          (i) =>
              SessionCitation(url: 'https://example.org/$i', title: '界' * 180),
        ),
        serverToolQueries: List.generate(100, (i) => 'query $i' * 100),
        rpcCalls: List.generate(
          100,
          (i) => {'name': 'tool', 'data': 'x' * 800},
        ),
        extra: {'hugeAnnotation': 'x' * 10000},
      );
      SessionMessageDraft answer(SessionDisplayMetadata metadata) =>
          SessionMessageDraft(
            role: SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: const [SessionTextPart('whole answer')],
            display: metadata,
          );
      if (path == 'append') {
        await store.append(session.id, [answer(display)]);
      } else {
        final rows = await store.append(session.id, [
          answer(const SessionDisplayMetadata()),
        ]);
        if (path == 'update') {
          await store.updateRow(rows.single.id, display: display);
        } else {
          await store.compact(
            session.id,
            deactivateIds: [rows.single.id],
            replacement: [answer(display)],
          );
        }
      }
      final restored = (await DriftSessionStore(
        db,
      ).activeMessages(session.id)).single;
      expect(restored.text, 'whole answer');
      expect(
        utf8.encode(jsonEncode(restored.display.toJson())).length,
        lessThanOrEqualTo(4096),
      );
      expect(restored.display.citations, isNotEmpty);
      expect(restored.display.citations.first.url, 'https://example.org/0');
      expect(
        restored.display.extra['citationsOmitted'],
        150 - restored.display.citations.length,
      );
      expect(
        restored.display.extra['serverToolQueriesOmitted'],
        greaterThan(0),
      );
      expect(restored.display.extra['rpcCallsOmitted'], greaterThan(0));
      expect(restored.display.extra['extraFieldsOmitted'], 1);
    });
  }

  test('1.5.149 tool IDs reopen byte-identical for pending resumes', () async {
    final session = await store.openChatSession(conversationId);
    for (final length in [97, 150, 200]) {
      final id = 'i' * length;
      final call = SessionToolCall(
        id: id,
        name: 'read_file',
        argumentsJson: '{}',
      );
      // Write the old row shape directly, so the new encoder cannot mask a
      // read-time identity change on an installed 1.5.149 session.
      await db
          .into(db.agentSessionMessages)
          .insert(
            AgentSessionMessagesCompanion.insert(
              sessionId: session.id,
              seq: length,
              role: 'assistant',
              kind: 'normal',
              contentJson: '[]',
              toolCallsJson: Value(jsonEncode([call.toJson()])),
              displayJson: Value(
                jsonEncode({
                  'extra': {'nativeDiscoveryOuterCallId': id},
                }),
              ),
              providerReplayJson: Value(jsonEncode({'tool_call_id': id})),
            ),
          );
      await db
          .into(db.agentSessionMessages)
          .insert(
            AgentSessionMessagesCompanion.insert(
              sessionId: session.id,
              seq: length + 1,
              role: 'tool',
              kind: 'normal',
              contentJson: '[]',
              toolCallId: Value(id),
              toolName: const Value('read_file'),
            ),
          );
    }
    final rows = await DriftSessionStore(db).activeMessages(session.id);
    for (final row in rows.where((row) => row.hasToolCalls)) {
      final id = row.display.extra['nativeDiscoveryOuterCallId'];
      expect(row.toolCalls.single.id, id);
      expect(row.providerReplay!['tool_call_id'], id);
      expect(rows.singleWhere((r) => r.seq == row.seq + 1).toolCallId, id);
    }
  });

  test('large transcript payloads reopen whole', () async {
    final session = await store.openChatSession(conversationId);
    final body = 'x' * 80000;
    final file = WorkspaceFileRef(
      fileUuid: 'id',
      path: WorkspacePath.parse('/chat/test'),
    );
    final call = SessionToolCall(
      id: 'id' * 90,
      name: 'tool',
      argumentsJson: jsonEncode({'data': body}),
    );
    await store.append(session.id, [
      SessionMessageDraft(
        role: SessionRole.assistant,
        kind: SessionMessageKind.normal,
        content: [SessionTextPart(body)],
        reasoningText: body,
        providerReplay: {
          'reasoning_details': [body],
          'usage': {'provider': body},
        },
        toolCalls: [call],
      ),
      SessionMessageDraft(
        role: SessionRole.tool,
        kind: SessionMessageKind.normal,
        content: [
          SessionTextPart(body),
          SessionAttachmentPart(
            file: file,
            fileName: body,
            mimeType: 'text/plain',
            sizeBytes: 80000,
          ),
        ],
        toolCallId: call.id,
        toolName: call.name,
      ),
    ]);
    final rows = await DriftSessionStore(db).activeMessages(session.id);
    expect(rows.first.text, body);
    expect(rows.first.reasoningText, body);
    expect(rows.first.providerReplay!['reasoning_details'], [body]);
    expect(rows.first.toolCalls.single.argumentsJson, call.argumentsJson);
    expect(rows.last.text, body);
    expect(
      rows.last.content.whereType<SessionAttachmentPart>().single.fileName,
      body,
    );
    expect(rows.last.toolCallId, rows.first.toolCalls.single.id);
    expect(rows.last.toolName, rows.first.toolCalls.single.name);
    expect(rows.last.toolCallId!.length, lessThanOrEqualTo(200));
    expect(rows.last.toolName!.length, lessThanOrEqualTo(128));
  });

  test('append is atomic, seq grows, and failure is typed', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final session = await store.openChatSession(conversationId);
    final first = await store.append(session.id, [user('one'), user('two')]);
    expect(first.map((row) => row.seq), [1, 2]);
    await expectLater(
      store.append(session.id, [user('three'), user('bad', copyOfId: 999999)]),
      throwsA(isA<SessionPersistenceException>()),
    );
    expect(logs.join(), contains('event=agent.runtime_session_write.failed'));
    expect(logs.join(), contains('reason=sqlite_error'));
    expect(logs.join(), contains('errorCode=agent_session_sql_failed'));
    expect(logs.join(), isNot(contains('FOREIGN KEY')));
    expect((await store.activeMessages(session.id)).map((row) => row.text), [
      'one',
      'two',
    ]);
    expect((await store.append(session.id, [user('four')])).single.seq, 3);
  });

  for (final sqlFailure in [true, false]) {
    test(
      'append reports nested ${sqlFailure ? 'SQL' : 'budget'} failure once',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final session = await store.openChatSession(conversationId);
        if (sqlFailure) {
          await db.customStatement('''CREATE TEMP TRIGGER fail_session_patch
          BEFORE UPDATE ON agent_sessions
          BEGIN SELECT RAISE(ABORT, 'synthetic_patch_failure'); END''');
        }

        await expectLater(
          store.append(
            session.id,
            [user('PRIVATE_CONTENT_SENTINEL')],
            statePatch: (_) => AgentSessionStatePatch(
              stateUpdates: {'value': sqlFailure ? 'small' : 'x' * 65536},
            ),
          ),
          throwsA(
            isA<SessionPersistenceException>().having(
              (error) => error.operation,
              'operation',
              'append',
            ),
          ),
        );
        final failures = logs
            .where(
              (line) =>
                  line.contains('event=agent.runtime_session_write.failed'),
            )
            .toList();
        expect(failures, hasLength(1));
        expect(failures.single, contains('phase=state_patch'));
        expect(
          failures.single,
          contains(
            sqlFailure
                ? 'errorCode=agent_session_sql_failed'
                : 'errorCode=agent_session_state_too_large',
          ),
        );
        expect(failures.single, contains('errorRuntimeType=ApplicationError'));
        if (sqlFailure) {
          expect(failures.single, contains('causeType=sqlite'));
          expect(failures.single, contains('sqlResultCode='));
        }
        expect(logs.join(), isNot(contains('PRIVATE_CONTENT_SENTINEL')));
        expect(logs.join(), isNot(contains('synthetic_patch_failure')));
        expect(await store.activeMessages(session.id), isEmpty);
        expect((await store.getSession(session.id))!.state, isEmpty);
      },
    );
  }

  test('compact reports nested budget failure once and rolls back', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final session = await store.openChatSession(conversationId);
    final original = await store.append(session.id, [user('original')]);

    await expectLater(
      store.compact(
        session.id,
        deactivateIds: [original.single.id],
        replacement: [user('PRIVATE_CONTENT_SENTINEL')],
        statePatch: (_) =>
            AgentSessionStatePatch(stateUpdates: {'value': 'x' * 65536}),
      ),
      throwsA(
        isA<SessionPersistenceException>().having(
          (error) => error.operation,
          'operation',
          'compact',
        ),
      ),
    );
    final failures = logs
        .where(
          (line) => line.contains('event=agent.runtime_session_write.failed'),
        )
        .toList();
    expect(failures, hasLength(1));
    expect(failures.single, contains('phase=state_patch'));
    expect(
      failures.single,
      contains('errorCode=agent_session_state_too_large'),
    );
    expect(failures.single, contains('errorRuntimeType=ApplicationError'));
    expect(logs.join(), isNot(contains('PRIVATE_CONTENT_SENTINEL')));
    expect(
      (await store.activeMessages(session.id)).single.id,
      original.single.id,
    );
    final after = (await store.getSession(session.id))!;
    expect(after.state, isEmpty);
    expect(after.compressionCount, 0);
  });

  for (final compact in [true, false]) {
    test(
      '${compact ? 'compact' : 'rewind'} atomically clears usage anchors',
      () async {
        final session = await store.openChatSession(conversationId);
        final rows = await store.append(session.id, [user('a'), user('b')]);
        await store.patchSession(
          session.id,
          AgentSessionStatePatch(
            lastModelCallAt: DateTime.utc(2026),
            lastPromptTokens: 90000,
            stateUpdates: {
              'lastModelSeq': rows.last.seq,
              'lastModelKey': 'old-model',
              'other': true,
            },
          ),
        );
        if (compact) {
          await store.compact(
            session.id,
            deactivateIds: rows.map((row) => row.id).toList(),
            replacement: [user('summary')],
          );
        } else {
          await store.rewindAfter(session.id, rows.first.seq);
        }
        final after = (await store.getSession(session.id))!;
        expect(after.lastPromptTokens, isNull);
        expect(after.lastModelCallAt, isNull);
        expect(after.state, {'other': true});
      },
    );
  }

  test('cancellation after replacement insert rolls compaction back', () async {
    final session = await store.openChatSession(conversationId);
    final rows = await store.append(session.id, [user('original')]);
    var checks = 0;
    await expectLater(
      store.compact(
        session.id,
        deactivateIds: [rows.single.id],
        replacement: [user('late summary')],
        requireCurrent: () {
          if (++checks == 3) throw const AgentRunCancelledException();
        },
      ),
      throwsA(isA<AgentRunCancelledException>()),
    );
    expect(checks, 3);
    expect((await store.activeMessages(session.id)).single.id, rows.single.id);
    expect((await store.getSession(session.id))!.compressionCount, 0);
  });

  test('compact failure rolls back deactivation and counter', () async {
    final session = await store.openChatSession(conversationId);
    final original = await store.append(session.id, [user('one'), user('two')]);
    await expectLater(
      store.compact(
        session.id,
        deactivateIds: [original.first.id, original.last.id, original.last.id],
        replacement: [user('bad')],
      ),
      throwsArgumentError,
    );
    await expectLater(
      store.compact(
        session.id,
        deactivateIds: original.map((row) => row.id).toList(),
        replacement: [
          user('copy', copyOfId: original.first.id),
          user('bad', copyOfId: 999999),
        ],
      ),
      throwsA(anything),
    );
    expect(
      (await store.activeMessages(session.id)).map((row) => row.id),
      original.map((row) => row.id),
    );
    expect((await store.getSession(session.id))!.compressionCount, 0);
    final copies = await store.compact(
      session.id,
      deactivateIds: original.map((row) => row.id).toList(),
      replacement: [user('copy', copyOfId: original.first.id)],
    );
    expect(copies.single.seq, 3);
    expect((await store.getSession(session.id))!.compressionCount, 1);
  });

  test('rewind deactivates later rows without reusing seq', () async {
    final session = await store.openChatSession(conversationId);
    await store.append(session.id, [user('a'), user('b'), user('c')]);
    expect(await store.rewindAfter(session.id, 1), 2);
    expect((await store.activeMessages(session.id)).single.text, 'a');
    expect((await store.append(session.id, [user('d')])).single.seq, 4);
  });

  test(
    'history import does not turn empty sent placeholders into answers',
    () async {
      final session = await store.openChatSession(conversationId);
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: conversationId,
              role: MessageRole.assistant,
              content: '  ',
              status: MessageStatus.sent,
            ),
          );
      expect(await store.importChatHistory(session.id, conversationId), 0);
      expect(await store.activeMessages(session.id), isEmpty);
    },
  );

  test('history import leaves out an untranscribed voice caption', () async {
    final session = await store.openChatSession(conversationId);
    final voiceId = await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: conversationId,
            role: MessageRole.user,
            content: 'Caption of the failed voice message',
            status: MessageStatus.failed,
            requestMetadata: Value(
              jsonEncode({
                'modelId': 'kept',
                'voiceSend': 'transcription_failed',
              }),
            ),
          ),
        );
    await db
        .into(db.attachments)
        .insert(
          AttachmentsCompanion.insert(
            messageId: voiceId,
            filePath: '/fixture/voice.wav',
            fileName: 'voice.wav',
            type: AttachmentType.audio,
            fileSize: 32,
          ),
        );
    for (final content in ['Typed instead', 'A sent caption']) {
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: conversationId,
              role: MessageRole.user,
              content: content,
              status: MessageStatus.sent,
              requestMetadata: Value(jsonEncode({'modelId': 'kept'})),
            ),
          );
    }

    expect(await store.importChatHistory(session.id, conversationId), 2);
    expect((await store.activeMessages(session.id)).map((m) => m.text), [
      'Typed instead',
      'A sent caption',
    ]);
    expect(await db.select(db.attachments).get(), hasLength(1));
  });

  test('history import takes last 200 once, then only new rows', () async {
    final session = await store.openChatSession(conversationId);
    for (var i = 0; i < 202; i++) {
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: conversationId,
              role: i.isEven ? MessageRole.user : MessageRole.assistant,
              content: 'message $i',
              status: MessageStatus.sent,
            ),
          );
    }
    expect(await store.importChatHistory(session.id, conversationId), 200);
    expect((await store.activeMessages(session.id)).first.text, 'message 2');
    expect(await store.importChatHistory(session.id, conversationId), 0);
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: conversationId,
            role: MessageRole.user,
            content: 'new',
            status: MessageStatus.sent,
          ),
        );
    expect(await store.importChatHistory(session.id, conversationId), 1);
  });
}
