// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value, BooleanExpressionOperators;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/core/database/cascade_delete.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/sync/sync_generation_reconciliation.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late Directory app;
  late WorkspaceStoragePaths storage;
  late int chat;

  setUp(() async {
    db = createTestDatabase();
    await Directory('build').create();
    app = await Directory('build').createTemp('conversation-reclamation-');
    storage = WorkspaceStoragePaths(Directory(p.join(app.path, 'workspace')));
    chat = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'chat'));
  });
  tearDown(() async {
    await db.close();
    await app.delete(recursive: true);
  });

  String uuid(int index) =>
      '${index.toRadixString(16).padLeft(8, '0')}-1111-4111-8111-111111111111';

  Future<int> seed(int index, {String scope = 'chat', String? alias}) async {
    final id = uuid(index);
    final locators = <String>[];
    for (var revision = 1; revision <= 3; revision++) {
      final blob = File(storage.pathFor(id, revision));
      await blob.parent.create(recursive: true);
      await blob.writeAsBytes(List.filled(64 * 1024, revision));
      locators.add(p.relative(blob.path, from: storage.root.path));
    }
    final row = await db
        .into(db.workspaceFiles)
        .insert(
          WorkspaceFilesCompanion.insert(
            fileUuid: id,
            scope: scope,
            conversationId: Value(scope == 'chat' ? chat : null),
            path: 'file-$index.bin',
            name: 'file-$index.bin',
            kind: 'binary',
            sizeBytes: 65536,
            storagePath: alias ?? locators.last,
            currentRevision: const Value(3),
            origin: 'agent',
          ),
        );
    for (var revision = 1; revision <= 3; revision++) {
      await db
          .into(db.workspaceFileRevisions)
          .insert(
            WorkspaceFileRevisionsCompanion.insert(
              fileId: row,
              revisionNumber: revision,
              storagePath: locators[revision - 1],
              sizeBytes: 65536,
              actor: 'agent',
            ),
          );
    }
    return row;
  }

  Future<void> cleanup() => deleteRetiredWorkspaceCleanupIntents(
    db,
    storage: storage,
    requireCurrent: () {},
  );

  test(
    'an in-flight new publication cannot outlive soft chat deletion',
    () async {
      final held = _HeldPublication(storage.root);
      final store = DriftWorkspaceFileStore(
        db,
        held,
        legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
      );
      await (db.update(db.conversations)..where((t) => t.id.equals(chat)))
          .write(const ConversationsCompanion(syncId: Value('synced-chat')));
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final writing = store.writeText(
        WorkspaceScopeBinding(conversationId: chat),
        WorkspacePath.parse('/chat/new.txt'),
        'private-canary',
        actor: WorkspaceActor.agent,
      );
      final outcome = expectLater(writing, throwsA(isA<WorkspaceException>()));
      await held.entered.future;
      await ConversationRepositoryImpl(
        db,
        SyncQueueManager(db),
      ).deleteConversation(chat);
      held.release.complete();
      await outcome;
      expect(await db.select(db.workspaceFiles).get(), isEmpty);
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
      expect(
        await storage.root
            .list(recursive: true)
            .where((e) => e is File)
            .toList(),
        isEmpty,
      );
      expect(
        lines.join('\n'),
        allOf(
          contains('event=agent.workspace_file_mutation.degraded'),
          contains('errorCode=workspace_mount_unavailable'),
          contains('errorRuntimeType=ApplicationError'),
          isNot(contains('private-canary')),
        ),
      );
      final locks = Directory('${storage.root.path}.publication-locks');
      if (await locks.exists()) await locks.delete(recursive: true);
    },
  );

  test(
    'native failure keeps committed debt, logs, and succeeds on retry',
    () async {
      await seed(1);
      await ConversationRepositoryImpl(db).deleteConversation(chat);
      // Explicit debt makes the regression exercise today's consumer as well.
      await db.customStatement(
        'INSERT OR IGNORE INTO runtime_v2_file_cleanup_intents (file_uuid) VALUES (?)',
        [uuid(1)],
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final native = Zone.current;
      final absolute = storage.pathFor(uuid(1), 1);
      await expectLater(
        IOOverrides.runZoned(
          cleanup,
          fseGetType: (path, followLinks) => native.run(
            () => FileSystemEntity.type(path, followLinks: followLinks),
          ),
          createFile: (path) => p.equals(path, absolute)
              ? _RefusingFile(path)
              : native.run(() => File(path)),
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(await db.select(db.conversations).get(), isEmpty);
      expect(
        await db.select(db.runtimeV2FileCleanupIntents).get(),
        hasLength(1),
      );
      expect(await File(absolute).exists(), isTrue);
      expect(
        lines.join('\n'),
        allOf(
          contains('event=sync.local_orphan_cleanup.degraded'),
          contains('errorRuntimeType=FileSystemException'),
          contains('errorCode=async_read_failed'),
          isNot(contains('private-canary')),
        ),
      );
      await cleanup();
      expect(await File(absolute).exists(), isFalse);
      expect(await db.select(db.runtimeV2FileCleanupIntents).get(), isEmpty);
    },
  );

  test(
    'publication stages protect a retired directory until settlement',
    () async {
      await seed(1);
      await db.deleteConversationChildrenCascade(chat);
      await db.customStatement(
        'INSERT OR IGNORE INTO runtime_v2_file_cleanup_intents (file_uuid) VALUES (?)',
        [uuid(1)],
      );
      await db
          .into(db.workspacePublicationStages)
          .insert(
            WorkspacePublicationStagesCompanion.insert(
              stageUuid: uuid(99),
              partitionKey: 'guest',
              capturedGeneration: 0,
              storageKind: 'workspace',
              rootId: 'guest',
              fileUuid: uuid(1),
              locator: '${uuid(1)}/pulled-${uuid(99)}.blob',
              temporaryLocator: '${uuid(1)}/pulled-${uuid(99)}.blob.tmp',
              phase: 'written',
            ),
          );
      await cleanup();
      expect(await File(storage.pathFor(uuid(1), 1)).exists(), isTrue);
      expect(
        await db.select(db.runtimeV2FileCleanupIntents).get(),
        hasLength(1),
      );
      await db.delete(db.workspacePublicationStages).go();
      await cleanup();
      expect(await File(storage.pathFor(uuid(1), 1)).exists(), isFalse);
    },
  );

  test(
    'cleanup rejects foreign accounts and retired graph generations',
    () async {
      await seed(1);
      await db.deleteConversationChildrenCascade(chat);
      await db.customStatement(
        'INSERT OR IGNORE INTO runtime_v2_file_cleanup_intents (file_uuid) VALUES (?)',
        [uuid(1)],
      );
      final foreign = WorkspaceStoragePaths(
        storage.root,
        identity: LocalDataIdentity.authenticated('another-account'),
      );
      await expectLater(
        deleteRetiredWorkspaceCleanupIntents(
          db,
          storage: foreign,
          requireCurrent: () {},
        ),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      final admission = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
      final captured = WorkspaceStoragePaths(
        storage.root,
        identity: db.localDataIdentity,
        admission: admission,
      );
      await admission.closeAndWait();
      admission.open(db.localDataIdentity);
      await expectLater(
        deleteRetiredWorkspaceCleanupIntents(
          db,
          storage: captured,
          requireCurrent: () {},
        ),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      expect(await File(storage.pathFor(uuid(1), 1)).exists(), isTrue);
    },
  );

  test(
    '100 revised chat files survive rollback and are reclaimed after commit',
    () async {
      for (var i = 1; i <= 100; i++) {
        await seed(i);
      }
      await seed(101, scope: 'home');
      await expectLater(
        db.transaction(() async {
          await db.deleteConversationChildrenCascade(chat);
          expect(
            await db.select(db.runtimeV2FileCleanupIntents).get(),
            hasLength(100),
          );
          expect(await File(storage.pathFor(uuid(1), 1)).exists(), isTrue);
          throw StateError('rollback');
        }),
        throwsStateError,
      );
      expect(await db.select(db.workspaceFiles).get(), hasLength(101));
      expect(await db.select(db.runtimeV2FileCleanupIntents).get(), isEmpty);

      await ConversationRepositoryImpl(db).deleteConversation(chat);
      expect(
        await db.select(db.runtimeV2FileCleanupIntents).get(),
        hasLength(100),
      );
      await cleanup();
      for (var i = 1; i <= 100; i++) {
        expect(
          await Directory(p.dirname(storage.pathFor(uuid(i), 1))).exists(),
          isFalse,
        );
      }
      expect(await File(storage.pathFor(uuid(101), 1)).exists(), isTrue);
      expect(await db.select(db.runtimeV2FileCleanupIntents).get(), isEmpty);
    },
  );

  test('soft conversation deletion also retires chat inventory', () async {
    await seed(1);
    await (db.update(db.conversations)..where((t) => t.id.equals(chat))).write(
      const ConversationsCompanion(syncId: Value('synced-chat')),
    );
    await ConversationRepositoryImpl(
      db,
      SyncQueueManager(db),
    ).deleteConversation(chat);
    expect(await db.select(db.workspaceFiles).get(), isEmpty);
    expect(await db.select(db.runtimeV2FileCleanupIntents).get(), hasLength(1));
    await cleanup();
    expect(await File(storage.pathFor(uuid(1), 1)).exists(), isFalse);
  });

  test(
    'retained Home history aliases keep the retired UUID debt and bytes',
    () async {
      await seed(1);
      final retained = await seed(2, scope: 'home');
      await (db.update(db.workspaceFileRevisions)..where(
            (t) => t.fileId.equals(retained) & t.revisionNumber.equals(1),
          ))
          .write(
            WorkspaceFileRevisionsCompanion(
              storagePath: Value('${uuid(1)}/1.blob'),
            ),
          );
      await db.deleteConversationChildrenCascade(chat);
      await db.customStatement(
        'INSERT OR IGNORE INTO runtime_v2_file_cleanup_intents (file_uuid) VALUES (?)',
        [uuid(1)],
      );
      await cleanup();
      expect(await File(storage.pathFor(uuid(1), 1)).exists(), isTrue);
      expect(
        await db.select(db.runtimeV2FileCleanupIntents).get(),
        hasLength(1),
      );
      await (db.delete(
        db.workspaceFileRevisions,
      )..where((t) => t.fileId.equals(retained))).go();
      await cleanup();
      expect(await File(storage.pathFor(uuid(1), 1)).exists(), isFalse);
    },
  );

  test(
    'another storage instance with an active lease defers physical cleanup',
    () async {
      await seed(1);
      final other = WorkspaceStoragePaths(storage.root);
      final entered = Completer<void>();
      final release = Completer<void>();
      final reading = other.runAdmitted(() async {
        entered.complete();
        await release.future;
        expect(await File(storage.pathFor(uuid(1), 1)).exists(), isTrue);
      });
      await entered.future;
      await db.deleteConversationChildrenCascade(chat);
      await db.customStatement(
        'INSERT OR IGNORE INTO runtime_v2_file_cleanup_intents (file_uuid) VALUES (?)',
        [uuid(1)],
      );
      try {
        await cleanup();
        expect(await File(storage.pathFor(uuid(1), 1)).exists(), isTrue);
        expect(
          await db.select(db.runtimeV2FileCleanupIntents).get(),
          hasLength(1),
        );
      } finally {
        release.complete();
        await reading;
      }
      await cleanup();
      expect(await File(storage.pathFor(uuid(1), 1)).exists(), isFalse);
    },
  );
}

class _RefusingFile extends Fake implements File {
  _RefusingFile(this.path);
  @override
  final String path;
  @override
  Future<File> delete({bool recursive = false}) async {
    throw const FileSystemException(
      'private-canary',
      null,
      OSError('denied', 13),
    );
  }
}

class _HeldPublication extends WorkspaceStoragePaths {
  _HeldPublication(super.root);
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Future<String> writeUnique(String uuid, Uint8List bytes) async {
    final locator = await super.writeUnique(uuid, bytes);
    entered.complete();
    await release.future;
    return locator;
  }
}
