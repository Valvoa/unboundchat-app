// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_unread_reader_provider.dart';
import 'package:unboundchat/features/chat/domain/conversation_unread.dart';

import '../../../helpers/test_data_builders.dart';

/// 1.5.156 phone check N17: chats showed "Unread messages" after metadata
/// edits. These pin the content rule the chat list now reads.
void main() {
  final t0 = DateTime(2026, 10, 1, 10);
  DateTime at(int seconds) => t0.add(Duration(seconds: seconds));

  late _StatementLog statements;
  late AppDatabase db;
  late ConversationUnreadReader reader;

  setUp(() {
    statements = _StatementLog();
    db = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(statements),
    );
    final container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    addTearDown(container.dispose);
    reader = container.read(conversationUnreadReaderProvider);
  });

  tearDown(() => db.close());

  Future<Set<int>> unseen() => reader.watchUnseenLocalConversationIds().first;

  Future<int> chat({
    DateTime? lastReadAt,
    ConversationKind kind = ConversationKind.local,
    bool isDeleted = false,
  }) => db
      .into(db.conversations)
      .insert(
        ConversationsCompanion.insert(
          title: 'Chat',
          kind: Value(kind),
          isDeleted: Value(isDeleted),
          updatedAt: Value(t0),
          lastReadAt: Value(lastReadAt),
        ),
      );

  Future<int> message(
    int conversationId,
    MessageRole role,
    DateTime createdAt, {
    bool isDeleted = false,
    MessageStatus status = MessageStatus.sent,
  }) => db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          conversationId: conversationId,
          content: role.name,
          role: role,
          status: status,
          createdAt: Value(createdAt),
          isDeleted: Value(isDeleted),
        ),
      );

  Future<void> readThrough(int conversationId, DateTime readAt) =>
      (db.update(db.conversations)
            ..where((row) => row.id.equals(conversationId)))
          .write(ConversationsCompanion(lastReadAt: Value(readAt)));

  Future<void> settle(int messageId) =>
      (db.update(db.messages)..where((row) => row.id.equals(messageId))).write(
        const MessagesCompanion(status: Value(MessageStatus.sent)),
      );

  Future<List<Message>> transcriptOf(int conversationId) =>
      (db.select(db.messages)
            ..where((row) => row.conversationId.equals(conversationId))
            ..orderBy([
              (row) => OrderingTerm.asc(row.createdAt),
              (row) => OrderingTerm.asc(row.id),
            ]))
          .get();

  /// The mark the open chat writes for the stored chat row and what its
  /// transcript shows: everything stored now, unless [shown] holds an older
  /// snapshot the transcript has not replaced yet.
  Future<void> markAsOpenChat(
    int conversationId, {
    List<Message>? shown,
  }) async {
    final conversation = await (db.select(
      db.conversations,
    )..where((row) => row.id.equals(conversationId))).getSingle();
    final bounds = ConversationUnread.transcriptBounds(
      shown ?? await transcriptOf(conversationId),
    );
    final through = ConversationUnread.readThrough(
      conversation,
      newestMessageAt: bounds.newest,
      inProgressSince: bounds.inProgressSince,
    );
    if (through == null) return;
    final readAt = conversation.lastReadAt;
    if (readAt == null || through.isAfter(readAt)) {
      await readThrough(conversationId, through);
    }
  }

  /// What a send stores first: the chat row moves (`updateLastModel`, or the
  /// prompt's own transaction) and stamps the stored second of the send.
  Future<void> touchRow(int conversationId, DateTime updatedAt) =>
      (db.update(db.conversations)
            ..where((row) => row.id.equals(conversationId)))
          .write(ConversationsCompanion(updatedAt: Value(updatedAt)));

  group('unseen local conversations', () {
    test('an assistant message after the watermark is unread', () async {
      final id = await chat(lastReadAt: at(2));
      await message(id, MessageRole.user, at(0));
      await message(id, MessageRole.assistant, at(2));
      expect(await unseen(), isEmpty);

      // An agent's follow-up: it answers no message the reader sent.
      await message(id, MessageRole.assistant, at(60));
      expect(await unseen(), {id});

      await readThrough(id, at(60));
      expect(await unseen(), isEmpty);
    });

    test("the reader's own newer message never makes a chat unread", () async {
      final id = await chat(lastReadAt: at(2));
      await message(id, MessageRole.user, at(0));
      await message(id, MessageRole.assistant, at(2));
      await message(id, MessageRole.user, at(60));
      expect(await unseen(), isEmpty);
    });

    test(
      'a watermark at the prompt still covers the reply that followed',
      () async {
        // Before 1.5.157 the open chat marked read through `updatedAt`, which
        // the streaming reply placeholder never moves.
        final id = await chat(lastReadAt: at(0));
        await message(id, MessageRole.user, at(0));
        await message(id, MessageRole.assistant, at(1));
        expect(await unseen(), isEmpty);

        await message(id, MessageRole.assistant, at(90));
        expect(await unseen(), {id});
      },
    );

    test('a watermark at a tool result covers the answer after it', () async {
      final id = await chat(lastReadAt: at(4));
      await message(id, MessageRole.user, at(0));
      await message(id, MessageRole.assistant, at(1));
      await message(id, MessageRole.tool, at(4));
      await message(id, MessageRole.assistant, at(5));
      expect(await unseen(), isEmpty);
    });

    test('a reply to a prompt sent from another device is unread', () async {
      final id = await chat(lastReadAt: at(2));
      await message(id, MessageRole.user, at(0));
      await message(id, MessageRole.assistant, at(2));
      await message(id, MessageRole.user, at(120));
      await message(id, MessageRole.assistant, at(121));
      expect(await unseen(), {id});

      // The other device's read mark arrives with the next pull.
      await readThrough(id, at(121));
      expect(await unseen(), isEmpty);
    });

    test('rows from the same second keep transcript order', () async {
      final replyFirst = await chat(lastReadAt: at(0));
      await message(replyFirst, MessageRole.user, at(0));
      await message(replyFirst, MessageRole.assistant, at(1));
      await message(replyFirst, MessageRole.user, at(1));
      final promptFirst = await chat(lastReadAt: at(0));
      await message(promptFirst, MessageRole.user, at(0));
      await message(promptFirst, MessageRole.user, at(1));
      await message(promptFirst, MessageRole.assistant, at(1));
      expect(await unseen(), {promptFirst});
    });

    group('a reply that streams while the chat is open (4.3)', () {
      // Seen through its last settled reply, then a prompt at 10 s starts a
      // reply whose placeholder shares the prompt's second.
      Future<({int chat, int reply})> sendWhileOpen() async {
        final id = await chat(lastReadAt: at(2));
        await message(id, MessageRole.user, at(0));
        await message(id, MessageRole.assistant, at(2));
        await message(id, MessageRole.user, at(10));
        await markAsOpenChat(id);
        final reply = await message(
          id,
          MessageRole.assistant,
          at(10),
          status: MessageStatus.streaming,
        );
        await markAsOpenChat(id);
        return (chat: id, reply: reply);
      }

      test('is unread once it settles after the reader left', () async {
        final sent = await sendWhileOpen();
        expect(
          await unseen(),
          isEmpty,
          reason: 'a reply still streaming is not news yet',
        );

        await settle(sent.reply);
        expect(await unseen(), {sent.chat});
      });

      test('is read once it settles on screen', () async {
        final sent = await sendWhileOpen();
        await settle(sent.reply);
        await markAsOpenChat(sent.chat);
        expect(await unseen(), isEmpty);
      });

      // 1.5.158 phone check N23: leaving 2-4 s after sending left the
      // finished reply read 4 times out of 4.
      group('when the chat row moves before the prompt shows', () {
        // Read through its last reply at 2 s. The send stores the chat row
        // at 10 s, and the prompt lands in that stored second.
        Future<({int chat, List<Message> shown})> readChat() async {
          final id = await chat(lastReadAt: at(2));
          await message(id, MessageRole.user, at(0));
          await message(id, MessageRole.assistant, at(2));
          return (chat: id, shown: await transcriptOf(id));
        }

        Future<int> promptAndReply(int id, {required int replyAt}) async {
          await message(id, MessageRole.user, at(10));
          await markAsOpenChat(id);
          final reply = await message(
            id,
            MessageRole.assistant,
            at(replyAt),
            status: MessageStatus.streaming,
          );
          await markAsOpenChat(id);
          return reply;
        }

        for (final replyAt in [10, 11]) {
          test('a reply started at ${replyAt}s settling after the reader left '
              'is unread', () async {
            // `updateLastModel` runs before the runtime writes the prompt.
            final sent = await readChat();
            await touchRow(sent.chat, at(10));
            await markAsOpenChat(sent.chat, shown: sent.shown);
            final reply = await promptAndReply(sent.chat, replyAt: replyAt);

            await settle(reply);
            expect(await unseen(), {sent.chat});
          });
        }

        test('the row update streams in before its own prompt row', () async {
          // `createMessage` writes the prompt and the row in one
          // transaction; the row's stream can reach the chat first.
          final sent = await readChat();
          await db.transaction(() async {
            await message(sent.chat, MessageRole.user, at(10));
            await touchRow(sent.chat, at(10));
          });
          await markAsOpenChat(sent.chat, shown: sent.shown);
          final reply = await message(
            sent.chat,
            MessageRole.assistant,
            at(10),
            status: MessageStatus.streaming,
          );
          await markAsOpenChat(sent.chat);

          await settle(reply);
          expect(await unseen(), {sent.chat});
        });

        test('a new chat marks nothing before its first prompt', () async {
          final id = await chat();
          await touchRow(id, at(10));
          await markAsOpenChat(id);
          expect(
            (await (db.select(
              db.conversations,
            )..where((row) => row.id.equals(id))).getSingle()).lastReadAt,
            isNull,
          );
          final reply = await promptAndReply(id, replyAt: 10);

          await settle(reply);
          expect(await unseen(), {id});
        });

        test('a reply watched until it settles is read', () async {
          final sent = await readChat();
          await touchRow(sent.chat, at(10));
          await markAsOpenChat(sent.chat, shown: sent.shown);
          final reply = await promptAndReply(sent.chat, replyAt: 10);

          await settle(reply);
          await markAsOpenChat(sent.chat);
          expect(await unseen(), isEmpty);
        });
      });

      test('a reply settled before 1.5.158 keeps its legacy mark', () async {
        // Read under 1.5.156 at the prompt, or under 1.5.157 at the
        // placeholder: both replies were seen and stay read.
        for (final mark in [at(10), at(11)]) {
          final id = await chat(lastReadAt: mark);
          await message(id, MessageRole.user, at(10));
          await message(id, MessageRole.assistant, at(11));
        }
        expect(await unseen(), isEmpty);
      });
    });

    test('a never-read chat is unread only when it has a reply', () async {
      final ownOnly = await chat();
      await message(ownOnly, MessageRole.user, at(0));
      final empty = await chat();
      final answered = await chat();
      await message(answered, MessageRole.user, at(0));
      await message(answered, MessageRole.assistant, at(1));
      expect(await unseen(), {answered}, reason: 'empty chat $empty');
    });

    test(
      'deleted rows, deleted chats and Hermes channels do not count',
      () async {
        final deletedReply = await chat(lastReadAt: at(0));
        await message(
          deletedReply,
          MessageRole.assistant,
          at(30),
          isDeleted: true,
        );
        final deletedChat = await chat(lastReadAt: at(0), isDeleted: true);
        await message(deletedChat, MessageRole.assistant, at(30));
        final hermes = await chat(
          lastReadAt: at(0),
          kind: ConversationKind.hermesRelay,
        );
        await message(hermes, MessageRole.assistant, at(30));
        expect(await unseen(), isEmpty);

        // A deleted row between prompt and reply is not the reply's prompt.
        final skipped = await chat(lastReadAt: at(0));
        await message(skipped, MessageRole.user, at(0));
        await message(skipped, MessageRole.assistant, at(1), isDeleted: true);
        await message(skipped, MessageRole.assistant, at(2));
        expect(await unseen(), isEmpty);
      },
    );

    test('the projection follows writes and skips unchanged results', () async {
      final id = await chat(lastReadAt: at(2));
      await message(id, MessageRole.assistant, at(1));
      final emissions = <Set<int>>[];
      final subscription = reader.watchUnseenLocalConversationIds().listen(
        emissions.add,
      );
      addTearDown(subscription.cancel);
      await pumpEventQueue();
      expect(emissions, [<int>{}]);

      // A streaming reply rewrites its row many times; nothing changes.
      for (var i = 0; i < 3; i++) {
        await (db.update(db.messages)
              ..where((row) => row.conversationId.equals(id)))
            .write(MessagesCompanion(content: Value('chunk $i')));
        await pumpEventQueue();
      }
      expect(emissions, [<int>{}]);

      await message(id, MessageRole.assistant, at(30));
      await pumpEventQueue();
      expect(emissions, [
        <int>{},
        {id},
      ]);
    });

    test('every message lookup seeks idx_messages_conversation', () async {
      final id = await chat(lastReadAt: at(0));
      await message(id, MessageRole.user, at(0));
      await message(id, MessageRole.assistant, at(1));
      statements.clear();
      await unseen();
      expect(statements.selects, hasLength(1));
      final details = <String>[];
      for (final statement in statements.selects) {
        final plan = await db
            .customSelect(
              'EXPLAIN QUERY PLAN ${statement.sql}',
              variables: [
                for (final arg in statement.args) Variable.withInt(arg! as int),
              ],
            )
            .get();
        details.addAll([for (final row in plan) row.read<String>('detail')]);
      }
      final plan = details.join('\n');
      final lookups = details.where(
        (detail) =>
            RegExp(r'^(SCAN|SEARCH) (m|p|q|messages)\b').hasMatch(detail),
      );
      expect(lookups, hasLength(3), reason: plan);
      for (final detail in lookups) {
        expect(
          detail,
          anyOf(
            contains('USING INDEX idx_messages_conversation'),
            contains('USING COVERING INDEX idx_messages_conversation'),
            contains('USING INTEGER PRIMARY KEY'),
          ),
          reason: plan,
        );
      }
      // A read chat costs one seek past its watermark, not a walk of its
      // whole history.
      expect(
        plan,
        contains(
          'SEARCH m EXISTS USING INDEX idx_messages_conversation '
          '(conversation_id=? AND created_at>?)',
        ),
      );
    });
  });

  group('read target', () {
    Conversation row(ConversationKind kind) =>
        buildTestConversation(updatedAt: at(10)).copyWith(kind: kind);

    test('a local chat reads through the newest message it shows', () {
      final local = row(ConversationKind.local);
      expect(
        ConversationUnread.readThrough(local, newestMessageAt: at(12)),
        at(12),
      );
      expect(
        ConversationUnread.readThrough(local, newestMessageAt: at(8)),
        at(8),
        reason: 'a send moves updatedAt before its prompt is shown (N23)',
      );
      expect(
        ConversationUnread.readThrough(local),
        isNull,
        reason: 'an empty transcript has nothing to mark',
      );
    });

    test('an exchange in progress holds the mark before its prompt', () {
      final local = row(ConversationKind.local);
      expect(
        ConversationUnread.readThrough(
          local,
          newestMessageAt: at(20),
          inProgressSince: at(20),
        ),
        at(19),
      );
      expect(
        ConversationUnread.readThrough(
          local,
          newestMessageAt: at(20),
          inProgressSince: at(10),
        ),
        at(9),
      );
      expect(
        ConversationUnread.readThrough(
          local,
          newestMessageAt: at(5),
          inProgressSince: at(30),
        ),
        at(5),
      );
    });

    test('a Hermes channel keeps its updatedAt clamp', () {
      final hermes = row(ConversationKind.hermesRelay);
      expect(ConversationUnread.readThrough(hermes), at(10));
      expect(
        ConversationUnread.readThrough(hermes, newestMessageAt: at(12)),
        at(10),
      );
      expect(
        ConversationUnread.readThrough(hermes, newestMessageAt: at(8)),
        at(10),
      );
      expect(
        ConversationUnread.readThrough(
          hermes,
          newestMessageAt: at(12),
          inProgressSince: at(4),
        ),
        at(10),
      );
    });
  });

  group('transcript bounds', () {
    Message row(
      int id,
      MessageRole role,
      int second, [
      MessageStatus status = MessageStatus.sent,
    ]) => Message(
      id: id,
      conversationId: 1,
      content: role.name,
      role: role,
      status: status,
      createdAt: at(second),
      webSearchUsed: false,
      localRevision: 0,
      pendingSync: false,
      isDeleted: false,
    );

    DateTime? since(List<Message> transcript) =>
        ConversationUnread.transcriptBounds(transcript).inProgressSince;

    test('a settled transcript has nothing in progress', () {
      final transcript = [
        row(1, MessageRole.user, 0),
        row(2, MessageRole.assistant, 1),
      ];
      expect(ConversationUnread.transcriptBounds(transcript), (
        newest: at(1),
        inProgressSince: null,
      ));
      expect(ConversationUnread.transcriptBounds(const []), (
        newest: null,
        inProgressSince: null,
      ));
    });

    test('a streaming reply is in progress from its prompt', () {
      expect(
        since([
          row(1, MessageRole.user, 0),
          row(2, MessageRole.assistant, 1),
          row(3, MessageRole.user, 10),
          row(4, MessageRole.assistant, 11, MessageStatus.streaming),
        ]),
        at(10),
      );
    });

    test('a prompt with no reply yet is in progress', () {
      expect(
        since([row(1, MessageRole.assistant, 1), row(2, MessageRole.user, 10)]),
        at(10),
      );
    });

    test('a tool run before a streaming answer belongs to it', () {
      expect(
        since([
          row(1, MessageRole.user, 0),
          row(2, MessageRole.assistant, 1),
          row(3, MessageRole.tool, 4),
          row(4, MessageRole.assistant, 5, MessageStatus.streaming),
        ]),
        at(4),
      );
    });

    test('a prompt sent while the reply streams stays in it', () {
      expect(
        since([
          row(1, MessageRole.user, 10),
          row(2, MessageRole.assistant, 10, MessageStatus.streaming),
          row(3, MessageRole.user, 15),
        ]),
        at(10),
      );
    });

    test('a streaming reply under a newer post still holds the mark', () {
      expect(
        since([
          row(1, MessageRole.user, 10),
          row(2, MessageRole.assistant, 11, MessageStatus.streaming),
          row(3, MessageRole.assistant, 20),
        ]),
        at(10),
      );
    });
  });
}

class _StatementLog extends QueryInterceptor {
  final selects = <({String sql, List<Object?> args})>[];

  void clear() => selects.clear();

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (!statement.startsWith('EXPLAIN')) {
      selects.add((sql: statement, args: args));
    }
    return executor.runSelect(statement, args);
  }
}
