// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../../helpers/test_database.dart';

void main() {
  late Directory app;
  late PathProviderPlatform previousPaths;
  setUpAll(() async {
    app = await Directory('build').createTemp('deletion-completion-');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(app.absolute.path);
  });
  tearDownAll(() async {
    PathProviderPlatform.instance = previousPaths;
    await app.delete(recursive: true);
  });
  for (final winnerDeleted in [true, false]) {
    test(
      'conversation delete compare-and-set (winnerDeleted=$winnerDeleted)',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final chat = await db
            .into(db.conversations)
            .insert(ConversationsCompanion.insert(title: 'delete race'));
        await db.customStatement(
          "UPDATE conversations SET sync_id = 'remote-id', local_revision = 1 WHERE id = $chat",
        );
        // Model the decision after a zero-row UPDATE inside the transaction.
        // SQLite normally serializes writers; the trigger controls that result.
        await db.customStatement("""
        CREATE TRIGGER replace_conversation_delete
        BEFORE UPDATE OF is_deleted ON conversations
        WHEN NEW.id = $chat AND NEW.local_revision = 2
        BEGIN
          UPDATE conversations
          SET is_deleted = ${winnerDeleted ? 1 : 0}, local_revision = 3
          WHERE id = OLD.id;
          SELECT RAISE(IGNORE);
        END
      """);
        final repo = ConversationRepositoryImpl(db, SyncQueueManager(db));
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);

        if (winnerDeleted) {
          await repo.deleteConversation(chat);
          await repo.fileCleanupSettled;
          expect((await repo.getConversation(chat))?.isDeleted, isTrue);
          expect((await repo.getConversation(chat))?.localRevision, 3);
          expect(await repo.getAllConversations(), isEmpty);
        } else {
          await expectLater(
            repo.deleteConversation(chat),
            throwsA(
              isA<LoggableError>().having(
                (error) => error.errorCode,
                'errorCode',
                'conversation_delete_revision_conflict',
              ),
            ),
          );
          expect((await repo.getConversation(chat))?.isDeleted, isFalse);
          expect((await repo.getConversation(chat))?.localRevision, 1);
          expect(
            lines,
            contains(
              predicate<String>(
                (line) =>
                    line.contains('event=chat.conversation_delete.failed') &&
                    line.contains(
                      'errorCode=conversation_delete_revision_conflict',
                    ) &&
                    line.contains('expectedRevision=1') &&
                    line.contains('actualRevision=3'),
              ),
            ),
          );
        }
        expect(await db.select(db.syncQueue).get(), isEmpty);
      },
    );
  }

  for (final sync in [false, true]) {
    for (final bulk in [false, true]) {
      test('SQL deletion completes before workspace cleanup '
          '(sync=$sync, bulk=$bulk)', () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final chat = await db
            .into(db.conversations)
            .insert(ConversationsCompanion.insert(title: 'delete'));
        await db
            .into(db.runtimeV2FileCleanupIntents)
            .insert(
              RuntimeV2FileCleanupIntentsCompanion.insert(
                fileUuid: '11111111-1111-4111-8111-111111111111',
              ),
            );
        final entered = Completer<void>();
        final release = Completer<WorkspaceStoragePaths>();
        final repo = ConversationRepositoryImpl(
          db,
          sync ? SyncQueueManager(db) : null,
          null,
          () {
            entered.complete();
            return release.future;
          },
        );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var completed = false;
        final deleting =
            (bulk
                    ? repo.deleteAllConversations()
                    : repo.deleteConversation(chat))
                .then((_) => completed = true);
        await entered.future;
        try {
          await Future<void>.delayed(Duration.zero);
          expect(await db.select(db.conversations).get(), isEmpty);
          expect(
            completed,
            isTrue,
            reason: 'committed deletion must not await native reclamation',
          );
        } finally {
          release.completeError(const FileSystemException('private-canary'));
          await deleting;
          await repo.fileCleanupSettled;
          expect(
            await db.select(db.runtimeV2FileCleanupIntents).get(),
            hasLength(1),
          );
          await db.close();
        }
        expect(
          lines.join(),
          contains('event=sync.local_orphan_cleanup.degraded'),
        );
        expect(lines.join(), contains('errorRuntimeType=FileSystemException'));
        expect(lines.join(), contains('errorCode=async_read_failed'));
        expect(lines.join(), isNot(contains('private-canary')));
      });
    }
  }

  for (final bulk in [false, true]) {
    test('SQL deletion does not wait for attachment unlink; close joins it '
        '(bulk=$bulk)', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final file = File('${app.absolute.path}/attachments/file.bin');
      await file.parent.create(recursive: true);
      await file.writeAsBytes([1]);
      final chat = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'delete'));
      final message = await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: chat,
              content: '',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
            ),
          );
      await db
          .into(db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message,
              filePath: file.path,
              fileName: 'file.bin',
              type: AttachmentType.document,
              fileSize: 1,
            ),
          );
      final repo = ConversationRepositoryImpl(db);
      final entered = Completer<void>();
      final release = Completer<void>();
      final native = Zone.current;
      await IOOverrides.runZoned(
        () async {
          var deleted = false;
          var closed = false;
          final deleting =
              (bulk
                      ? repo.deleteAllConversations()
                      : repo.deleteConversation(chat))
                  .then((_) => deleted = true);
          await entered.future;
          final settling = repo.fileCleanupSettled;
          Future<void>? closing;
          try {
            await Future<void>.delayed(Duration.zero);
            expect(deleted, isTrue);
            expect(await file.exists(), isTrue);
            closing = db.close().then((_) => closed = true);
            await Future<void>.delayed(Duration.zero);
            expect(
              closed,
              isFalse,
              reason: 'native retirement must retain its database lifetime',
            );
          } finally {
            release.complete();
            await deleting;
            await settling;
            await closing;
          }
          expect(await file.exists(), isFalse);
        },
        fseGetType: (path, followLinks) => native.run(
          () => FileSystemEntity.type(path, followLinks: followLinks),
        ),
        createFile: (path) => path == file.path
            ? _HeldFile(file, entered, release)
            : native.run(() => File(path)),
      );
    });
  }
}

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _HeldFile extends Fake implements File {
  _HeldFile(this.file, this.entered, this.release);
  final File file;
  final Completer<void> entered;
  final Completer<void> release;

  @override
  Future<File> delete({bool recursive = false}) async {
    entered.complete();
    await release.future;
    await file.delete(recursive: recursive);
    return file;
  }
}
