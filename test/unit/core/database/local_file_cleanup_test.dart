// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:drift/native.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/conversation_child_cleanup.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/local_file_cleanup.dart';
import 'package:unboundchat/core/database/message_portability.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_database.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _RefusingFile implements File {
  _RefusingFile(this.path);
  @override
  final String path;
  @override
  Future<File> delete({bool recursive = false}) async =>
      throw FileSystemException('private-canary', path);
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Unexpected file method');
}

void main() {
  late Directory app;
  late Directory attachments;
  late AppDatabase db;
  late int chat;
  late int message;
  late File file;
  late PathProviderPlatform previousPaths;

  setUpAll(() async {
    app = await Directory('build').createTemp('cleanup-ledger-');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(app.absolute.path);
    attachments = Directory(p.join(app.absolute.path, 'attachments'));
    await attachments.create();
  });
  tearDownAll(() async {
    PathProviderPlatform.instance = previousPaths;
    await app.delete(recursive: true);
  });
  setUp(() async {
    db = createTestDatabase();
    chat = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'chat'));
    message = await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: chat,
            content: '',
            role: MessageRole.assistant,
            status: MessageStatus.sent,
          ),
        );
    file = File(p.join(attachments.path, 'private-canary.bin'));
    await file.writeAsBytes([1, 2, 3]);
    await db
        .into(db.attachments)
        .insert(
          AttachmentsCompanion.insert(
            messageId: message,
            filePath: file.path,
            fileName: 'file.bin',
            type: AttachmentType.document,
            fileSize: 3,
          ),
        );
  });
  tearDown(() async {
    await db.close();
    await for (final entry in attachments.list(followLinks: false)) {
      await entry.delete(recursive: true);
    }
  });
  Future<void> reclaim({DateTime? at}) =>
      reclaimLocalFileCleanupIntents(db, now: at == null ? null : () => at);

  test(
    'rollback preserves rows and bytes and rolls back cleanup debt',
    () async {
      await expectLater(
        db.transaction(() async {
          await db.deleteConversationChildrenCascade(chat);
          expect(
            await db.select(db.localFileCleanupIntents).get(),
            hasLength(1),
          );
          await reclaim();
          expect(await file.exists(), isTrue);
          throw StateError('rollback');
        }),
        throwsStateError,
      );
      expect(await db.select(db.localFileCleanupIntents).get(), isEmpty);
      expect(await db.select(db.attachments).get(), hasLength(1));
      await reclaim();
      expect(await file.exists(), isTrue);
    },
  );

  test(
    'nested repository deletion keeps bytes until the outer commit',
    () async {
      await db.transaction(() async {
        await ConversationRepositoryImpl(db).deleteAllConversations();
        expect(await file.exists(), isTrue);
        expect(await db.select(db.localFileCleanupIntents).get(), hasLength(1));
      });
      await reclaim();
      expect(await file.exists(), isFalse);
      expect(await db.select(db.localFileCleanupIntents).get(), isEmpty);
    },
  );

  test(
    'committed history references defer bytes until their last owner retires',
    () async {
      final home = await db
          .into(db.workspaceFiles)
          .insert(
            WorkspaceFilesCompanion.insert(
              fileUuid: '11111111-1111-4111-8111-111111111111',
              scope: 'home',
              path: 'history.bin',
              name: 'history.bin',
              kind: 'binary',
              sizeBytes: 3,
              storagePath: 'retained/current.blob',
              origin: 'agent',
            ),
          );
      await db
          .into(db.workspaceFileRevisions)
          .insert(
            WorkspaceFileRevisionsCompanion.insert(
              fileId: home,
              revisionNumber: 1,
              storagePath: file.path,
              sizeBytes: 3,
              actor: 'agent',
            ),
          );
      await db.deleteConversationChildrenCascade(chat);
      await reclaim();
      expect(await file.exists(), isTrue);
      expect(
        (await db.select(db.localFileCleanupIntents).getSingle()).attemptCount,
        1,
      );
      await db.delete(db.workspaceFileRevisions).go();
      await reclaim(at: DateTime.now().add(const Duration(hours: 1)));
      expect(await file.exists(), isFalse);
      expect(await db.select(db.localFileCleanupIntents).get(), isEmpty);
    },
  );

  test(
    'failed unlink retains debt, logs codes without paths and backs off',
    () async {
      await db.retireMessageAttachments([message]);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final native = Zone.current;
      await IOOverrides.runZoned(
        reclaim,
        fseGetType: (path, followLinks) => native.run(
          () => FileSystemEntity.type(path, followLinks: followLinks),
        ),
        createFile: (path) => p.equals(path, file.path)
            ? _RefusingFile(path)
            : native.run(() => File(path)),
      );
      final debt = await db.select(db.localFileCleanupIntents).getSingle();
      expect(debt.attemptCount, 1);
      expect(debt.nextAttemptAt.isAfter(DateTime.now()), isTrue);
      expect(debt.lastErrorCode, 'async_read_failed');
      expect(
        lines.join('\n'),
        allOf(
          contains('event=sync.local_orphan_cleanup.degraded'),
          contains('errorRuntimeType=FileSystemException'),
          contains('errorCode=async_read_failed'),
          isNot(contains('private-canary')),
          isNot(contains(app.path)),
        ),
      );
      await reclaim();
      expect(await file.exists(), isTrue, reason: 'No immediate retry storm');
      await reclaim(at: DateTime.now().add(const Duration(hours: 1)));
      expect(await file.exists(), isFalse);
      expect(await db.select(db.localFileCleanupIntents).get(), isEmpty);
    },
  );

  test(
    'links, traversal and foreign account debt cannot delete another owner',
    () async {
      await db.delete(db.attachments).go();
      final outside = File(p.join(app.path, 'outside.bin'));
      await outside.writeAsBytes([1]);
      final link = Link(p.join(attachments.path, 'link.bin'));
      await link.create(outside.absolute.path);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      for (final relative in [
        '../outside.bin',
        'link.bin',
        'accounts/foreign/file.bin',
      ]) {
        await db
            .into(db.localFileCleanupIntents)
            .insert(
              LocalFileCleanupIntentsCompanion.insert(
                ownerNamespace: 'guest',
                rootKind: 'attachments',
                relativePath: relative,
              ),
            );
      }
      await db
          .into(db.localFileCleanupIntents)
          .insert(
            LocalFileCleanupIntentsCompanion.insert(
              ownerNamespace: 'foreign',
              rootKind: 'attachments',
              relativePath: p.basename(file.path),
            ),
          );
      await reclaim();
      expect(await outside.exists(), isTrue);
      expect(await file.exists(), isTrue);
      expect(await db.select(db.localFileCleanupIntents).get(), hasLength(4));
      expect(lines.join('\n'), contains('errorRuntimeType=FormatException'));
      expect(lines.join('\n'), contains('errorCode=async_read_failed'));
    },
  );

  test(
    'portable sanitation removes debt without touching source-device bytes',
    () async {
      await db.retireMessageAttachments([message]);
      await db.transaction(() => stripDeviceLocalMessageAuthority(db));
      expect(await db.select(db.localFileCleanupIntents).get(), isEmpty);
      expect(await file.exists(), isTrue);
    },
  );

  test(
    'cleanup processes a bounded page without losing the remaining debt',
    () async {
      for (var i = 0; i < 260; i++) {
        await db
            .into(db.localFileCleanupIntents)
            .insert(
              LocalFileCleanupIntentsCompanion.insert(
                ownerNamespace: 'guest',
                rootKind: 'attachments',
                relativePath: 'already-missing-$i.bin',
              ),
            );
      }
      await reclaim();
      expect(await db.select(db.localFileCleanupIntents).get(), hasLength(4));
      expect(await file.exists(), isTrue);
      await reclaim();
      expect(await db.select(db.localFileCleanupIntents).get(), isEmpty);
    },
  );

  test(
    'authenticated cleanup never inherits Guest or another account paths',
    () async {
      await db.close();
      final identity = LocalDataIdentity.authenticated('cleanup-owner');
      final foreign = LocalDataIdentity.authenticated('foreign-owner');
      db = AppDatabase.forTesting(
        NativeDatabase.memory(),
        localDataIdentity: identity,
      );
      final root = Directory(
        p.join(attachments.path, 'accounts', identity.namespace),
      );
      await root.create(recursive: true);
      final owned = File(p.join(root.path, 'owned.bin'));
      await owned.writeAsBytes([1]);
      for (final owner in [identity.namespace!, foreign.namespace!]) {
        await db
            .into(db.localFileCleanupIntents)
            .insert(
              LocalFileCleanupIntentsCompanion.insert(
                ownerNamespace: owner,
                rootKind: 'attachments',
                relativePath: 'owned.bin',
              ),
            );
      }
      await reclaim();
      expect(await owned.exists(), isFalse);
      expect(await file.exists(), isTrue);
      final debt = await db.select(db.localFileCleanupIntents).getSingle();
      expect(debt.ownerNamespace, foreign.namespace);
      expect(debt.attemptCount, 0);
    },
  );

  test(
    'live database startup retries committed debt after process interruption',
    () async {
      await db.close();
      final live = AppDatabase.unencryptedForTesting();
      await live.customStatement(
        "INSERT INTO local_file_cleanup_intents(owner_namespace,root_kind,relative_path) "
        "VALUES('guest','attachments',?)",
        [p.basename(file.path)],
      );
      await live.close();
      expect(await file.exists(), isTrue);
      final restarted = AppDatabase.unencryptedForTesting();
      expect(
        await restarted.select(restarted.localFileCleanupIntents).get(),
        isEmpty,
      );
      expect(await file.exists(), isFalse);
      await restarted.close();
    },
  );
}
