// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/storage/private_file_store.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/storage/private_files/private_file_envelope.dart';
import 'package:unboundchat/services/storage/private_files/private_file_keys.dart';
import 'package:unboundchat/services/storage/private_files/private_file_manifest.dart';
import 'package:unboundchat/services/storage/private_files/private_file_native_io.dart';
import 'package:unboundchat/services/storage/private_files/private_file_operations.dart';
import 'package:unboundchat/services/storage/private_files/private_file_store_impl.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

const _scope = WorkspaceScopeBinding(projectId: 1, conversationId: 1);
const _key = '1111111111111111111111111111111111111111111111111111111111111111';

final class _Bootstrap extends SecureStorageService {
  String? record;
  @override
  Future<String?> readPrivateFileBootstrap() async => record;
  @override
  Future<void> writePrivateFileBootstrap(String value) async {
    record = value;
  }

  @override
  Future<void> deletePrivateFileBootstrap() async {
    record = null;
  }
}

final class _FaultDatabase extends AppDatabase {
  _FaultDatabase(File file) : super.forTesting(NativeDatabase(file));
  int? failRetirement;
  int retirementInserts = 0;
  Completer<void>? retirementCommit;
  void Function()? afterWorkspaceCommit;
  @override
  Future<void> customStatement(String statement, [List<dynamic>? args]) async {
    await super.customStatement(statement, args);
    if (statement.contains("'referenceRetirement'")) {
      retirementInserts++;
      if (retirementInserts == failRetirement) {
        throw StateError('Synthetic actual SQL receipt failure');
      }
    }
  }

  @override
  Future<T> transaction<T>(
    Future<T> Function() action, {
    bool requireNew = false,
  }) async {
    final before = retirementInserts;
    final result = await super.transaction(action, requireNew: requireNew);
    if (afterWorkspaceCommit case final callback?) {
      final rows = await customSelect(
        "SELECT phase FROM private_file_operations WHERE kind='preparedWorkspacePublication' AND phase='committed'",
      ).get();
      if (rows.isNotEmpty) callback();
    }
    if (retirementInserts > before &&
        retirementCommit != null &&
        !retirementCommit!.isCompleted) {
      retirementCommit!.complete();
    }
    return result;
  }
}

final class _HeldClose extends PrivateFileNativeCalls {
  _HeldClose(super.handle, this.entered, this.release);
  final Completer<void> entered;
  final Completer<void> release;
  @override
  Future<void> close() async {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    await super.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late AppDatabase db;
  late _Bootstrap bootstrap;
  late PrivateFileOperationOwner owner;
  late PrivateFileManifest manifest;
  late ManifestPrivateFileStore engine;
  late WorkspaceStoragePaths paths;
  late DriftWorkspaceFileStore store;
  late LocalDataWorkAdmissionBarrier admission;
  DriftWorkspaceFileStore adapter({PrivateWorkspaceBackend? backend}) =>
      DriftWorkspaceFileStore(
        db,
        paths,
        legacyProjects: LegacyProjectMountBackend(
          ProjectRepository(db, workspaceStorage: () async => paths),
        ),
        privateBackend: backend,
      );
  ManifestPrivateFileStore createEngine({
    PrivateFileNativeIo? native,
    void Function(PrivateFileWriteStep)? step,
  }) => ManifestPrivateFileStore(
    root: Directory('${root.path}/ciphertext'),
    manifest: manifest,
    nativeIo: native,
    onWriteStep: step,
    envelope: PrivateFileEnvelope(
      keys: PrivateFileKeys(readRoot: (_) async => _key),
    ),
  );
  Future<WorkspaceEntry> write(String path, String text) => store.writeText(
    _scope,
    WorkspacePath.parse(path),
    text,
    actor: WorkspaceActor.agent,
  );
  Future<int> count(String table) async =>
      (await db.customSelect('SELECT COUNT(*) n FROM $table').getSingle())
          .read<int>('n');
  setUp(() async {
    root = await Directory.systemTemp.createTemp('workspace-private-backend-');
    await Directory('${root.path}/ciphertext').create();
    db = _FaultDatabase(File('${root.path}/manifest.sqlite'));
    bootstrap = _Bootstrap();
    admission = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
    owner = await PrivateFileOperationOwner.acquire(
      identity: db.localDataIdentity,
      admission: admission,
      exports: LocalDataExportOperationBarrier(),
      lockDirectory: Directory('${root.path}/ciphertext'),
    );
    manifest = PrivateFileManifest(
      database: db,
      bootstrap: bootstrap,
      owner: owner,
    );
    engine = createEngine();
    paths = WorkspaceStoragePaths(
      Directory('${root.path}/physical'),
      identity: db.localDataIdentity,
      admission: admission,
    );
    store = adapter(
      backend: engine.bindWorkspaceBackend(
        database: db,
        secureStorage: bootstrap,
      ),
    );
    await db.customStatement(
      "INSERT INTO projects(id,name) VALUES(1,'Synthetic')",
    );
    await db.customStatement(
      "INSERT INTO conversations(id,title) VALUES(1,'Synthetic')",
    );
    await db.customStatement(
      "INSERT INTO app_data_migrations(migration_key,status) VALUES('workspace_project_files_v1','completed')",
    );
  });
  tearDown(() async {
    await owner.close();
    await db.close();
    await root.delete(recursive: true);
  });

  const eventBytes = 262144;
  for (final mount in WorkspaceMount.values) {
    test(
      'actual ${mount.name} adapter writes authenticated head/history and coalesces queued edit',
      () async {
        final path = '/${mount.name}/nested/λ.txt';
        final first = await write(path, 'synthetic first λ𐐀');
        final second = await write(path, 'synthetic second');
        expect(second.fileUuid, first.fileUuid);
        expect(second.revision, 2);
        final row = await db
            .customSelect(
              'SELECT storage_path,pending_sync,local_revision,sync_disposition,origin FROM workspace_files',
            )
            .getSingle();
        expect(
          PrivateFileLocator.parse(
            row.read<String>('storage_path'),
          ).referenceId,
          isNotEmpty,
        );
        expect(row.read<int>('pending_sync'), 1);
        expect(row.read<int>('local_revision'), 0);
        expect(row.read<String>('sync_disposition'), 'eligible');
        expect(row.read<String>('origin'), 'agent');
        expect(
          utf8.decode(await store.readBytes(_scope, WorkspacePath.parse(path))),
          'synthetic second',
        );
        expect(await count('workspace_file_revisions'), 2);
        expect(await Directory('${root.path}/physical').exists(), isFalse);

        final workspacePath = WorkspacePath.parse(path);
        final atBound = 'a' * eventBytes;
        final acrossBound = '${'b' * (eventBytes - 1)}λ';
        final atBoundBytes = utf8.encode(atBound);
        final acrossBoundBytes = utf8.encode(acrossBound);
        expect(atBoundBytes, hasLength(eventBytes));
        expect(acrossBoundBytes, hasLength(eventBytes + 1));

        final atBoundEntry = await write(path, atBound);
        expect(atBoundEntry.fileUuid, second.fileUuid);
        expect(atBoundEntry.revision, second.revision + 1);
        expect(await store.readBytes(_scope, workspacePath), atBoundBytes);

        final acrossBoundEntry = await write(path, acrossBound);
        expect(acrossBoundEntry.fileUuid, atBoundEntry.fileUuid);
        expect(acrossBoundEntry.revision, atBoundEntry.revision + 1);
        expect(await store.readBytes(_scope, workspacePath), acrossBoundBytes);
        expect(
          await store.readRevision(
            _scope,
            workspacePath,
            atBoundEntry.revision,
          ),
          atBoundBytes,
        );
        expect(
          await store.readRevision(
            _scope,
            workspacePath,
            acrossBoundEntry.revision,
          ),
          acrossBoundBytes,
        );
        expect(await count('workspace_files'), 1);
        expect(await count('workspace_file_revisions'), 4);
      },
    );
  }

  test(
    'bound backend refuses mismatching authoredText across the chunk bound',
    () async {
      const original = 'synthetic original';
      final entry = await write('/home/one.txt', original);
      final headCount = await count('workspace_files');
      final revisionCount = await count('workspace_file_revisions');
      final backend = engine.bindWorkspaceBackend(
        database: db,
        secureStorage: bootstrap,
      );
      final replacement = PrivateWorkspaceWrite(
        scope: PrivateWorkspaceScope.home,
        fileUuid: entry.fileUuid,
        path: entry.path.relative,
        mimeType: 'text/plain',
        kind: PrivateWorkspaceKind.document,
        actor: PrivateWorkspaceActor.agent,
        expectedRevision: entry.revision,
        expectedFileUuid: entry.fileUuid,
      );
      await expectLater(
        () => backend.write(
          replacement,
          Uint8List(PrivateFileEnvelope.chunkBytes + 1),
          database: db,
          authoredText: original,
        ),
        throwsA(
          isA<PrivateFileException>().having(
            (error) => error.errorCode,
            'errorCode',
            AppErrorCode.privateFileAuthenticationFailed,
          ),
        ),
      );
      expect(await count('workspace_files'), headCount);
      expect(await count('workspace_file_revisions'), revisionCount);
      final head = await store.stat(_scope, entry.path);
      expect(head?.fileUuid, entry.fileUuid);
      expect(head?.revision, entry.revision);
      expect(await store.readBytes(_scope, entry.path), utf8.encode(original));
      expect(
        await store.readRevision(_scope, entry.path, entry.revision),
        utf8.encode(original),
      );
    },
  );

  test('bound backend refuses a write above 25 MiB', () async {
    const maximumBytes = 25 * 1024 * 1024;
    final entry = await write('/home/one.txt', 'synthetic original');
    expect(await count('workspace_files'), 1);
    expect(await count('workspace_file_revisions'), 1);
    final backend = engine.bindWorkspaceBackend(
      database: db,
      secureStorage: bootstrap,
    );
    final replacement = PrivateWorkspaceWrite(
      scope: PrivateWorkspaceScope.home,
      fileUuid: entry.fileUuid,
      path: entry.path.relative,
      mimeType: 'text/plain',
      kind: PrivateWorkspaceKind.document,
      actor: PrivateWorkspaceActor.agent,
      expectedRevision: entry.revision,
      expectedFileUuid: entry.fileUuid,
    );
    await expectLater(
      () =>
          backend.write(replacement, Uint8List(maximumBytes + 1), database: db),
      throwsA(
        isA<PrivateFileException>().having(
          (error) => error.errorCode,
          'errorCode',
          AppErrorCode.privateFileReadTooLarge,
        ),
      ),
    );
    expect(await count('workspace_files'), 1);
    expect(await count('workspace_file_revisions'), 1);
  });

  test(
    'delete retains history and exact actor/time while coalescing pending version',
    () async {
      final entry = await write('/home/one.txt', 'synthetic original');
      expect(
        await store.delete(
          _scope,
          entry.path,
          actor: WorkspaceActor.curator,
          expectation: WorkspaceFileExpectation.revision(
            1,
            fileUuid: entry.fileUuid,
          ),
        ),
        isTrue,
      );
      final row = await db
          .customSelect(
            'SELECT is_deleted,deleted_at,deleted_by,updated_at,pending_sync,local_revision,sync_disposition FROM workspace_files',
          )
          .getSingle();
      expect(row.read<int>('is_deleted'), 1);
      expect(row.read<String>('deleted_by'), 'curator');
      expect(row.read<int>('deleted_at'), row.read<int>('updated_at'));
      expect(row.read<int>('pending_sync'), 1);
      expect(row.read<int>('local_revision'), 0);
      expect(row.read<String>('sync_disposition'), 'eligible');
      expect(await count('workspace_file_revisions'), 1);
      await manifest.validateRetiredReferences();
      await expectLater(
        store.readBytes(_scope, entry.path),
        throwsA(isA<WorkspaceException>()),
      );
    },
  );

  test(
    'delete of acknowledged head increments version and later ACK preserves immutable receipt',
    () async {
      final entry = await write('/home/one.txt', 'synthetic original');
      await db.customStatement('UPDATE workspace_files SET pending_sync=0');
      await store.delete(_scope, entry.path, actor: WorkspaceActor.user);
      final row = await db
          .customSelect('SELECT local_revision FROM workspace_files')
          .getSingle();
      expect(row.read<int>('local_revision'), 1);
      await db.customStatement('UPDATE workspace_files SET pending_sync=0');
      await manifest.validateRetiredReferences();
    },
  );

  test(
    'live forget keeps selected current immutable revision and its authenticated bytes',
    () async {
      final first = await write('/home/one.txt', 'old');
      await write('/home/one.txt', 'current');
      expect(await store.forgetOlderRevisions(_scope, first.path), 1);
      expect(await count('workspace_file_revisions'), 1);
      expect(utf8.decode(await store.readBytes(_scope, first.path)), 'current');
      await manifest.validateRetiredReferences();
    },
  );

  test(
    'deleted history retires all aliases without reopening tombstone byte admission',
    () async {
      final first = await write('/home/one.txt', 'old');
      await write('/home/one.txt', 'current');
      await store.delete(_scope, first.path, actor: WorkspaceActor.user);
      expect(await store.forgetOlderRevisions(_scope, first.path), 2);
      expect(await count('workspace_file_revisions'), 0);
      await manifest.validateRetiredReferences();
      final head = await db
          .customSelect(
            'SELECT storage_path,extracted_text FROM workspace_files',
          )
          .getSingle();
      expect(
        PrivateFileLocator.parse(head.read<String>('storage_path')).referenceId,
        isNotEmpty,
      );
      expect(head.readNullable<String>('extracted_text'), isNull);
      await expectLater(
        store.readBytes(_scope, first.path),
        throwsA(isA<WorkspaceException>()),
      );
      expect(await store.forgetOlderRevisions(_scope, first.path), 0);
    },
  );

  test('forget tombstoned old UUID never clears new same-path head', () async {
    final first = await write('/home/one.txt', 'old');
    await store.delete(_scope, first.path, actor: WorkspaceActor.user);
    final next = await write('/home/one.txt', 'new');
    expect(next.fileUuid, isNot(first.fileUuid));
    expect(await store.forgetOlderRevisions(_scope, first.path), 1);
    expect(utf8.decode(await store.readBytes(_scope, first.path)), 'new');
    await manifest.validateRetiredReferences();
  });

  test('folder count mismatch changes no feature/ref/receipt rows', () async {
    await write('/home/folder/a.txt', 'a');
    await write('/home/folder/b.txt', 'b');
    final before = await count('private_file_operations');
    await expectLater(
      store.deleteDescendants(
        _scope,
        WorkspacePath.parse('/home/folder'),
        actor: WorkspaceActor.user,
        expectedCount: 3,
      ),
      throwsA(isA<WorkspaceException>()),
    );
    expect(await count('private_file_operations'), before);
    expect(
      (await db
              .customSelect(
                'SELECT COUNT(*) n FROM workspace_files WHERE is_deleted=0',
              )
              .getSingle())
          .read<int>('n'),
      2,
    );
    await manifest.validateRetiredReferences();
  });

  test(
    'folder tombstones are one actual TX and preserve excluded hidden mounts',
    () async {
      await write('/chat/folder/a.txt', 'a');
      await write('/chat/folder/b.txt', 'b');
      await write('/chat/.images/hidden.txt', 'h');
      expect(
        await store.deleteDescendants(
          _scope,
          WorkspacePath.parse('/chat'),
          actor: WorkspaceActor.backgroundReview,
          expectedCount: 2,
        ),
        2,
      );
      final rows = await db
          .customSelect(
            'SELECT path,is_deleted,deleted_by,local_revision FROM workspace_files ORDER BY path',
          )
          .get();
      expect(rows.first.read<int>('is_deleted'), 0);
      for (final row in rows.skip(1)) {
        expect(row.read<int>('is_deleted'), 1);
        expect(row.read<String>('deleted_by'), 'backgroundReview');
        expect(row.read<int>('local_revision'), 0);
      }
      await manifest.validateRetiredReferences();
    },
  );

  test(
    'second folder receipt failure rolls back earlier head/reference/sync mutations',
    () async {
      await write('/home/folder/a.txt', 'a');
      await write('/home/folder/b.txt', 'b');
      final before = await count('private_file_operations');
      (db as _FaultDatabase).failRetirement = 2;
      await expectLater(
        store.deleteDescendants(
          _scope,
          WorkspacePath.parse('/home/folder'),
          actor: WorkspaceActor.curator,
          expectedCount: 2,
        ),
        throwsA(isA<PrivateFileException>()),
      );
      expect((db as _FaultDatabase).retirementInserts, 2);
      expect(await count('private_file_operations'), before);
      final rows = await db
          .customSelect(
            'SELECT is_deleted,deleted_by,local_revision,pending_sync FROM workspace_files',
          )
          .get();
      for (final row in rows) {
        expect(row.read<int>('is_deleted'), 0);
        expect(row.readNullable<String>('deleted_by'), isNull);
        expect(row.read<int>('local_revision'), 0);
        expect(row.read<int>('pending_sync'), 1);
      }
      expect(
        (await db
                .customSelect(
                  "SELECT COUNT(*) n FROM private_file_references WHERE storage_kind='private'",
                )
                .getSingle())
            .read<int>('n'),
        4,
      );
      expect(
        utf8.decode(
          await store.readBytes(
            _scope,
            WorkspacePath.parse('/home/folder/a.txt'),
          ),
        ),
        'a',
      );
    },
  );

  for (final multiEvent in [false, true]) {
    final suffix = multiEvent ? ' (multi-event payload)' : '';
    final heldContent = multiEvent
        ? 'held'.padRight(eventBytes + 1, 'a')
        : 'held';
    test(
      'original native producer close must settle before adapter feature publication$suffix',
      () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        final held = createEngine(
          native: PrivateFileNativeIo(
            open: (file, mode) async =>
                _HeldClose(await file.open(mode: mode), entered, release),
          ),
        );
        store = adapter(
          backend: held.bindWorkspaceBackend(
            database: db,
            secureStorage: bootstrap,
          ),
        );
        var settled = false;
        final pending = write(
          '/home/one.txt',
          heldContent,
        ).whenComplete(() => settled = true);
        try {
          await entered.future;
          expect(settled, isFalse);
          expect(await count('workspace_files'), 0);
        } finally {
          release.complete();
          await pending;
        }
        expect(settled, isTrue);
        expect(await count('workspace_files'), 1);
      },
    );

    test(
      'held original key read joins guard cancellation without late feature publication$suffix',
      () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        final held = ManifestPrivateFileStore(
          root: Directory('${root.path}/ciphertext'),
          manifest: manifest,
          envelope: PrivateFileEnvelope(
            keys: PrivateFileKeys(
              readRoot: (_) async {
                if (!entered.isCompleted) entered.complete();
                await release.future;
                return _key;
              },
            ),
          ),
        );
        store = adapter(
          backend: held.bindWorkspaceBackend(
            database: db,
            secureStorage: bootstrap,
          ),
        );
        var revoked = false;
        final revokedError = StateError('Synthetic revoked caller');
        var settled = false;
        final pending = store
            .writeTextGuarded(
              _scope,
              WorkspacePath.parse('/home/one.txt'),
              heldContent,
              actor: WorkspaceActor.agent,
              checkCurrent: () {
                if (revoked) throw revokedError;
              },
            )
            .whenComplete(() => settled = true);
        final outcome = expectLater(pending, throwsA(same(revokedError)));
        try {
          await entered.future;
          revoked = true;
          expect(settled, isFalse);
          expect(await count('workspace_files'), 0);
        } finally {
          release.complete();
          await outcome;
        }
        expect(settled, isTrue);
        expect(await count('workspace_files'), 0);
        expect(await count('workspace_file_revisions'), 0);
        expect(bootstrap.record, isNull);
      },
    );

    for (final boundary in ['transaction_return', 'after_commit', 'cleanup']) {
      test(
        'postcommit $boundary guard loss is uncertain after cleanup joins$suffix',
        () async {
          var committed = false;
          var revoked = false;
          var settled = false;
          final entered = Completer<void>();
          final release = Completer<void>();
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          if (boundary == 'transaction_return') {
            (db as _FaultDatabase).afterWorkspaceCommit = () {
              committed = true;
              revoked = true;
            };
          }
          final writer = createEngine(
            step: (step) {
              if (step == PrivateFileWriteStep.afterManifestCommit) {
                committed = true;
                if (boundary == 'after_commit') revoked = true;
              }
            },
            native: PrivateFileNativeIo(
              open: (file, mode) async {
                final handle = await file.open(mode: mode);
                if (committed && boundary == 'cleanup') {
                  return _HeldClose(handle, entered, release);
                }
                return PrivateFileNativeCalls(handle);
              },
            ),
          );
          store = adapter(
            backend: writer.bindWorkspaceBackend(
              database: db,
              secureStorage: bootstrap,
            ),
          );
          const smallContent = 'synthetic durable content';
          final content = multiEvent
              ? smallContent.padRight(eventBytes + 1, 'a')
              : smallContent;
          final pending = store
              .writeTextGuarded(
                _scope,
                WorkspacePath.parse('/home/one.txt'),
                content,
                actor: WorkspaceActor.agent,
                checkCurrent: () {
                  if (revoked) {
                    throw const WorkspaceException(
                      AppErrorCode.workspaceMountUnavailable,
                    );
                  }
                },
              )
              .whenComplete(() => settled = true);
          final outcome = expectLater(
            pending,
            throwsA(isA<PrivateWorkspaceCommitUncertain>()),
          );
          if (boundary == 'cleanup') {
            try {
              await Future.any([entered.future, outcome]);
              revoked = true;
              expect(settled, isFalse);
            } finally {
              release.complete();
            }
          }
          await outcome;
          expect(committed, isTrue);
          expect(settled, isTrue);
          expect(owner.hasRetainedNativeHandles, isFalse);
          expect(bootstrap.record, isNull);
          expect(await count('workspace_files'), 1);
          expect(await count('workspace_file_revisions'), 1);
          final op = await db
              .customSelect(
                "SELECT phase FROM private_file_operations WHERE kind='preparedWorkspacePublication'",
              )
              .getSingle();
          expect(op.read<String>('phase'), 'done');
          expect(
            utf8.decode(
              await store.readBytes(
                _scope,
                WorkspacePath.parse('/home/one.txt'),
              ),
            ),
            content,
          );
          expect(
            lines.where(
              (line) =>
                  line.contains(
                    LogEvents.agentWorkspaceFileMutationDegraded.id,
                  ) &&
                  line.contains('phase=committed') &&
                  line.contains('errorType=ApplicationError') &&
                  line.contains('errorCode=workspace_mount_unavailable'),
            ),
            hasLength(1),
          );
          expect(
            lines.where((line) => line.contains('synthetic durable content')),
            isEmpty,
          );
        },
      );
    }
  }

  test(
    'selected held consumer prevents forget success until its actual native close joins',
    () async {
      final first = await write('/home/one.txt', 'old');
      final old = await db
          .customSelect(
            'SELECT r.storage_path,o.object_id FROM workspace_file_revisions r '
            "JOIN private_file_references f ON f.entity_id=CAST(r.id AS TEXT) AND f.owner_kind='workspaceRevision' "
            'JOIN private_file_objects o ON o.object_id=f.object_id AND o.revision=f.revision WHERE r.revision_number=1',
          )
          .getSingle();
      await write('/home/one.txt', 'current');
      final entered = Completer<void>();
      final release = Completer<void>();
      final held = createEngine(
        native: PrivateFileNativeIo(
          open: (file, mode) async =>
              _HeldClose(await file.open(mode: mode), entered, release),
        ),
      );
      Object? readError;
      final consumer = held
          .readLocatorVerified(old.read<String>('storage_path'))
          .then<void>(
            (read) async => read.close(),
            onError: (Object error, StackTrace stack) {
              readError = error;
            },
          );
      await entered.future;
      final commit = Completer<void>();
      (db as _FaultDatabase).retirementCommit = commit;
      var complete = false;
      final pending = store
          .forgetOlderRevisions(_scope, first.path)
          .whenComplete(() => complete = true);
      final result = expectLater(pending, completion(1));
      try {
        await commit.future;
        expect(complete, isFalse);
        expect(
          await File(
            '${root.path}/ciphertext/guest.${old.read<String>('object_id')}.1.ucpf',
          ).exists(),
          isTrue,
        );
      } finally {
        release.complete();
        await consumer;
        await result;
      }
      expect(complete, isTrue);
      expect(
        await File(
          '${root.path}/ciphertext/guest.${old.read<String>('object_id')}.1.ucpf',
        ).exists(),
        isFalse,
      );
      if (readError != null) {
        expect(readError, isA<PrivateFileException>());
      }
    },
  );

  test(
    'selected cleanup completes while unrelated pending target consumer remains held',
    () async {
      final unrelated = await write('/home/other.txt', 'unrelated');
      final old = await db
          .customSelect(
            'SELECT r.storage_path,o.object_id FROM workspace_file_revisions r '
            "JOIN private_file_references f ON f.entity_id=CAST(r.id AS TEXT) AND f.owner_kind='workspaceRevision' "
            'JOIN private_file_objects o ON o.object_id=f.object_id AND o.revision=f.revision',
          )
          .getSingle();
      final selected = await write('/home/one.txt', 'old');
      await write('/home/one.txt', 'current');
      final entered = Completer<void>();
      final release = Completer<void>();
      final held = createEngine(
        native: PrivateFileNativeIo(
          open: (file, mode) async =>
              _HeldClose(await file.open(mode: mode), entered, release),
        ),
      );
      var readSettled = false;
      final consumer = held
          .readLocatorVerified(old.read<String>('storage_path'))
          .then<void>(
            (read) async {
              await read.close();
              readSettled = true;
            },
            onError: (Object error, StackTrace stack) {
              expect(error, isA<PrivateFileException>());
              readSettled = true;
            },
          );
      await entered.future;
      try {
        await store.delete(_scope, unrelated.path, actor: WorkspaceActor.user);
        await manifest.retireWorkspaceHistory(
          PrivateWorkspaceReadSelection(
            scope: PrivateWorkspaceScope.home,
            path: 'other.txt',
            expectedFileUuid: unrelated.fileUuid,
          ),
          null,
        );
        expect(await store.forgetOlderRevisions(_scope, selected.path), 1);
        expect(readSettled, isFalse);
        expect(
          await File(
            '${root.path}/ciphertext/guest.${old.read<String>('object_id')}.1.ucpf',
          ).exists(),
          isTrue,
        );
        final row = await db
            .customSelect(
              'SELECT state FROM private_file_objects WHERE object_id=?',
              variables: [Variable(old.read<String>('object_id'))],
            )
            .getSingle();
        expect(row.read<String>('state'), 'deletePending');
      } finally {
        release.complete();
        await consumer;
      }
    },
  );

  test(
    'known pre-open cleanup failure retains candidate/debt and exact retry joins before success',
    () async {
      var fail = false;
      final fault = createEngine(
        native: PrivateFileNativeIo(
          open: (file, mode) async {
            if (fail && mode == FileMode.read) {
              throw const FileSystemException('Synthetic pre-open failure');
            }
            return PrivateFileNativeCalls(await file.open(mode: mode));
          },
        ),
      );
      store = adapter(
        backend: fault.bindWorkspaceBackend(
          database: db,
          secureStorage: bootstrap,
        ),
      );
      final first = await write('/home/one.txt', 'old');
      await write('/home/one.txt', 'current');
      final old = await db
          .customSelect(
            'SELECT o.object_id FROM private_file_objects o '
            "JOIN private_file_references f ON f.object_id=o.object_id AND f.owner_kind='workspaceRevision' "
            'JOIN workspace_file_revisions r ON CAST(r.id AS TEXT)=f.entity_id WHERE r.revision_number=1',
          )
          .getSingle();
      fail = true;
      await expectLater(
        store.forgetOlderRevisions(_scope, first.path),
        throwsA(isA<FileSystemException>()),
      );
      expect(bootstrap.record, isNotNull);
      expect(
        await File(
          '${root.path}/ciphertext/guest.${old.read<String>('object_id')}.1.ucpf',
        ).exists(),
        isTrue,
      );
      fail = false;
      expect(await store.forgetOlderRevisions(_scope, first.path), 0);
      expect(bootstrap.record, isNull);
      expect(
        await File(
          '${root.path}/ciphertext/guest.${old.read<String>('object_id')}.1.ucpf',
        ).exists(),
        isFalse,
      );
      expect(utf8.decode(await store.readBytes(_scope, first.path)), 'current');
    },
  );

  test('foreign actual database cannot reuse engine-minted backend', () async {
    final foreign = AppDatabase.forTesting(NativeDatabase.memory());
    try {
      final backend = engine.bindWorkspaceBackend(
        database: db,
        secureStorage: bootstrap,
      );
      await expectLater(
        () => backend.delete(
          PrivateWorkspaceReadSelection(
            scope: PrivateWorkspaceScope.home,
            path: 'one.txt',
          ),
          database: foreign,
          mutation: PrivateWorkspaceDeletion(
            actor: PrivateWorkspaceActor.user,
            changedAt: DateTime.now(),
          ),
        ),
        throwsA(isA<PrivateFileException>()),
      );
      expect(await count('workspace_files'), 0);
    } finally {
      await foreign.close();
    }
  });

  test('foreign bootstrap cannot mint mutation authority', () async {
    expect(
      () => engine.bindWorkspaceBackend(
        database: db,
        secureStorage: _Bootstrap(),
      ),
      throwsA(isA<PrivateFileException>()),
    );
  });

  for (final tag in [
    'private-file:v1:unknown',
    ' private-file:v9:unknown',
    'PRIVATE-FILE:v1:unknown',
  ]) {
    test(
      'physical adapter refuses reserved tag $tag before write/delete/forget',
      () async {
        await write('/home/one.txt', 'original');
        await db.customStatement('UPDATE workspace_files SET storage_path=?', [
          tag,
        ]);
        final physical = adapter();
        final before = await count('workspace_file_revisions');
        await expectLater(
          physical.writeText(
            _scope,
            WorkspacePath.parse('/home/one.txt'),
            'new',
            actor: WorkspaceActor.user,
          ),
          throwsA(
            anyOf(isA<PrivateFileException>(), isA<WorkspaceException>()),
          ),
        );
        await expectLater(
          physical.delete(
            _scope,
            WorkspacePath.parse('/home/one.txt'),
            actor: WorkspaceActor.user,
          ),
          throwsA(
            anyOf(isA<PrivateFileException>(), isA<WorkspaceException>()),
          ),
        );
        await expectLater(
          physical.forgetOlderRevisions(
            _scope,
            WorkspacePath.parse('/home/one.txt'),
          ),
          throwsA(
            anyOf(isA<PrivateFileException>(), isA<WorkspaceException>()),
          ),
        );
        expect(await count('workspace_file_revisions'), before);
        final row = await db
            .customSelect('SELECT is_deleted,storage_path FROM workspace_files')
            .getSingle();
        expect(row.read<int>('is_deleted'), 0);
        expect(row.read<String>('storage_path'), tag);
        expect(await Directory('${root.path}/physical').exists(), isFalse);
      },
    );
  }
}
