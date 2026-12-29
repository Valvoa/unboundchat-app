// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/repositories/attachment_repository.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_data_builders.dart';

class _AttachmentQueries extends QueryInterceptor {
  int reads = 0;
  bool failReads = false;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String sql,
    List<Object?> args,
  ) {
    if (sql.replaceAll('"', '').startsWith('SELECT * FROM attachments')) {
      reads++;
      if (failReads) throw StateError('private fixture failure');
    }
    return executor.runSelect(sql, args);
  }
}

Future<void> _drain() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  test(
    'batch membership, cached replay and logged recovery stay live',
    () async {
      final queries = _AttachmentQueries();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(queries),
      );
      addTearDown(db.close);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final conversation = await insertTestConversation(db);
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
      );
      final other = await insertTestMessage(
        db,
        conversationId: conversation.id,
      );
      final repo = AttachmentRepository(db);
      final attachment = await repo.createAttachment(
        messageId: message.id,
        filePath: '/fixture/document.pdf',
        fileName: 'document.pdf',
        type: AttachmentType.document,
        fileSize: 1,
      );
      final values = <List<Attachment>>[];
      final errors = <Object>[];
      final first = repo
          .watchAttachments(message.id)
          .listen(values.add, onError: errors.add);
      addTearDown(first.cancel);
      await _drain();
      expect(values, [
        [attachment],
      ]);
      queries.reads = 0;
      final replay = <List<Attachment>>[];
      final duplicate = repo
          .watchAttachments(message.id)
          .listen(replay.add, onError: errors.add);
      addTearDown(duplicate.cancel);
      await _drain();
      expect(replay, [
        [attachment],
      ]);
      expect(
        queries.reads,
        0,
        reason: 'A returning row reuses loaded metadata',
      );

      final added = <List<Attachment>>[];
      final second = repo
          .watchAttachments(other.id)
          .listen(added.add, onError: errors.add);
      addTearDown(second.cancel);
      await _drain();
      expect(added, [isEmpty]);
      expect(
        values,
        hasLength(1),
        reason: 'Growing the window keeps row heights stable',
      );
      expect(queries.reads, 1);
      queries.failReads = true;
      db.notifyUpdates({TableUpdate.onTable(db.attachments)});
      await _drain();
      expect(errors, hasLength(3));
      expect(logs.join('\n'), contains('event=chat.attachment_read.failed'));
      expect(logs.join('\n'), contains('errorCode=async_read_failed'));
      expect(logs.join('\n'), isNot(contains('private fixture failure')));
      queries.failReads = false;
      db.notifyUpdates({TableUpdate.onTable(db.attachments)});
      await _drain();
      expect(values, [
        [attachment],
        [attachment],
      ], reason: 'Equal data clears the error');
      await second.cancel();
      await _drain();
      expect(values, hasLength(2));
    },
  );

  test(
    '5000 retained message watches share attachment invalidation reads',
    () async {
      final queries = _AttachmentQueries();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(queries),
      );
      addTearDown(db.close);
      final conversation = await insertTestConversation(db);
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
      );
      final repo = AttachmentRepository(db);
      final subscriptions = <StreamSubscription<List<Attachment>>>[];
      addTearDown(() async {
        for (final subscription in subscriptions) {
          await subscription.cancel();
        }
      });
      final snapshots = <int, List<Attachment>>{};
      final ready = Completer<void>();
      for (var id = message.id; id < message.id + 5000; id++) {
        subscriptions.add(
          repo.watchAttachments(id).listen((rows) {
            snapshots[id] = rows;
            if (snapshots.length == 5000 && !ready.isCompleted) {
              ready.complete();
            }
          }),
        );
      }
      await ready.future;
      await _drain();
      queries.reads = 0;
      final attachment = await repo.createAttachment(
        messageId: message.id,
        filePath: '/fixture/image.jpg',
        fileName: 'image.jpg',
        type: AttachmentType.image,
        fileSize: 1,
      );
      await _drain();
      expect(snapshots[message.id], [attachment]);
      expect(snapshots[message.id + 1], isEmpty);
      expect(
        queries.reads,
        lessThanOrEqualTo(1),
        reason: 'One attachment update must read one batch, not 5000 messages',
      );

      queries.reads = 0;
      await (db.update(
        db.attachments,
      )..where((a) => a.id.equals(attachment.id))).write(
        const AttachmentsCompanion(filePath: Value('/fixture/downloaded.jpg')),
      );
      await _drain();
      expect(snapshots[message.id]!.single.filePath, '/fixture/downloaded.jpg');
      expect(queries.reads, 1);
      await (db.delete(
        db.attachments,
      )..where((a) => a.id.equals(attachment.id))).go();
      await _drain();
      expect(snapshots[message.id], isEmpty);
      for (final subscription in subscriptions) {
        await subscription.cancel();
      }
      subscriptions.clear();
      await _drain();
      queries.reads = 0;
      db.notifyUpdates({TableUpdate.onTable(db.attachments)});
      await _drain();
      expect(
        queries.reads,
        0,
        reason: 'Closing history releases the database watch',
      );
    },
  );
}
