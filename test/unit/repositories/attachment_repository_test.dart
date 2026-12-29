// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/repositories/attachment_repository.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/file/file_picker_service.dart' as picker;
import 'package:unboundchat/services/chat/chat_message_history_builder.dart';

import '../../helpers/test_data_builders.dart';
import '../../helpers/test_database.dart';
import '../../helpers/test_models.dart';

void main() {
  late AppDatabase db;
  late AttachmentRepository repo;

  setUp(() {
    db = createTestDatabase();
    repo = AttachmentRepository(db);
  });

  tearDown(() async {
    await db.close();
  });

  group('AttachmentRepository.createAttachment', () {
    test('inserts a row with all required fields', () async {
      final conversation = await insertTestConversation(db);
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
      );

      final attachment = await repo.createAttachment(
        messageId: message.id,
        filePath: '/tmp/file.png',
        fileName: 'file.png',
        type: AttachmentType.image,
        fileSize: 1024,
      );

      expect(attachment.id, greaterThan(0));
      expect(attachment.messageId, message.id);
      expect(attachment.filePath, '/tmp/file.png');
      expect(attachment.fileName, 'file.png');
      expect(attachment.type, AttachmentType.image);
      expect(attachment.fileSize, 1024);
      expect(attachment.mimeType, isNull);
      expect(attachment.thumbnailPath, isNull);
    });

    test('persists optional mimeType and thumbnailPath', () async {
      final conversation = await insertTestConversation(db);
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
      );

      final attachment = await repo.createAttachment(
        messageId: message.id,
        filePath: '/tmp/photo.jpg',
        fileName: 'photo.jpg',
        type: AttachmentType.image,
        fileSize: 4096,
        mimeType: 'image/jpeg',
        thumbnailPath: '/tmp/photo.thumb.jpg',
      );

      final fromDb = await repo.getAttachmentsForMessage(message.id);
      expect(fromDb, hasLength(1));
      expect(fromDb.first.mimeType, 'image/jpeg');
      expect(fromDb.first.thumbnailPath, '/tmp/photo.thumb.jpg');
      expect(fromDb.first.id, attachment.id);
    });
  });

  test('replacement keeps row, message link and sync identity', () async {
    final directory = await Directory.systemTemp.createTemp('replace_');
    addTearDown(() => directory.delete(recursive: true));
    final source = File('${directory.path}/new.txt')
      ..writeAsStringSync('new evidence');
    final conversation = await insertTestConversation(db);
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
    );
    final original = await repo.createAttachment(
      messageId: message.id,
      filePath: '${directory.path}/missing.txt',
      fileName: 'missing.txt',
      type: AttachmentType.document,
      fileSize: 5,
    );
    await (db.update(db.attachments)
          ..where((row) => row.id.equals(original.id)))
        .write(const AttachmentsCompanion(syncId: Value('stable-sync-id')));

    final replaced = await repo.replaceAttachmentFile(
      attachmentId: original.id,
      replacement: picker.PickedAttachment(
        path: source.path,
        name: 'new.txt',
        size: source.lengthSync(),
        mimeType: 'text/plain',
        type: picker.AttachmentType.document,
      ),
      copyToStorage: (file, messageId) async {
        expect(messageId, message.id);
        final copied = '${directory.path}/stored.txt';
        await File(file.path).copy(copied);
        return copied;
      },
    );

    expect(replaced.id, original.id);
    expect(replaced.messageId, message.id);
    expect(replaced.syncId, 'stable-sync-id');
    expect(replaced.fileName, 'new.txt');
    expect(await File(replaced.filePath).readAsString(), 'new evidence');
    expect(await repo.getAttachmentsForMessage(message.id), hasLength(1));
    const identity = LocalDataIdentity.guest();
    final history =
        await ChatMessageHistoryBuilder(
          loadAttachments: repo.getAttachmentsForMessage,
          currentIdentity: () => identity,
          isPartitionReady: () => true,
        ).build(
          messages: [message],
          model: testModelGpt4o,
          expectedIdentity: identity,
        );
    expect(history.single.content, contains('new evidence'));
  });

  test('failed replacement copy leaves the old row untouched', () async {
    final conversation = await insertTestConversation(db);
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
    );
    final original = await repo.createAttachment(
      messageId: message.id,
      filePath: '/missing/original.txt',
      fileName: 'original.txt',
      type: AttachmentType.document,
      fileSize: 1,
    );
    await expectLater(
      repo.replaceAttachmentFile(
        attachmentId: original.id,
        replacement: picker.PickedAttachment(
          path: '/missing/replacement.txt',
          name: 'replacement.txt',
          size: 1,
          mimeType: 'text/plain',
          type: picker.AttachmentType.document,
        ),
        copyToStorage: (_, _) async =>
            throw const FileSystemException('copy failed'),
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(await repo.getAttachmentById(original.id), original);
  });

  group('AttachmentRepository.getAttachmentsForMessage', () {
    test('returns empty list when message has no attachments', () async {
      final conversation = await insertTestConversation(db);
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
      );

      final attachments = await repo.getAttachmentsForMessage(message.id);
      expect(attachments, isEmpty);
    });

    test(
      'returns only attachments belonging to the requested message',
      () async {
        final conversation = await insertTestConversation(db);
        final messageA = await insertTestMessage(
          db,
          conversationId: conversation.id,
        );
        final messageB = await insertTestMessage(
          db,
          conversationId: conversation.id,
        );

        await repo.createAttachment(
          messageId: messageA.id,
          filePath: '/a.png',
          fileName: 'a.png',
          type: AttachmentType.image,
          fileSize: 1,
        );
        await repo.createAttachment(
          messageId: messageB.id,
          filePath: '/b.png',
          fileName: 'b.png',
          type: AttachmentType.image,
          fileSize: 2,
        );
        await repo.createAttachment(
          messageId: messageA.id,
          filePath: '/a2.png',
          fileName: 'a2.png',
          type: AttachmentType.image,
          fileSize: 3,
        );

        final aAttachments = await repo.getAttachmentsForMessage(messageA.id);
        expect(aAttachments, hasLength(2));
        expect(
          aAttachments.map((a) => a.fileName).toSet(),
          equals({'a.png', 'a2.png'}),
        );
      },
    );
  });

  group('AttachmentRepository.getAttachmentsForConversation', () {
    test(
      'returns attachments across all messages in the conversation',
      () async {
        final conversation = await insertTestConversation(db);
        final otherConv = await insertTestConversation(db);
        final messageA = await insertTestMessage(
          db,
          conversationId: conversation.id,
        );
        final messageB = await insertTestMessage(
          db,
          conversationId: conversation.id,
        );
        final messageOther = await insertTestMessage(
          db,
          conversationId: otherConv.id,
        );

        await repo.createAttachment(
          messageId: messageA.id,
          filePath: '/a.png',
          fileName: 'a.png',
          type: AttachmentType.image,
          fileSize: 1,
        );
        await repo.createAttachment(
          messageId: messageB.id,
          filePath: '/b.pdf',
          fileName: 'b.pdf',
          type: AttachmentType.document,
          fileSize: 2,
        );
        // Attachment on a different conversation must not leak through.
        await repo.createAttachment(
          messageId: messageOther.id,
          filePath: '/other.png',
          fileName: 'other.png',
          type: AttachmentType.image,
          fileSize: 3,
        );

        final convAttachments = await repo.getAttachmentsForConversation(
          conversation.id,
        );
        expect(convAttachments, hasLength(2));
        expect(
          convAttachments.map((a) => a.fileName).toSet(),
          equals({'a.png', 'b.pdf'}),
        );
      },
    );
  });

  group('AttachmentRepository.getImagesForConversation', () {
    test('filters to image-typed attachments only', () async {
      final conversation = await insertTestConversation(db);
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
      );

      await repo.createAttachment(
        messageId: message.id,
        filePath: '/img.png',
        fileName: 'img.png',
        type: AttachmentType.image,
        fileSize: 1,
      );
      await repo.createAttachment(
        messageId: message.id,
        filePath: '/doc.pdf',
        fileName: 'doc.pdf',
        type: AttachmentType.document,
        fileSize: 2,
      );

      final images = await repo.getImagesForConversation(conversation.id);
      expect(images, hasLength(1));
      expect(images.single.fileName, 'img.png');
    });
  });

  group('AttachmentRepository.deleteAttachment', () {
    test('removes a single attachment row and its local files', () async {
      final conversation = await insertTestConversation(db);
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
      );
      final tempDir = await Directory.systemTemp.createTemp(
        'attachment_repository_delete_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final dropFile = File('${tempDir.path}/drop.png');
      final dropThumbnail = File('${tempDir.path}/drop.thumb.png');
      await dropFile.writeAsBytes([1, 2]);
      await dropThumbnail.writeAsBytes([3]);

      final keep = await repo.createAttachment(
        messageId: message.id,
        filePath: '/keep.png',
        fileName: 'keep.png',
        type: AttachmentType.image,
        fileSize: 1,
      );
      final drop = await repo.createAttachment(
        messageId: message.id,
        filePath: dropFile.path,
        fileName: 'drop.png',
        type: AttachmentType.image,
        fileSize: 2,
        thumbnailPath: dropThumbnail.path,
      );

      await repo.deleteAttachment(drop.id);

      expect(await dropFile.exists(), isFalse);
      expect(await dropThumbnail.exists(), isFalse);
      final remaining = await repo.getAttachmentsForMessage(message.id);
      expect(remaining, hasLength(1));
      expect(remaining.single.id, keep.id);
    });
  });

  group('AttachmentRepository.deleteAttachmentsForMessage', () {
    test('removes every attachment for the given message and leaves '
        'others untouched', () async {
      final conversation = await insertTestConversation(db);
      final messageA = await insertTestMessage(
        db,
        conversationId: conversation.id,
      );
      final messageB = await insertTestMessage(
        db,
        conversationId: conversation.id,
      );

      await repo.createAttachment(
        messageId: messageA.id,
        filePath: '/a1.png',
        fileName: 'a1.png',
        type: AttachmentType.image,
        fileSize: 1,
      );
      await repo.createAttachment(
        messageId: messageA.id,
        filePath: '/a2.png',
        fileName: 'a2.png',
        type: AttachmentType.image,
        fileSize: 2,
      );
      await repo.createAttachment(
        messageId: messageB.id,
        filePath: '/b.png',
        fileName: 'b.png',
        type: AttachmentType.image,
        fileSize: 3,
      );

      await repo.deleteAttachmentsForMessage(messageA.id);

      expect(await repo.getAttachmentsForMessage(messageA.id), isEmpty);
      expect(await repo.getAttachmentsForMessage(messageB.id), hasLength(1));
    });
  });

  group('AttachmentRepository.watchAttachments', () {
    test('emits updates when attachments are added', () async {
      final conversation = await insertTestConversation(db);
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
      );

      final stream = repo.watchAttachments(message.id);
      final emissions = <int>[];
      final subscription = stream.listen((rows) => emissions.add(rows.length));

      // Initial emission (empty).
      await Future<void>.delayed(Duration.zero);

      await repo.createAttachment(
        messageId: message.id,
        filePath: '/x.png',
        fileName: 'x.png',
        type: AttachmentType.image,
        fileSize: 1,
      );
      // Invalidations are coalesced: the re-read lands after the write's own
      // microtasks, so wait (bounded) for it rather than for one turn.
      for (
        var turn = 0;
        turn < 100 && (emissions.isEmpty || emissions.last != 1);
        turn++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }

      await subscription.cancel();

      expect(emissions, contains(0));
      expect(emissions.last, 1);
    });
  });
}
