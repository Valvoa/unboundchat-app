// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart' show NativeDatabase, SqliteException;
// ignore: experimental_member_use
import 'package:drift/remote.dart' show DriftRemoteException;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../helpers/test_database.dart';
import '../../helpers/test_data_builders.dart';

Matcher _isWrappedSqliteError(Matcher extendedResultCode) {
  return isA<DriftRemoteException>().having(
    (error) => error.remoteCause,
    'remoteCause',
    isA<SqliteException>().having(
      (error) => error.extendedResultCode,
      'extendedResultCode',
      extendedResultCode,
    ),
  );
}

Future<AppDatabase> _createBackgroundTestDatabase(String suffix) async {
  final directory = Directory('build/test_databases');
  await directory.create(recursive: true);
  final file = File(
    '${directory.path}/message_repository_${suffix}_'
    '${DateTime.now().microsecondsSinceEpoch}.sqlite',
  );
  final database = AppDatabase.forTesting(
    NativeDatabase.createInBackground(file),
  );
  addTearDown(() async {
    await database.close();
    if (await file.exists()) await file.delete();
  });
  return database;
}

void main() {
  late AppDatabase db;
  late MessageRepository repo;
  late Conversation testConversation;
  var dbClosed = false;

  setUp(() async {
    dbClosed = false;
    db = createTestDatabase();
    repo = MessageRepositoryImpl(db);
    // Create a conversation to hold messages
    testConversation = await insertTestConversation(db, title: 'Test Conv');
  });

  tearDown(() async {
    if (!dbClosed) await db.close();
  });

  test('latest content bounded read stays live after insert', () async {
    for (var i = 0; i < 50; i++) {
      await insertTestMessage(
        db,
        conversationId: testConversation.id,
        content: 'message $i',
      );
    }
    final events = StreamIterator(
      repo.watchLatestMessageContent(testConversation.id),
    );
    addTearDown(events.cancel);
    expect(await events.moveNext(), isTrue);
    expect(events.current, 'message 49');
    await insertTestMessage(
      db,
      conversationId: testConversation.id,
      content: 'message 50',
    );
    expect(await events.moveNext().timeout(const Duration(seconds: 2)), isTrue);
    expect(events.current, 'message 50');
  });

  test(
    'latest content matches history ties and skips deleted newest',
    () async {
      final timestamp = DateTime.utc(2026, 9, 19);
      Future<int> insert(
        String content, {
        bool deleted = false,
        MessageRole role = MessageRole.assistant,
        String? toolCalls,
      }) => db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: testConversation.id,
              content: content,
              role: role,
              status: MessageStatus.streaming,
              createdAt: Value(timestamp),
              isDeleted: Value(deleted),
              toolCalls: Value(toolCalls),
            ),
          );
      final lowerId = await insert('lower id', role: MessageRole.user);
      final higherId = await insert('higher id');
      expect(higherId, greaterThan(lowerId));
      expect(
        await repo.watchLatestMessageContent(testConversation.id).first,
        'higher id',
      );
      await insert('deleted newest', deleted: true);
      final history = await repo.watchMessages(testConversation.id).first;
      expect(history.last.id, higherId);
      expect(
        await repo.watchLatestMessageContent(testConversation.id).first,
        history.last.content,
      );
      expect(history.map((message) => message.content), [
        'lower id',
        'higher id',
      ]);

      await insert('tool result', role: MessageRole.tool);
      await insert('system instruction', role: MessageRole.system);
      await insert('  ', toolCalls: '[{"name":"skill_view"}]');
      expect(
        await repo.watchLatestMessageContent(testConversation.id).first,
        'higher id',
      );
      await insert('readable answer', toolCalls: '[{"name":"skill_view"}]');
      expect(
        await repo.watchLatestMessageContent(testConversation.id).first,
        'readable answer',
      );
    },
  );

  test('latest content uses the existing partial index', () async {
    final plan = await db
        .customSelect(
          'EXPLAIN QUERY PLAN SELECT content FROM messages '
          'WHERE conversation_id = 1 AND is_deleted = 0 '
          'ORDER BY created_at DESC, id DESC LIMIT 1',
        )
        .get();
    final details = plan.map((row) => row.read<String>('detail')).join('\n');
    stdout.writeln('latest content query plan:\n$details');
    expect(details, contains('idx_messages_conversation'));
  });

  test('watchMessages keeps all non-deleted rows in ascending order', () async {
    final base = DateTime.utc(2026, 9, 19);
    for (final i in [2, 0, 3, 1]) {
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: testConversation.id,
              content: 'message $i',
              role: MessageRole.user,
              status: MessageStatus.sent,
              createdAt: Value(base.add(Duration(seconds: i))),
              isDeleted: Value(i == 3),
            ),
          );
    }
    expect(
      (await repo.watchMessages(testConversation.id).first).map(
        (message) => message.content,
      ),
      ['message 0', 'message 1', 'message 2'],
    );
  });

  group('MessageRepository', () {
    group('create and read', () {
      test('createMessage returns message with id', () async {
        final msg = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'Hello world',
          role: MessageRole.user,
        ))!;

        expect(msg.id, greaterThan(0));
        expect(msg.content, 'Hello world');
        expect(msg.role, MessageRole.user);
        expect(msg.status, MessageStatus.sent);
        expect(msg.conversationId, testConversation.id);
        expect(msg.isDeleted, isFalse);
      });

      test('wrapped foreign-key insert failure returns null', () async {
        await db.close();
        dbClosed = true;
        final backgroundDb = await _createBackgroundTestDatabase('fk_787');
        final conversation = await insertTestConversation(
          backgroundDb,
          title: 'Background conversation',
        );
        await backgroundDb.customStatement('''
          CREATE TRIGGER delete_conversation_before_message_insert
          BEFORE INSERT ON messages
          BEGIN
            DELETE FROM conversations WHERE id = NEW.conversation_id;
          END
        ''');

        await expectLater(
          backgroundDb
              .into(backgroundDb.messages)
              .insert(
                MessagesCompanion.insert(
                  conversationId: conversation.id,
                  content: 'Probe',
                  role: MessageRole.user,
                  status: MessageStatus.sent,
                ),
              ),
          throwsA(_isWrappedSqliteError(equals(787))),
        );

        final backgroundRepo = MessageRepositoryImpl(backgroundDb);
        expect(
          await backgroundRepo.createMessage(
            conversationId: conversation.id,
            content: 'Survives the race',
            role: MessageRole.user,
          ),
          isNull,
        );
      });

      test(
        'only wrapped foreign-key SQLite errors are mapped to null',
        () async {
          await db.close();
          dbClosed = true;
          final backgroundDb = await _createBackgroundTestDatabase('non_787');
          final conversation = await insertTestConversation(
            backgroundDb,
            title: 'Background conversation',
          );
          final backgroundRepo = MessageRepositoryImpl(backgroundDb);
          await backgroundDb.customStatement('''
          CREATE TRIGGER delete_conversation_before_message_insert
          BEFORE INSERT ON messages
          BEGIN
            DELETE FROM conversations WHERE id = NEW.conversation_id;
          END
        ''');
          expect(
            await backgroundRepo.createMessage(
              conversationId: conversation.id,
              content: 'Foreign-key race',
              role: MessageRole.user,
            ),
            isNull,
          );
          await backgroundDb.customStatement(
            'DROP TRIGGER delete_conversation_before_message_insert',
          );
          await backgroundDb.customStatement('''
          CREATE TRIGGER reject_message_insert
          BEFORE INSERT ON messages
          BEGIN
            SELECT RAISE(ABORT, 'forced non-foreign-key failure');
          END
        ''');

          await expectLater(
            backgroundRepo.createMessage(
              conversationId: conversation.id,
              content: 'Must propagate',
              role: MessageRole.user,
            ),
            throwsA(_isWrappedSqliteError(isNot(equals(787)))),
          );
        },
      );

      test('getMessage returns created message', () async {
        final created = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'Find me',
          role: MessageRole.assistant,
          modelId: 'anthropic/claude-3.5-sonnet',
        ))!;

        final found = await repo.getMessage(created.id);
        expect(found, isNotNull);
        expect(found!.content, 'Find me');
        expect(found.modelId, 'anthropic/claude-3.5-sonnet');
      });

      test('getMessage returns null for missing id', () async {
        final found = await repo.getMessage(99999);
        expect(found, isNull);
      });

      test('getMessages returns all in conversation', () async {
        await repo.createMessage(
          conversationId: testConversation.id,
          content: 'First',
          role: MessageRole.user,
        );
        await repo.createMessage(
          conversationId: testConversation.id,
          content: 'Second',
          role: MessageRole.assistant,
        );

        final messages = await repo.getMessages(testConversation.id);
        expect(messages, hasLength(2));
        // Should be in chronological order
        expect(messages[0].content, 'First');
        expect(messages[1].content, 'Second');
      });

      test('getMessages filters by conversation', () async {
        final otherConv = await insertTestConversation(db, title: 'Other');

        await repo.createMessage(
          conversationId: testConversation.id,
          content: 'In test conv',
          role: MessageRole.user,
        );
        await repo.createMessage(
          conversationId: otherConv.id,
          content: 'In other conv',
          role: MessageRole.user,
        );

        final messages = await repo.getMessages(testConversation.id);
        expect(messages, hasLength(1));
        expect(messages[0].content, 'In test conv');
      });
    });

    group('update', () {
      test(
        'guarded append uses UTF-8 length and detects stale content',
        () async {
          final message = await insertTestMessage(
            db,
            conversationId: testConversation.id,
            content: 'a😀',
            role: MessageRole.assistant,
            status: MessageStatus.streaming,
          );
          expect(
            await repo.appendStreamingContent(message.id, ' café', 5),
            StreamingContentAppendResult.appended,
          );
          expect((await repo.getMessage(message.id))!.content, 'a😀 café');
          expect(
            await repo.appendStreamingContent(message.id, ' stale', 5),
            StreamingContentAppendResult.mismatch,
          );
          expect((await repo.getMessage(message.id))!.content, 'a😀 café');
          await (db.update(db.messages)..where((t) => t.id.equals(message.id)))
              .write(const MessagesCompanion(isDeleted: Value(true)));
          expect(
            await repo.appendStreamingContent(message.id, ' gone', 11),
            StreamingContentAppendResult.missing,
          );
        },
      );

      test(
        'terminal settlement verifies exact content without a full rewrite',
        () async {
          final message = await insertTestMessage(
            db,
            conversationId: testConversation.id,
            content: '',
            role: MessageRole.assistant,
            status: MessageStatus.streaming,
          );
          await db.customStatement('CREATE TABLE content_writes (n INTEGER)');
          await db.customStatement('''
          CREATE TRIGGER count_content_writes AFTER UPDATE OF content ON messages
          BEGIN INSERT INTO content_writes (n) VALUES (1); END
        ''');
          expect(
            await repo.appendStreamingContent(message.id, 'exact', 0),
            StreamingContentAppendResult.appended,
          );
          expect(await repo.updateContent(message.id, 'exact'), isTrue);
          expect(await repo.updateContent(message.id, 'exact'), isTrue);
          expect(
            await repo.completeStreamingMessage(message.id, 'exact'),
            isTrue,
          );
          expect((await repo.getMessage(message.id))!.content, 'exact');
          final writes = await db
              .customSelect('SELECT COUNT(*) AS n FROM content_writes')
              .getSingle();
          expect(writes.read<int>('n'), 1);
        },
      );

      test(
        'streaming fast write leaves revision and sync queue unchanged',
        () async {
          final queue = SyncQueueManager(db);
          final fastRepo = MessageRepositoryImpl(db, queue);
          final message = (await fastRepo.createMessage(
            conversationId: testConversation.id,
            content: '',
            role: MessageRole.assistant,
            status: MessageStatus.streaming,
          ))!;
          expect(
            await fastRepo.updateStreamingContent(message.id, 'partial'),
            isTrue,
          );
          final updated = (await fastRepo.getMessage(message.id))!;
          expect(updated.content, 'partial');
          expect(updated.localRevision, message.localRevision);
          expect(updated.pendingSync, isFalse);
          expect(await queue.getPendingCount(), 0);
        },
      );

      test(
        'streaming fast write falls back to ordinary sent-row update',
        () async {
          final queue = SyncQueueManager(db);
          final fastRepo = MessageRepositoryImpl(db, queue);
          final messages = <Message>[];
          for (var i = 0; i < 2; i++) {
            messages.add(
              await insertTestMessage(
                db,
                conversationId: testConversation.id,
                content: 'before',
                role: MessageRole.assistant,
                status: MessageStatus.sent,
              ),
            );
          }
          expect(
            await fastRepo.updateStreamingContent(messages[0].id, 'after'),
            isTrue,
          );
          expect(await fastRepo.updateContent(messages[1].id, 'after'), isTrue);
          final fast = (await fastRepo.getMessage(messages[0].id))!;
          final ordinary = (await fastRepo.getMessage(messages[1].id))!;
          expect(
            fast,
            ordinary.copyWith(id: fast.id, createdAt: fast.createdAt),
          );
          expect(fast.localRevision, messages[0].localRevision + 1);
          expect(fast.pendingSync, isTrue);
          final pending = await queue.getPendingOperations();
          expect(
            pending
                .where((op) => op.entityType == 'message')
                .map((op) => op.entityId),
            unorderedEquals(messages.map((m) => m.id)),
          );
        },
      );

      test('streaming fast write rejects deleted and missing rows', () async {
        final message = await insertTestMessage(
          db,
          conversationId: testConversation.id,
          content: 'before',
          role: MessageRole.assistant,
          status: MessageStatus.streaming,
        );
        await (db.update(db.messages)..where((t) => t.id.equals(message.id)))
            .write(const MessagesCompanion(isDeleted: Value(true)));
        expect(await repo.updateStreamingContent(message.id, 'after'), isFalse);
        expect((await repo.getMessage(message.id))!.content, 'before');
        expect(await repo.updateStreamingContent(-1, 'after'), isFalse);
      });

      test('updateContent changes message text', () async {
        final msg = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'Original',
          role: MessageRole.assistant,
        ))!;

        await repo.updateContent(msg.id, 'Updated content');

        final found = await repo.getMessage(msg.id);
        expect(found!.content, 'Updated content');
      });

      test('streaming placeholder syncs only after final completion', () async {
        final syncQueueManager = SyncQueueManager(db);
        final syncingRepo = MessageRepositoryImpl(db, syncQueueManager);

        final msg = (await syncingRepo.createMessage(
          conversationId: testConversation.id,
          content: '',
          role: MessageRole.assistant,
          status: MessageStatus.streaming,
        ))!;

        expect(msg.pendingSync, isFalse);
        expect(await syncQueueManager.getPendingCount(), 0);

        await syncingRepo.updateContent(msg.id, 'Partial response');
        expect(await syncQueueManager.getPendingCount(), 0);

        await syncingRepo.completeStreamingMessage(msg.id, 'Final response');

        final completed = await syncingRepo.getMessage(msg.id);
        expect(completed, isNotNull);
        expect(completed!.content, 'Final response');
        expect(completed.status, MessageStatus.sent);
        expect(completed.pendingSync, isTrue);

        final pending = await syncQueueManager.getPendingOperations();
        expect(pending, hasLength(1));
        expect(pending.single.entityType, 'message');
        expect(pending.single.entityId, msg.id);
        expect(pending.single.operation, SyncOperation.create);
      });

      test(
        'startup reconciliation preserves partial content and queues sync',
        () async {
          final syncQueueManager = SyncQueueManager(db);
          final syncingRepo = MessageRepositoryImpl(db, syncQueueManager);
          final message = (await syncingRepo.createMessage(
            conversationId: testConversation.id,
            content: 'Partial response already received',
            role: MessageRole.assistant,
            status: MessageStatus.streaming,
          ))!;

          expect(await syncingRepo.reconcileInterruptedStreamingMessages(), 1);

          final reconciled = await syncingRepo.getMessage(message.id);
          expect(reconciled, isNotNull);
          expect(reconciled!.content, 'Partial response already received');
          expect(reconciled.status, MessageStatus.interrupted);
          expect(reconciled.pendingSync, isTrue);
          final pending = await syncQueueManager.getPendingOperations();
          expect(pending, hasLength(1));
          expect(pending.single.entityId, message.id);
          expect(pending.single.operation, SyncOperation.create);
        },
      );

      test('sent message edits create a new sync revision', () async {
        final syncQueueManager = SyncQueueManager(db);
        final syncingRepo = MessageRepositoryImpl(db, syncQueueManager);
        final msg = (await syncingRepo.createMessage(
          conversationId: testConversation.id,
          content: 'Original',
          role: MessageRole.user,
        ))!;

        await syncQueueManager.removeForEntity(
          entityType: 'message',
          entityId: msg.id,
        );
        await syncQueueManager.removeForEntity(
          entityType: 'conversation',
          entityId: testConversation.id,
        );
        await (db.update(db.messages)..where((t) => t.id.equals(msg.id))).write(
          const MessagesCompanion(
            syncId: Value('message-1'),
            localRevision: Value(3),
            pendingSync: Value(false),
          ),
        );

        expect(await syncingRepo.updateContent(msg.id, 'Edited'), isTrue);

        final updated = await syncingRepo.getMessage(msg.id);
        expect(updated!.content, 'Edited');
        expect(updated.localRevision, 4);
        expect(updated.pendingSync, isTrue);
        final pending = await syncQueueManager.getPendingOperations();
        expect(pending, hasLength(1));
        expect(pending.single.operation, SyncOperation.update);
        expect(pending.single.syncId, 'message-1');
      });

      test('updateStatus changes message status', () async {
        final msg = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'Streaming...',
          role: MessageRole.assistant,
          status: MessageStatus.streaming,
        ))!;

        await repo.updateStatus(msg.id, MessageStatus.sent);

        final found = await repo.getMessage(msg.id);
        expect(found!.status, MessageStatus.sent);
      });

      test('updateCost sets cost value', () async {
        final msg = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'Costly message',
          role: MessageRole.assistant,
        ))!;

        await repo.updateCost(msg.id, 0.0025);

        final found = await repo.getMessage(msg.id);
        expect(found!.cost, closeTo(0.0025, 0.0001));
      });

      test(
        'deleted conversation turns streaming writes into sentinels',
        () async {
          final placeholder = (await repo.createMessage(
            conversationId: testConversation.id,
            content: '',
            role: MessageRole.assistant,
            status: MessageStatus.streaming,
          ))!;

          await db.transaction(() async {
            await (db.delete(db.messages)..where(
                  (message) =>
                      message.conversationId.equals(testConversation.id),
                ))
                .go();
            await (db.delete(db.conversations)..where(
                  (conversation) => conversation.id.equals(testConversation.id),
                ))
                .go();
          });

          expect(
            await repo.createMessage(
              conversationId: testConversation.id,
              content: 'late insert',
              role: MessageRole.assistant,
              status: MessageStatus.streaming,
            ),
            isNull,
          );
          expect(
            await repo.updateContent(placeholder.id, 'late update'),
            isFalse,
          );
          expect(
            await repo.updateStatus(placeholder.id, MessageStatus.sent),
            isFalse,
          );
          expect(
            await repo.completeStreamingMessage(placeholder.id, 'late finish'),
            isFalse,
          );
          expect(
            await repo.updateThinkingContent(placeholder.id, 'late reasoning'),
            isFalse,
          );
        },
      );
    });

    group('prepareUserMessageForResend', () {
      test(
        'stages the user edit then removes the local suffix on commit',
        () async {
          final earlier = (await repo.createMessage(
            conversationId: testConversation.id,
            content: 'Earlier',
            role: MessageRole.assistant,
          ))!;
          final target = (await repo.createMessage(
            conversationId: testConversation.id,
            content: 'Original prompt',
            role: MessageRole.user,
          ))!;
          final response = (await repo.createMessage(
            conversationId: testConversation.id,
            content: 'Old response',
            role: MessageRole.assistant,
          ))!;
          final later = (await repo.createMessage(
            conversationId: testConversation.id,
            content: 'Later prompt',
            role: MessageRole.user,
          ))!;

          await db
              .into(db.attachments)
              .insert(
                AttachmentsCompanion.insert(
                  messageId: target.id,
                  filePath: '/tmp/keep.png',
                  fileName: 'keep.png',
                  type: AttachmentType.image,
                  fileSize: 10,
                ),
              );
          await db
              .into(db.attachments)
              .insert(
                AttachmentsCompanion.insert(
                  messageId: later.id,
                  filePath: '/tmp/remove.png',
                  fileName: 'remove.png',
                  type: AttachmentType.image,
                  fileSize: 20,
                ),
              );

          final prepared = await repo.prepareUserMessageForResend(
            conversationId: testConversation.id,
            userMessageId: target.id,
            content: 'Edited prompt',
            tokenCount: 3,
          );

          expect(
            (await repo.getMessages(testConversation.id)).map((m) => m.id),
            [earlier.id, target.id, response.id, later.id],
          );
          final placeholder = (await repo.createMessage(
            conversationId: testConversation.id,
            content: '',
            role: MessageRole.assistant,
            status: MessageStatus.streaming,
          ))!;
          expect(
            await repo.commitUserMessageResend(
              conversationId: testConversation.id,
              userMessageId: target.id,
              assistantMessageId: placeholder.id,
            ),
            isTrue,
          );

          expect(prepared, isNotNull);
          expect(prepared!.id, target.id);
          expect(prepared.createdAt, target.createdAt);
          expect(prepared.content, 'Edited prompt');
          expect(prepared.tokenCount, 3);
          expect(prepared.status, MessageStatus.sent);
          expect(
            (await repo.getMessages(testConversation.id)).map((m) => m.id),
            [earlier.id, target.id, placeholder.id],
          );
          expect(await repo.getMessage(response.id), isNull);
          expect(await repo.getMessage(later.id), isNull);

          final attachments = await db.select(db.attachments).get();
          expect(attachments, hasLength(1));
          expect(attachments.single.messageId, target.id);
          expect(attachments.single.fileName, 'keep.png');
        },
      );

      test(
        'tombstones synced suffix rows and drops unsynced queued rows',
        () async {
          final syncQueueManager = SyncQueueManager(db);
          final syncingRepo = MessageRepositoryImpl(db, syncQueueManager);
          final conversation = await insertTestConversation(
            db,
            title: 'Synced conversation',
            syncId: 'conversation-sync',
          );
          final target = await insertTestMessage(
            db,
            conversationId: conversation.id,
            content: 'Original',
            role: MessageRole.user,
            status: MessageStatus.cancelled,
            syncId: 'user-sync',
          );
          final syncedResponse = await insertTestMessage(
            db,
            conversationId: conversation.id,
            content: 'Synced response',
            role: MessageRole.assistant,
            syncId: 'response-sync',
          );
          final localLater = await insertTestMessage(
            db,
            conversationId: conversation.id,
            content: 'Not uploaded',
            role: MessageRole.user,
          );
          await syncQueueManager.enqueueMessage(
            messageId: syncedResponse.id,
            syncId: syncedResponse.syncId,
            operation: SyncOperation.update,
          );
          await syncQueueManager.enqueueMessage(
            messageId: localLater.id,
            operation: SyncOperation.create,
          );

          final prepared = await syncingRepo.prepareUserMessageForResend(
            conversationId: conversation.id,
            userMessageId: target.id,
            content: 'Edited',
            tokenCount: 2,
          );

          final placeholder = (await syncingRepo.createMessage(
            conversationId: conversation.id,
            content: '',
            role: MessageRole.assistant,
            status: MessageStatus.streaming,
          ))!;
          expect(
            await syncingRepo.commitUserMessageResend(
              conversationId: conversation.id,
              userMessageId: target.id,
              assistantMessageId: placeholder.id,
            ),
            isTrue,
          );

          expect(prepared, isNotNull);
          expect(prepared!.status, MessageStatus.sent);
          expect(prepared.pendingSync, isTrue);
          expect(
            (await syncingRepo.getMessages(
              conversation.id,
            )).map((message) => message.id),
            [target.id, placeholder.id],
          );

          final tombstone = await syncingRepo.getMessage(syncedResponse.id);
          expect(tombstone, isNotNull);
          expect(tombstone!.isDeleted, isTrue);
          expect(tombstone.pendingSync, isTrue);
          expect(await syncingRepo.getMessage(localLater.id), isNull);

          final queued = await syncQueueManager.getAllPending();
          final responseOps = queued
              .where(
                (operation) =>
                    operation.entityType == 'message' &&
                    operation.entityId == syncedResponse.id,
              )
              .toList();
          expect(responseOps, hasLength(1));
          expect(responseOps.single.operation, SyncOperation.delete);
          expect(
            queued.where((operation) => operation.entityId == localLater.id),
            isEmpty,
          );
          expect(
            queued.any(
              (operation) =>
                  operation.entityType == 'message' &&
                  operation.entityId == target.id &&
                  operation.operation == SyncOperation.update,
            ),
            isTrue,
          );
        },
      );

      test(
        'rejects a stale or non-user target without changing history',
        () async {
          final assistant = (await repo.createMessage(
            conversationId: testConversation.id,
            content: 'Assistant',
            role: MessageRole.assistant,
          ))!;
          final later = (await repo.createMessage(
            conversationId: testConversation.id,
            content: 'Later',
            role: MessageRole.user,
          ))!;

          expect(
            await repo.prepareUserMessageForResend(
              conversationId: testConversation.id,
              userMessageId: assistant.id,
              content: 'Invalid',
              tokenCount: 2,
            ),
            isNull,
          );
          expect(
            (await repo.getMessages(testConversation.id)).map((m) => m.id),
            [assistant.id, later.id],
          );
        },
      );

      test(
        'an uncommitted resend keeps the conversation suffix intact',
        () async {
          final target = (await repo.createMessage(
            conversationId: testConversation.id,
            content: 'Original prompt',
            role: MessageRole.user,
          ))!;
          final response = (await repo.createMessage(
            conversationId: testConversation.id,
            content: 'Existing response',
            role: MessageRole.assistant,
          ))!;
          final later = (await repo.createMessage(
            conversationId: testConversation.id,
            content: 'Later prompt',
            role: MessageRole.user,
          ))!;

          final prepared = await repo.prepareUserMessageForResend(
            conversationId: testConversation.id,
            userMessageId: target.id,
            content: 'Edited prompt',
            tokenCount: 3,
          );

          expect(prepared, isNotNull);
          expect(
            (await repo.getMessages(testConversation.id)).map((m) => m.id),
            [target.id, response.id, later.id],
          );
        },
      );

      test(
        'does not delete attachment files when the resend transaction rolls back',
        () async {
          final target = (await repo.createMessage(
            conversationId: testConversation.id,
            content: 'Original prompt',
            role: MessageRole.user,
          ))!;
          final response = (await repo.createMessage(
            conversationId: testConversation.id,
            content: 'Old response',
            role: MessageRole.assistant,
          ))!;
          final tempDir = await Directory.systemTemp.createTemp(
            'message_repository_resend_rollback_',
          );
          addTearDown(() => tempDir.delete(recursive: true));
          final attachmentFile = File('${tempDir.path}/attachment.bin');
          final thumbnailFile = File('${tempDir.path}/attachment.thumb');
          await attachmentFile.writeAsBytes([1, 2, 3]);
          await thumbnailFile.writeAsBytes([4]);
          await db
              .into(db.attachments)
              .insert(
                AttachmentsCompanion.insert(
                  messageId: response.id,
                  filePath: attachmentFile.path,
                  fileName: 'attachment.bin',
                  type: AttachmentType.document,
                  fileSize: 3,
                  thumbnailPath: Value(thumbnailFile.path),
                ),
              );
          await db.customStatement('''
            CREATE TRIGGER fail_resend_update
            BEFORE UPDATE ON messages
            WHEN OLD.id = ${target.id}
            BEGIN
              SELECT RAISE(ABORT, 'forced resend failure');
            END
          ''');

          await expectLater(
            repo.prepareUserMessageForResend(
              conversationId: testConversation.id,
              userMessageId: target.id,
              content: 'Edited prompt',
              tokenCount: 3,
            ),
            throwsA(anything),
          );

          expect(await attachmentFile.exists(), isTrue);
          expect(await thumbnailFile.exists(), isTrue);
          expect(await repo.getMessage(response.id), isNotNull);
          expect(await db.select(db.attachments).get(), hasLength(1));
        },
      );
    });

    group('pagination', () {
      test('getMessagesPaginated respects limit', () async {
        // Create 5 messages
        for (var i = 0; i < 5; i++) {
          await repo.createMessage(
            conversationId: testConversation.id,
            content: 'Message $i',
            role: MessageRole.user,
          );
        }

        final page = await repo.getMessagesPaginated(
          testConversation.id,
          limit: 3,
        );
        expect(page, hasLength(3));
      });

      test('getMessagesPaginated before cursor returns older', () async {
        final messages = <Message>[];
        for (var i = 0; i < 5; i++) {
          messages.add(
            (await repo.createMessage(
              conversationId: testConversation.id,
              content: 'Message $i',
              role: MessageRole.user,
            ))!,
          );
        }

        // Get messages before the 4th message (index 3)
        final page = await repo.getMessagesPaginated(
          testConversation.id,
          limit: 10,
          before: MessagePageCursor.fromMessage(messages[3]),
        );

        // Should get the first 3 messages (indices 0, 1, 2)
        expect(page, hasLength(3));
        expect(page[0].content, 'Message 0');
        expect(page[2].content, 'Message 2');
      });

      test('getMessagesPaginated breaks equal-time ties by id', () async {
        final messages = <Message>[];
        for (var i = 0; i < 3; i++) {
          messages.add(
            (await repo.createMessage(
              conversationId: testConversation.id,
              content: 'Message $i',
              role: MessageRole.user,
            ))!,
          );
        }
        final tiedAt = DateTime.utc(2026, 9, 8, 12);
        await (db.update(db.messages)
              ..where((row) => row.conversationId.equals(testConversation.id)))
            .write(MessagesCompanion(createdAt: Value(tiedAt)));

        final page = await repo.getMessagesPaginated(
          testConversation.id,
          limit: 2,
        );

        expect(page.map((message) => message.id), [
          messages[1].id,
          messages[2].id,
        ]);
      });

      test('getMessagesPaginated includes a late-inserted old row', () async {
        Future<Message> createAt(String content, DateTime createdAt) async {
          final message = (await repo.createMessage(
            conversationId: testConversation.id,
            content: content,
            role: MessageRole.user,
          ))!;
          await (db.update(db.messages)
                ..where((row) => row.id.equals(message.id)))
              .write(MessagesCompanion(createdAt: Value(createdAt)));
          return (await repo.getMessage(message.id))!;
        }

        final base = DateTime.utc(2026, 9, 8, 12);
        final oldest = await createAt(
          'Oldest at first read',
          base.add(const Duration(seconds: 100)),
        );
        await createAt('Middle', base.add(const Duration(seconds: 200)));
        await createAt('Newest', base.add(const Duration(seconds: 300)));

        final newestPage = await repo.getMessagesPaginated(
          testConversation.id,
          limit: 2,
        );
        final lateOld = await createAt(
          'Arrived late but is old',
          base.add(const Duration(seconds: 50)),
        );
        final olderPage = await repo.getMessagesPaginated(
          testConversation.id,
          limit: 2,
          before: MessagePageCursor.fromMessage(newestPage.first),
        );

        expect(olderPage.map((message) => message.id), [lateOld.id, oldest.id]);
      });

      test('getMessageCount returns correct count', () async {
        expect(await repo.getMessageCount(testConversation.id), 0);

        await repo.createMessage(
          conversationId: testConversation.id,
          content: 'One',
          role: MessageRole.user,
        );
        await repo.createMessage(
          conversationId: testConversation.id,
          content: 'Two',
          role: MessageRole.assistant,
        );

        expect(await repo.getMessageCount(testConversation.id), 2);
      });
    });

    group('cost tracking', () {
      test('getConversationCost does not re-add search breakdowns', () async {
        final msg1 = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'msg1',
          role: MessageRole.assistant,
        ))!;
        await repo.updateCost(msg1.id, 0.001);
        await repo.updateWebSearchInfo(
          msg1.id,
          webSearchUsed: true,
          searchCost: 0.0005,
        );

        final msg2 = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'msg2',
          role: MessageRole.assistant,
        ))!;
        await repo.updateCost(msg2.id, 0.002);

        final total = await repo.getConversationCost(testConversation.id);
        expect(total, closeTo(0.003, 0.0001));
      });

      test('getCostInDateRange does not re-add search breakdowns', () async {
        final msg = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'msg',
          role: MessageRole.assistant,
        ))!;
        await repo.updateCost(msg.id, 0.006);
        await repo.updateWebSearchInfo(
          msg.id,
          webSearchUsed: true,
          searchCost: 0.005,
        );

        final now = DateTime.now();
        final total = await repo.getCostInDateRange(
          now.subtract(const Duration(hours: 1)),
          now.add(const Duration(hours: 1)),
        );
        expect(total, closeTo(0.006, 0.0001));
      });

      test('getConversationCost returns 0 for no messages', () async {
        final cost = await repo.getConversationCost(testConversation.id);
        expect(cost, 0.0);
      });
    });

    group('delete', () {
      test(
        'message deletion keeps an alias-form workspace attachment',
        () async {
          final temp = await Directory.systemTemp.createTemp(
            'attachment-alias-',
          );
          addTearDown(() => temp.delete(recursive: true));
          final real = await Directory('${temp.path}/real').create();
          final alias = await Link('${temp.path}/alias').create(real.path);
          final workspace = await Directory(
            '${real.path}/workspace_v2/guest',
          ).create(recursive: true);
          final blob = await File(
            '${workspace.path}/revision.blob',
          ).writeAsString('retained revision');
          final message = (await repo.createMessage(
            conversationId: testConversation.id,
            content: 'Attachment',
            role: MessageRole.user,
          ))!;
          await db
              .into(db.attachments)
              .insert(
                AttachmentsCompanion.insert(
                  messageId: message.id,
                  filePath: '${alias.path}/workspace_v2/guest/revision.blob',
                  fileName: 'revision.txt',
                  type: AttachmentType.document,
                  fileSize: await blob.length(),
                ),
              );
          final deleting = MessageRepositoryImpl(
            db,
            null,
            () async => WorkspaceStoragePaths(workspace),
          );
          await deleting.deleteMessage(message.id);
          expect(await blob.exists(), isTrue);
          expect(await blob.readAsString(), 'retained revision');
          expect(await db.select(db.attachments).get(), isEmpty);
        },
      );

      test(
        'message deletion keeps a workspace-owned attachment blob',
        () async {
          final root = await Directory(
            'build/test_workspace_message_delete',
          ).create(recursive: true);
          addTearDown(() async {
            if (await root.exists()) await root.delete(recursive: true);
          });
          final file = File('${root.path}/attachment.blob');
          await file.writeAsString('owned by workspace');
          final message = (await repo.createMessage(
            conversationId: testConversation.id,
            content: 'Attachment',
            role: MessageRole.user,
          ))!;
          await db
              .into(db.attachments)
              .insert(
                AttachmentsCompanion.insert(
                  messageId: message.id,
                  filePath: file.absolute.path,
                  fileName: 'attachment.txt',
                  type: AttachmentType.document,
                  fileSize: await file.length(),
                ),
              );
          final deleting = MessageRepositoryImpl(
            db,
            null,
            () async => WorkspaceStoragePaths(root),
          );

          await deleting.deleteMessage(message.id);

          expect(await file.exists(), isTrue);
          expect(await db.select(db.attachments).get(), isEmpty);
        },
      );

      test('resend keeps a workspace-owned suffix attachment blob', () async {
        final root = await Directory(
          'build/test_workspace_message_resend',
        ).create(recursive: true);
        addTearDown(() async {
          if (await root.exists()) await root.delete(recursive: true);
        });
        final file = File('${root.path}/attachment.blob');
        await file.writeAsString('owned by workspace');
        final target = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'Original',
          role: MessageRole.user,
        ))!;
        final later = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'Later',
          role: MessageRole.user,
        ))!;
        await db
            .into(db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: later.id,
                filePath: file.absolute.path,
                fileName: 'attachment.txt',
                type: AttachmentType.document,
                fileSize: await file.length(),
              ),
            );
        final placeholder = (await repo.createMessage(
          conversationId: testConversation.id,
          content: '',
          role: MessageRole.assistant,
          status: MessageStatus.streaming,
        ))!;
        final deleting = MessageRepositoryImpl(
          db,
          null,
          () async => WorkspaceStoragePaths(root),
        );

        expect(
          await deleting.commitUserMessageResend(
            conversationId: testConversation.id,
            userMessageId: target.id,
            assistantMessageId: placeholder.id,
          ),
          isTrue,
        );

        expect(await file.exists(), isTrue);
        expect(await db.select(db.attachments).get(), isEmpty);
      });

      test('deleteMessage removes message', () async {
        final msg = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'To delete',
          role: MessageRole.user,
        ))!;

        await repo.deleteMessage(msg.id);

        // getMessage still returns it (doesn't filter isDeleted)
        // but getMessages filters it out
        final messages = await repo.getMessages(testConversation.id);
        expect(messages.where((m) => m.id == msg.id), isEmpty);
      });

      test('synced message deletion queues a tombstone', () async {
        final queueManager = SyncQueueManager(db);
        final syncRepo = MessageRepositoryImpl(db, queueManager);
        final conversation = await insertTestConversation(
          db,
          syncId: 'conv-delete',
        );
        final message = await insertTestMessage(
          db,
          conversationId: conversation.id,
          syncId: 'msg-delete',
        );

        await syncRepo.deleteMessage(message.id);

        final deleted = await syncRepo.getMessage(message.id);
        expect(deleted, isNotNull);
        expect(deleted!.isDeleted, isTrue);
        expect(deleted.pendingSync, isTrue);
        final queue = await db.select(db.syncQueue).get();
        expect(queue, hasLength(1));
        expect(queue.single.entityType, 'message');
        expect(queue.single.entityId, message.id);
        expect(queue.single.syncId, 'msg-delete');
        expect(queue.single.operation, SyncOperation.delete);
      });

      test(
        'synced message deletion removes attachment bytes after commit',
        () async {
          final queueManager = SyncQueueManager(db);
          final syncRepo = MessageRepositoryImpl(db, queueManager);
          final message = await insertTestMessage(
            db,
            conversationId: testConversation.id,
            syncId: 'msg-delete-with-attachment',
          );
          final tempDir = await Directory.systemTemp.createTemp(
            'message_repository_delete_',
          );
          addTearDown(() => tempDir.delete(recursive: true));
          final attachmentFile = File('${tempDir.path}/attachment.bin');
          final thumbnailFile = File('${tempDir.path}/attachment.thumb');
          await attachmentFile.writeAsBytes([1, 2, 3]);
          await thumbnailFile.writeAsBytes([4]);
          await db
              .into(db.attachments)
              .insert(
                AttachmentsCompanion.insert(
                  messageId: message.id,
                  filePath: attachmentFile.path,
                  fileName: 'attachment.bin',
                  type: AttachmentType.document,
                  fileSize: 3,
                  thumbnailPath: Value(thumbnailFile.path),
                ),
              );

          await syncRepo.deleteMessage(message.id);

          expect(await attachmentFile.exists(), isFalse);
          expect(await thumbnailFile.exists(), isFalse);
          expect(await db.select(db.attachments).get(), isEmpty);
          expect((await syncRepo.getMessage(message.id))!.isDeleted, isTrue);
        },
      );

      test(
        'synced delete preserves an attempted unknown server base',
        () async {
          final queueManager = SyncQueueManager(db);
          final syncRepo = MessageRepositoryImpl(db, queueManager);
          final conversation = await insertTestConversation(
            db,
            syncId: 'conv-legacy-delete',
          );
          final message = await insertTestMessage(
            db,
            conversationId: conversation.id,
            syncId: 'msg-legacy-delete',
          );
          final originalQueue = await insertTestSyncQueueItem(
            db,
            entityType: 'message',
            entityId: message.id,
            syncId: message.syncId,
            operation: SyncOperation.update,
            hasAttemptedWrite: true,
          );

          await syncRepo.deleteMessage(message.id);

          final queued = (await db.select(db.syncQueue).get()).single;
          expect(queued.id, originalQueue.id);
          expect(queued.operation, SyncOperation.delete);
          expect(queued.baseRevision, isNull);
          expect(queued.hasAttemptedWrite, isTrue);
        },
      );
      test('deleteAllMessages clears conversation', () async {
        await repo.createMessage(
          conversationId: testConversation.id,
          content: 'One',
          role: MessageRole.user,
        );
        await repo.createMessage(
          conversationId: testConversation.id,
          content: 'Two',
          role: MessageRole.assistant,
        );

        await repo.deleteAllMessages(testConversation.id);

        final messages = await repo.getMessages(testConversation.id);
        expect(messages, isEmpty);
      });
    });

    group('watch stream', () {
      test('watchMessages emits current state', () async {
        await repo.createMessage(
          conversationId: testConversation.id,
          content: 'Existing',
          role: MessageRole.user,
        );

        final first = await repo.watchMessages(testConversation.id).first;
        expect(first, hasLength(1));
        expect(first[0].content, 'Existing');
      });
    });

    group('search', () {
      test('Hermes search hides poisoned tool-role messages', () async {
        final hermes = await insertTestConversation(db, title: 'Hermes');
        await (db.update(
          db.conversations,
        )..where((row) => row.id.equals(hermes.id))).write(
          const ConversationsCompanion(
            kind: Value(ConversationKind.hermesRelay),
          ),
        );
        final hidden = await repo.createMessage(
          conversationId: hermes.id,
          content: 'hermes poison needle',
          role: MessageRole.tool,
        );
        final visible = await repo.createMessage(
          conversationId: hermes.id,
          content: 'hermes visible needle',
          role: MessageRole.assistant,
        );

        final results = await repo.searchMessages('needle');

        expect(
          results.map((result) => result.message.id),
          contains(visible!.id),
        );
        expect(
          results.map((result) => result.message.id),
          isNot(contains(hidden!.id)),
        );
      });

      test('returns highlighted metadata for FTS token matches', () async {
        final message = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'Alpha Caf\u00e9 bridge beta',
          role: MessageRole.user,
        ))!;

        final results = await repo.searchMessages('cafe');

        expect(results, hasLength(1));
        expect(results.single.message.id, message.id);
        expect(results.single.snippet, isNotNull);
        expect(results.single.snippet!.text, contains('Caf\u00e9'));
        expect(results.single.snippet!.ranges, isNotEmpty);

        final primary = results.single.primaryMatchRange;
        expect(primary, isNotNull);
        expect(
          message.content.substring(primary!.start, primary.end),
          equals('Caf\u00e9'),
        );

        final target = results.single.toNavigationTarget('cafe');
        expect(target.conversationId, testConversation.id);
        expect(target.messageId, message.id);
        expect(target.contentRange!.start, primary.start);
        expect(target.contentRange!.end, primary.end);
      });

      test('matches multi-word queries across punctuation', () async {
        final message = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'Alpha chat-GPT bridge beta',
          role: MessageRole.user,
        ))!;

        final results = await repo.searchMessages('chat gpt');

        expect(results, hasLength(1));
        expect(results.single.message.id, message.id);
        expect(results.single.snippet!.text, contains('chat-GPT'));
        expect(results.single.snippet!.ranges, hasLength(2));
      });

      test(
        'treats LIKE wildcard characters literally in fallback-style query',
        () async {
          final localVisible = await repo.createMessage(
            conversationId: testConversation.id,
            content: 'Contains a percent % marker',
            role: MessageRole.user,
          );
          await repo.createMessage(
            conversationId: testConversation.id,
            content: 'Plain message without the marker',
            role: MessageRole.user,
          );
          final hermes = await insertTestConversation(db, title: 'Hermes');
          await (db.update(
            db.conversations,
          )..where((row) => row.id.equals(hermes.id))).write(
            const ConversationsCompanion(
              kind: Value(ConversationKind.hermesRelay),
            ),
          );
          final hermesHidden = await repo.createMessage(
            conversationId: hermes.id,
            content: 'Hermes hidden % marker',
            role: MessageRole.tool,
          );
          final hermesVisible = await repo.createMessage(
            conversationId: hermes.id,
            content: 'Hermes visible % marker',
            role: MessageRole.assistant,
          );

          final results = await repo.searchMessages('%');
          final ids = results.map((result) => result.message.id);

          expect(ids, contains(localVisible!.id));
          expect(ids, contains(hermesVisible!.id));
          expect(ids, isNot(contains(hermesHidden!.id)));
          expect(results, hasLength(2));
        },
      );

      test('combines whole-word hits with partial-word matches', () async {
        final wholeWord = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'let us meet',
          role: MessageRole.user,
        ))!;
        final partialWord = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'the meeting moved',
          role: MessageRole.assistant,
        ))!;

        final results = await repo.searchMessages('meet');
        final ids = results.map((result) => result.message.id).toList();

        expect(ids, unorderedEquals([wholeWord.id, partialWord.id]));
        final partial = results.singleWhere(
          (result) => result.message.id == partialWord.id,
        );
        final range = partial.primaryMatchRange!;
        expect(partialWord.content.substring(range.start, range.end), 'meet');
      });

      test('a message found by both searches appears once', () async {
        final message = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'meet the team',
          role: MessageRole.user,
        ))!;

        final results = await repo.searchMessages('meet');

        expect(results, hasLength(1));
        expect(results.single.message.id, message.id);
      });

      test('matches a lower-case partial Cyrillic word', () async {
        final message = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'Привет, как дела',
          role: MessageRole.user,
        ))!;

        final results = await repo.searchMessages('прив');

        expect(results, hasLength(1));
        expect(results.single.message.id, message.id);
        final range = results.single.primaryMatchRange!;
        expect(message.content.substring(range.start, range.end), 'Прив');
      });

      test('keeps the newest 50 combined results', () async {
        final base = DateTime(2026, 1, 1, 12);
        final ids = <int>[];
        for (var i = 0; i < 51; i++) {
          ids.add(
            await db
                .into(db.messages)
                .insert(
                  MessagesCompanion.insert(
                    conversationId: testConversation.id,
                    content: i.isEven ? 'meet $i' : 'meeting $i',
                    role: MessageRole.user,
                    status: MessageStatus.sent,
                    createdAt: Value(base.add(Duration(minutes: i))),
                  ),
                ),
          );
        }

        final results = await repo.searchMessages('meet');

        expect(
          results.map((result) => result.message.id).toList(),
          ids.reversed.take(50).toList(),
        );
      });
    });

    group('citations', () {
      test('addCitation and getCitations roundtrip', () async {
        final msg = (await repo.createMessage(
          conversationId: testConversation.id,
          content: 'Web search result',
          role: MessageRole.assistant,
        ))!;

        await repo.addCitation(
          messageId: msg.id,
          url: 'https://example.com',
          title: 'Example',
          snippet: 'A snippet',
          citationIndex: 1,
        );

        final citations = await repo.getCitations(msg.id);
        expect(citations, hasLength(1));
        expect(citations[0].url, 'https://example.com');
        expect(citations[0].title, 'Example');
        expect(citations[0].citationIndex, 1);
      });
    });

    group('tool messages', () {
      test('createToolResultMessage sets role and toolCallId', () async {
        final msg = (await repo.createToolResultMessage(
          conversationId: testConversation.id,
          content: '{"result": "success"}',
          toolCallId: 'call_abc123',
        ))!;

        expect(msg.role, MessageRole.tool);
        expect(msg.toolCallId, 'call_abc123');
        expect(msg.content, '{"result": "success"}');
      });

      test('tool result is queued with its parent conversation', () async {
        final queueManager = SyncQueueManager(db);
        final syncRepo = MessageRepositoryImpl(db, queueManager);
        final conversation = await insertTestConversation(
          db,
          syncId: 'conv-tool-result',
        );

        final message = await syncRepo.createToolResultMessage(
          conversationId: conversation.id,
          content: '{"result": "synced"}',
          toolCallId: 'call-sync',
        );

        expect(message, isNotNull);
        expect(message!.pendingSync, isTrue);
        final queue = await db.select(db.syncQueue).get();
        expect(
          queue.any(
            (row) =>
                row.entityType == 'message' &&
                row.entityId == message.id &&
                row.operation == SyncOperation.create,
          ),
          isTrue,
        );
        expect(
          queue.any(
            (row) =>
                row.entityType == 'conversation' &&
                row.entityId == conversation.id &&
                row.operation == SyncOperation.update,
          ),
          isTrue,
        );
      });
    });
  });
}
