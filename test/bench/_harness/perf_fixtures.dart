// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';

final perfBaseTime = DateTime.utc(2026, 1, 1, 12);

/// Synthetic local history sizes. Documents are metadata only: no file reads,
/// decoding, previews, private files, network, or agent runtime.
enum PerfFixture {
  small('small', 3, 8, 0),
  large('large', 30, 200, 0),
  streaming500('streaming-500', 1, 500, 0),
  attachmentHeavy('attachment-heavy', 10, 40, 4);

  const PerfFixture(
    this.name,
    this.conversations,
    this.messagesPerConversation,
    this.attachmentsPerUser,
  );
  final String name;
  final int conversations;
  final int messagesPerConversation;
  final int attachmentsPerUser;
  int get messageTotal => conversations * messagesPerConversation;
  int get attachmentTotal =>
      conversations * (messagesPerConversation ~/ 2) * attachmentsPerUser;

  String content(int conversation, int index) =>
      'Fixture $name conversation $conversation message $index.';

  Future<PerfSeed> seed(AppDatabase db) async {
    final chats = <ConversationsCompanion>[];
    final messages = <MessagesCompanion>[];
    final attachments = <AttachmentsCompanion>[];
    for (var c = 1; c <= conversations; c++) {
      chats.add(
        ConversationsCompanion.insert(
          id: Value(c),
          title: 'Fixture $name $c',
          createdAt: Value(perfBaseTime),
          updatedAt: Value(perfBaseTime),
          syncId: Value('perf-$name-c-$c'),
          kind: const Value(ConversationKind.local),
          isAgentic: const Value(false),
        ),
      );
      for (var i = 0; i < messagesPerConversation; i++) {
        final id = (c - 1) * messagesPerConversation + i + 1;
        messages.add(
          MessagesCompanion.insert(
            id: Value(id),
            conversationId: c,
            content: content(c, i),
            role: i.isEven ? MessageRole.user : MessageRole.assistant,
            status: MessageStatus.sent,
            createdAt: Value(perfBaseTime.add(Duration(seconds: i))),
            syncId: Value('perf-$name-m-$id'),
          ),
        );
        if (i.isEven) {
          for (var a = 0; a < attachmentsPerUser; a++) {
            final attachmentId = attachments.length + 1;
            attachments.add(
              AttachmentsCompanion.insert(
                id: Value(attachmentId),
                messageId: id,
                filePath: 'perf-metadata/document-$attachmentId.txt',
                fileName: 'document-$attachmentId.txt',
                type: AttachmentType.document,
                fileSize: 128,
                mimeType: const Value('text/plain'),
                syncId: Value('perf-$name-a-$attachmentId'),
              ),
            );
          }
        }
      }
    }
    await db.transaction(() async {
      await db.batch((batch) {
        batch.insertAll(db.conversations, chats);
        batch.insertAll(db.messages, messages);
        batch.insertAll(db.attachments, attachments);
      });
    });
    return PerfSeed(this);
  }
}

class PerfSeed {
  PerfSeed(this.fixture);
  final PerfFixture fixture;
  int get conversationId => 1;
  List<int> get conversationIds =>
      List.generate(fixture.conversations, (i) => i + 1);
  List<int> get messageIds =>
      List.generate(fixture.messagesPerConversation, (i) => i + 1);
  Map<String, int> get totals => {
    'conversations': fixture.conversations,
    'messages': fixture.messageTotal,
    'attachments': fixture.attachmentTotal,
  };
}

/// Full ordered readback includes every column, including nullable sync dates.
Future<Map<String, Object>> readPerfSeed(AppDatabase db) async => {
  'conversations':
      (await (db.select(
            db.conversations,
          )..orderBy([(r) => OrderingTerm.asc(r.id)])).get())
          .map((r) => r.toJson())
          .toList(),
  'messages':
      (await (db.select(
            db.messages,
          )..orderBy([(r) => OrderingTerm.asc(r.id)])).get())
          .map((r) => r.toJson())
          .toList(),
  'attachments':
      (await (db.select(
            db.attachments,
          )..orderBy([(r) => OrderingTerm.asc(r.id)])).get())
          .map((r) => r.toJson())
          .toList(),
};
