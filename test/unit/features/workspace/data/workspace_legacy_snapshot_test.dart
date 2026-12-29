// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart'
    show Value, QueryInterceptor, QueryExecutor, ApplyInterceptor;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/storage/private_file_store.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/data/workspace_text_reader.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/document/agent_document_service.dart';

import '../../../../helpers/native_file_delegate.dart';

class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getApplicationSupportPath() async => root.path;
}

class _Reader extends WorkspaceTextReader {
  int parses = 0;
  @override
  Future<WorkspaceTextSnapshot> loadBytes(
    WorkspaceEntry entry,
    Uint8List bytes, {
    void Function()? checkCurrent,
    Future<void>? cancellationSignal,
  }) {
    parses++;
    return super.loadBytes(
      entry,
      bytes,
      checkCurrent: checkCurrent,
      cancellationSignal: cancellationSignal,
    );
  }
}

class _File extends NativeFileDelegate {
  _File(super.native, this.onOpen);
  final Future<RandomAccessFile> Function(RandomAccessFile) onOpen;
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    printOnFailure('event=fixture.legacy_snapshot.native_open.started');
    final input = await super.open(mode: mode);
    printOnFailure('event=fixture.legacy_snapshot.native_open.settled');
    return onOpen(input);
  }
}

class _HeldInput extends NativeRandomAccessFileDelegate {
  _HeldInput(
    super.native, {
    this.readEntered,
    this.readRelease,
    this.closeEntered,
    this.closeRelease,
  });
  final Completer<void>? readEntered;
  final Completer<void>? readRelease;
  final Completer<void>? closeEntered;
  final Completer<void>? closeRelease;
  bool closed = false;
  @override
  Future<Uint8List> read(int count) async {
    printOnFailure('event=fixture.legacy_snapshot.native_read.started');
    final bytes = await super.read(count);
    printOnFailure('event=fixture.legacy_snapshot.native_read.settled');
    if (readEntered != null && !readEntered!.isCompleted) {
      readEntered!.complete();
      printOnFailure('event=fixture.legacy_snapshot.read_hold.entered');
      await readRelease!.future;
      printOnFailure('event=fixture.legacy_snapshot.read_hold.released');
    }
    return bytes;
  }

  @override
  Future<void> close() async {
    printOnFailure('event=fixture.legacy_snapshot.native_close.started');
    await super.close();
    closed = true;
    printOnFailure('event=fixture.legacy_snapshot.native_close.settled');
    closeEntered?.complete();
    if (closeEntered != null) {
      printOnFailure('event=fixture.legacy_snapshot.close_hold.entered');
    }
    await closeRelease?.future;
    printOnFailure('event=fixture.legacy_snapshot.close_hold.released');
  }
}

class _Readback extends QueryInterceptor {
  int largestString = 0;
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (statement.toLowerCase().contains('project_files')) {
      for (final row in rows) {
        for (final value in row.values) {
          if (value is String && value.length > largestString) {
            largestString = value.length;
          }
        }
      }
    }
    return rows;
  }
}

class _CloseFailureInput extends NativeRandomAccessFileDelegate {
  _CloseFailureInput(super.native);
  @override
  Future<void> close() async {
    await super.close();
    // The real closer ran, but the owning caller cannot prove its acknowledgement.
    throw StateError('synthetic_owned_close_ack_unknown');
  }
}

void main() {
  late Directory root;
  late Directory vault;
  late AppDatabase db;
  late _Readback readback;
  late LocalDataWorkAdmissionBarrier admission;
  late WorkspaceStoragePaths storage;
  late ProjectRepository repository;
  late DriftWorkspaceFileStore files;
  late PathProviderPlatform previousPaths;
  const scope = WorkspaceScopeBinding(projectId: 1, conversationId: 1);
  final path = WorkspacePath.parse('/project/notes.txt');
  final error = throwsA(isA<WorkspaceException>());

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    root = await Directory.systemTemp.createTemp('workspace-legacy-snapshot-');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root);
    AppDirectories.clearCache();
    readback = _Readback();
    db = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(readback),
    );
    await db.customStatement(
      "INSERT INTO projects(id,name) VALUES(1,'one'),(2,'two')",
    );
    await db.customStatement(
      "INSERT INTO conversations(id,title) VALUES(1,'chat')",
    );
    admission = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
    storage = WorkspaceStoragePaths(
      Directory(p.join(root.path, 'workspace')),
      identity: db.localDataIdentity,
      admission: admission,
      admissionGeneration: admission.graphGeneration,
    );
    repository = ProjectRepository(db, workspaceStorage: () async => storage);
    files = DriftWorkspaceFileStore(
      db,
      storage,
      legacyProjects: LegacyProjectMountBackend(repository),
    );
    vault = await AppDirectories.getProjectVaultsDirectory(
      identity: db.localDataIdentity,
    );
  });

  tearDown(() async {
    await db.close();
    AppDirectories.clearCache();
    PathProviderPlatform.instance = previousPaths;
    await root.delete(recursive: true);
  });

  Future<({File source, int fileId, int revisionId, int? mappedId})> seed({
    bool mapped = false,
    bool hashed = true,
    int revision = 1,
    List<int>? bytes,
    String? locator,
    String? mime,
  }) async {
    final source = File(p.join(vault.path, 'owned', 'v$revision.txt'));
    await source.parent.create(recursive: true);
    final content = bytes ?? utf8.encode('legacy revision $revision');
    await source.writeAsBytes(content);
    final hash = hashed ? sha256.convert(content).toString() : null;
    final fileId = await db
        .into(db.projectFiles)
        .insert(
          ProjectFilesCompanion.insert(
            projectId: 1,
            filePath: locator ?? source.path,
            fileName: path.name,
            kind: ProjectFileKind.document,
            fileSize: content.length,
            contentHash: Value(hash),
            currentRevision: Value(revision),
            mimeType: Value(mime ?? 'text/plain'),
            syncId: const Value('legacy-uuid'),
          ),
        );
    final revisionId = await db
        .into(db.projectFileRevisions)
        .insert(
          ProjectFileRevisionsCompanion.insert(
            projectFileId: fileId,
            revisionNumber: revision,
            filePath: locator ?? source.path,
            fileSize: content.length,
            contentHash: Value(hash),
            mimeType: Value(mime ?? 'text/plain'),
            createdBy: const Value('agent'),
          ),
        );
    int? mappedId;
    if (mapped) {
      await db.customStatement(
        "INSERT INTO app_data_migrations(migration_key,status) VALUES('workspace_project_files_v1','completed')",
      );
      mappedId = await db
          .into(db.workspaceFiles)
          .insert(
            WorkspaceFilesCompanion.insert(
              fileUuid: '10000000-0000-4000-8000-000000000001',
              scope: 'project',
              projectId: const Value(1),
              path: path.relative,
              name: path.name,
              kind: 'document',
              storagePath: locator ?? source.path,
              sizeBytes: content.length,
              contentHash: Value(hash),
              currentRevision: Value(revision),
              mimeType: Value(mime ?? 'text/plain'),
              origin: 'agent',
              legacyProjectFileId: Value(fileId),
            ),
          );
      await db
          .into(db.workspaceFileRevisions)
          .insert(
            WorkspaceFileRevisionsCompanion.insert(
              fileId: mappedId,
              revisionNumber: revision,
              storagePath: locator ?? source.path,
              sizeBytes: content.length,
              contentHash: Value(hash),
              mimeType: Value(mime ?? 'text/plain'),
              actor: 'agent',
              legacyProjectFileRevisionId: Value(revisionId),
            ),
          );
    }
    return (
      source: source,
      fileId: fileId,
      revisionId: revisionId,
      mappedId: mappedId,
    );
  }

  for (final mapped in [false, true]) {
    for (final hashed in [false, true]) {
      for (final history in [false, true]) {
        test(
          'legacy snapshot mapped=$mapped hashed=$hashed history=$history owns exact source',
          () async {
            final selected = await seed(mapped: mapped, hashed: hashed);
            final snapshot = await files.readByteSnapshot(
              scope,
              path,
              expectedFileUuid: mapped
                  ? '10000000-0000-4000-8000-000000000001'
                  : 'legacy-uuid',
              expectedRevision: 1,
              historicalRevision: history ? 1 : null,
            );
            expect(
              snapshot.source,
              hashed
                  ? WorkspaceSnapshotSource.physicalVerified
                  : WorkspaceSnapshotSource.legacyObserved,
            );
            expect(
              snapshot.entry.contentHash,
              hashed
                  ? sha256
                        .convert(await selected.source.readAsBytes())
                        .toString()
                  : null,
            );
            expect(
              snapshot.observedByteSha256,
              hashed ? null : sha256.convert(snapshot.bytes).toString(),
            );
            expect(utf8.decode(snapshot.bytes), 'legacy revision 1');
            expect(snapshot.entry.revision, 1);
            expect(snapshot.headRevision, 1);
            expect(snapshot.entry.mimeType, 'text/plain');
            expect(snapshot.entry.sizeBytes, snapshot.bytes.length);
            if (history || mapped) {
              expect(snapshot.entry.lastWriter, WorkspaceActor.agent);
            }
            expect(() => snapshot.bytes[0] = 0, throwsUnsupportedError);
            expect(
              () => snapshot.bytes.buffer.asUint8List()[0] = 0,
              throwsUnsupportedError,
            );
          },
        );
      }
    }

    test(
      'legacy history mapped=$mapped selects original bytes after head advances',
      () async {
        final selected = await seed(mapped: mapped, hashed: false);
        final newer = File(p.join(vault.path, 'owned', 'new.txt'));
        await newer.writeAsString('newer');
        await db.customStatement(
          'UPDATE project_files SET file_path=?,file_size=5,current_revision=2 WHERE id=?',
          [newer.path, selected.fileId],
        );
        if (mapped) {
          await db.customStatement(
            'UPDATE workspace_files SET storage_path=?,size_bytes=5,current_revision=2 WHERE id=?',
            [newer.path, selected.mappedId],
          );
        }
        final snapshot = await files.readByteSnapshot(
          scope,
          path,
          expectedRevision: 2,
          historicalRevision: 1,
        );
        expect(snapshot.entry.revision, 1);
        expect(snapshot.headRevision, 2);
        expect(utf8.decode(snapshot.bytes), 'legacy revision 1');
        expect(snapshot.source, WorkspaceSnapshotSource.legacyObserved);
      },
    );

    test(
      'legacy snapshot mapped=$mapped ignores forged cache before one extraction',
      () async {
        final text = List.generate(2105, (i) => 'line ${i + 1}').join('\n');
        await seed(mapped: mapped, hashed: false, bytes: utf8.encode(text));
        await db.customStatement(
          "UPDATE project_files SET extracted_text='forged'",
        );
        if (mapped) {
          await db.customStatement(
            "UPDATE workspace_files SET extracted_text='forged'",
          );
        }
        final reader = _Reader();
        final adapter = DriftWorkspaceFileStore(
          db,
          storage,
          legacyProjects: files.legacyProjects,
          reader: reader,
        );
        final snapshot = await adapter.readTextSnapshot(scope, path);
        expect(snapshot.source, WorkspaceSnapshotSource.legacyObserved);
        expect(
          snapshot.observedByteSha256,
          sha256.convert(utf8.encode(text)).toString(),
        );
        expect(snapshot.page(limit: 2000).endLine, 2000);
        expect(
          snapshot.page(offset: 2001, limit: 2000).text,
          text.split('\n').skip(2000).join('\n'),
        );
        expect(snapshot.totalLines, 2105);
        expect(reader.parses, 1);
        expect(() => snapshot.page(limit: 2001), error);
      },
    );

    for (final malformed in ['bad', 'A' * 64, 'f' * 100000]) {
      test(
        'legacy mapped=$mapped refuses malformed stored hash length=${malformed.length}',
        () async {
          await seed(mapped: mapped);
          await db.customStatement('UPDATE project_files SET content_hash=?', [
            malformed,
          ]);
          if (mapped) {
            await db.customStatement(
              'UPDATE workspace_files SET content_hash=?',
              [malformed],
            );
          }
          await expectLater(files.readByteSnapshot(scope, path), error);
        },
      );
    }

    for (final locator in [
      'private-file:v1:reference',
      'private-file:v2:reference',
      ' PRIVATE-FILE:v1:reference',
      'private-file:broken',
    ]) {
      test(
        'legacy mapped=$mapped refuses reserved locator $locator before native open',
        () async {
          await seed(mapped: mapped, hashed: false, locator: locator);
          var opened = 0;
          await IOOverrides.runZoned(
            () async {
              await expectLater(
                files.readByteSnapshot(scope, path),
                throwsA(
                  anyOf(isA<WorkspaceException>(), isA<PrivateFileException>()),
                ),
              );
              expect(opened, 0);
            },
            // Preserve real native metadata; default SDK type overrides omit the
            // native buffer terminator. Only the selected descriptor is held.
            fseGetType: (name, links) => Zone.root.run(
              () => FileSystemEntity.type(name, followLinks: links),
            ),
            fseGetTypeSync: (name, links) => Zone.root.run(
              () => FileSystemEntity.typeSync(name, followLinks: links),
            ),
            stat: (name) => Zone.root.run(() => FileStat.stat(name)),
            statSync: (name) => Zone.root.run(() => FileStat.statSync(name)),
            createFile: (name) {
              final native = Zone.root.run(() => File(name));
              return _File(native, (input) async {
                opened++;
                return input;
              });
            },
          );
        },
      );
    }

    test(
      'legacy mapped=$mapped metadata rewrite during held read refuses old result',
      () async {
        final selected = await seed(mapped: mapped, hashed: false);
        final entered = Completer<void>();
        final release = Completer<void>();
        _HeldInput? owned;
        await IOOverrides.runZoned(
          () async {
            final pending = files.readByteSnapshot(scope, path);
            final observed = expectLater(pending, error);
            try {
              printOnFailure(
                'event=fixture.legacy_snapshot.await_read_hold.started',
              );
              await entered.future;
              printOnFailure(
                'event=fixture.legacy_snapshot.metadata_mutation.started',
              );
              await db.customStatement(
                'UPDATE project_files SET local_revision=local_revision+1',
              );
              printOnFailure(
                'event=fixture.legacy_snapshot.metadata_mutation.settled',
              );
            } finally {
              release.complete();
              await observed;
            }
            expect(owned!.closed, isTrue);
          },
          // Preserve real native metadata; default SDK type overrides omit the
          // native buffer terminator. Only the selected descriptor is held.
          fseGetType: (name, links) => Zone.root.run(
            () => FileSystemEntity.type(name, followLinks: links),
          ),
          fseGetTypeSync: (name, links) => Zone.root.run(
            () => FileSystemEntity.typeSync(name, followLinks: links),
          ),
          stat: (name) => Zone.root.run(() => FileStat.stat(name)),
          statSync: (name) => Zone.root.run(() => FileStat.statSync(name)),
          createFile: (name) {
            final native = Zone.root.run(() => File(name));
            if (name == selected.source.path) {
              printOnFailure(
                'event=fixture.legacy_snapshot.selected_file_wrapper.created',
              );
            }
            return name == selected.source.path
                ? _File(
                    native,
                    (input) async => owned = _HeldInput(
                      input,
                      readEntered: entered,
                      readRelease: release,
                    ),
                  )
                : native;
          },
        );
      },
    );

    test('legacy mapped=$mapped close joins original graph lease', () async {
      final selected = await seed(mapped: mapped);
      final entered = Completer<void>();
      final release = Completer<void>();
      await IOOverrides.runZoned(
        () async {
          var result = false;
          var drained = false;
          final reading = files.readByteSnapshot(scope, path).then((_) {
            result = true;
          });
          Future<void>? closing;
          try {
            printOnFailure(
              'event=fixture.legacy_snapshot.await_close_hold.started',
            );
            await entered.future;
            printOnFailure(
              'event=fixture.legacy_snapshot.admission_close.started',
            );
            closing = admission.closeAndWait().then((_) {
              drained = true;
            });
            await Future<void>.delayed(const Duration(milliseconds: 20));
            expect(result, isFalse);
            expect(drained, isFalse);
          } finally {
            release.complete();
            await expectLater(
              reading,
              throwsA(isA<LocalDataWorkAdmissionException>()),
            );
            await closing;
          }
        },
        // Preserve real native metadata; default SDK type overrides omit the
        // native buffer terminator. Only the selected descriptor is held.
        fseGetType: (name, links) => Zone.root.run(
          () => FileSystemEntity.type(name, followLinks: links),
        ),
        fseGetTypeSync: (name, links) => Zone.root.run(
          () => FileSystemEntity.typeSync(name, followLinks: links),
        ),
        stat: (name) => Zone.root.run(() => FileStat.stat(name)),
        statSync: (name) => Zone.root.run(() => FileStat.statSync(name)),
        createFile: (name) {
          final native = Zone.root.run(() => File(name));
          if (name == selected.source.path) {
            printOnFailure(
              'event=fixture.legacy_snapshot.selected_file_wrapper.created',
            );
          }
          return name == selected.source.path
              ? _File(
                  native,
                  (input) async => _HeldInput(
                    input,
                    closeEntered: entered,
                    closeRelease: release,
                  ),
                )
              : native;
        },
      );
    });
  }

  test(
    'legacy reader refuses foreign repository database before native input',
    () async {
      await seed();
      final foreign = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(foreign.close);
      final adapter = DriftWorkspaceFileStore(
        db,
        storage,
        legacyProjects: LegacyProjectMountBackend(
          ProjectRepository(foreign, workspaceStorage: () async => storage),
        ),
      );
      await expectLater(adapter.readByteSnapshot(scope, path), error);
    },
  );

  test(
    'legacy reader scope and captured UUID/revision restrict admission',
    () async {
      await seed();
      await expectLater(
        files.readByteSnapshot(const WorkspaceScopeBinding(projectId: 2), path),
        error,
      );
      await expectLater(
        files.readByteSnapshot(scope, path, expectedFileUuid: 'foreign'),
        error,
      );
      await expectLater(
        files.readByteSnapshot(scope, path, expectedRevision: 2),
        error,
      );
      await expectLater(
        files.readByteSnapshot(scope, path, historicalRevision: 2),
        error,
      );
      await db.customStatement('UPDATE projects SET is_deleted=1 WHERE id=1');
      await expectLater(files.readByteSnapshot(scope, path), error);
    },
  );

  test('mapped legacy FK cannot grant a different project source', () async {
    await seed(mapped: true, hashed: false);
    await db.customStatement('UPDATE project_files SET project_id=2');
    await expectLater(files.readByteSnapshot(scope, path), error);
  });

  test(
    'mapped legacy history requires actual revision FK, not matching path',
    () async {
      await seed(mapped: true, hashed: false);
      await db.customStatement(
        'UPDATE workspace_file_revisions SET legacy_project_file_revision_id=NULL',
      );
      await expectLater(
        files.readByteSnapshot(scope, path, historicalRevision: 1),
        error,
      );
    },
  );

  test('generic workspace missing hash remains refused', () async {
    await seed(mapped: true, hashed: false);
    await db.customStatement(
      'UPDATE workspace_files SET legacy_project_file_id=NULL',
    );
    await expectLater(files.readByteSnapshot(scope, path), error);
  });

  test(
    'legacy source corruption cannot promote valid cache or stored checksum',
    () async {
      final selected = await seed();
      await selected.source.writeAsString('different content');
      await db.customStatement(
        "UPDATE project_files SET extracted_text='legacy revision 1'",
      );
      await expectLater(files.readTextSnapshot(scope, path), error);
    },
  );

  test('legacy snapshot original source missing remains unavailable', () async {
    final selected = await seed(hashed: false);
    await selected.source.delete();
    await expectLater(
      files.readByteSnapshot(scope, path),
      throwsA(anyOf(isA<WorkspaceException>(), isA<FileSystemException>())),
    );
  });

  test(
    'legacy maximum preserves exact bytes and rejects over budget',
    () async {
      final selected = await seed(bytes: List.filled(1024, 65));
      final snapshot = await files.readByteSnapshot(
        scope,
        path,
        maxBytes: 1024,
      );
      expect(snapshot.bytes.length, 1024);
      expect(await selected.source.length(), 1024);
      await expectLater(
        files.readByteSnapshot(scope, path, maxBytes: 1023),
        error,
      );
      await expectLater(
        files.readByteSnapshot(scope, path, maxBytes: -1),
        error,
      );
      await expectLater(
        files.readByteSnapshot(scope, path, maxBytes: 25 * 1024 * 1024 + 1),
        error,
      );
    },
  );

  test(
    'legacy A-to-B-to-A generation cannot reopen held observation',
    () async {
      final selected = await seed();
      final entered = Completer<void>();
      final release = Completer<void>();
      _HeldInput? owned;
      await IOOverrides.runZoned(
        () async {
          final reading = files.readByteSnapshot(scope, path);
          final observed = expectLater(
            reading,
            throwsA(isA<LocalDataWorkAdmissionException>()),
          );
          Future<void>? closing;
          try {
            printOnFailure(
              'event=fixture.legacy_snapshot.await_close_hold.started',
            );
            await entered.future;
            printOnFailure(
              'event=fixture.legacy_snapshot.admission_close.started',
            );
            closing = admission.closeAndWait();
            expect(
              () => admission.open(
                LocalDataIdentity.authenticated('foreign-account'),
              ),
              throwsA(isA<LocalDataWorkAdmissionCloseException>()),
            );
          } finally {
            release.complete();
            await observed;
            await closing;
          }
          expect(owned!.closed, isTrue);
          admission.open(LocalDataIdentity.authenticated('foreign-account'));
          await admission.closeAndWait();
          admission.open(db.localDataIdentity);
          await expectLater(
            files.readByteSnapshot(scope, path),
            throwsA(isA<LocalDataWorkAdmissionException>()),
          );
        },
        // Preserve real native metadata; default SDK type overrides omit the
        // native buffer terminator. Only the selected descriptor is held.
        fseGetType: (name, links) => Zone.root.run(
          () => FileSystemEntity.type(name, followLinks: links),
        ),
        fseGetTypeSync: (name, links) => Zone.root.run(
          () => FileSystemEntity.typeSync(name, followLinks: links),
        ),
        stat: (name) => Zone.root.run(() => FileStat.stat(name)),
        statSync: (name) => Zone.root.run(() => FileStat.statSync(name)),
        createFile: (name) {
          final native = Zone.root.run(() => File(name));
          if (name == selected.source.path) {
            printOnFailure(
              'event=fixture.legacy_snapshot.selected_file_wrapper.created',
            );
          }
          return name == selected.source.path
              ? _File(
                  native,
                  (input) async => owned = _HeldInput(
                    input,
                    readEntered: entered,
                    readRelease: release,
                  ),
                )
              : native;
        },
      );
    },
  );
  for (final mapped in [false, true]) {
    for (final account in [false, true]) {
      test(
        'legacy snapshot mapped=$mapped nested account=$account refuses before source bytes',
        () async {
          final target = File(
            account
                ? p.join(
                    vault.path,
                    'accounts',
                    'a' * 64,
                    'private',
                    'notes.txt',
                  )
                : p.join(vault.path, 'owned', 'target.txt'),
          );
          await target.parent.create(recursive: true);
          await target.writeAsString('foreign bytes');
          var locator = target.path;
          if (!account) {
            final link = Link(p.join(vault.path, 'linked.txt'));
            await link.create(target.path);
            locator = link.path;
          }
          await seed(
            mapped: mapped,
            hashed: false,
            locator: locator,
            bytes: utf8.encode('foreign bytes'),
          );
          var opens = 0;
          await IOOverrides.runZoned(
            () async {
              await expectLater(files.readByteSnapshot(scope, path), error);
              expect(opens, 0);
            },
            // Preserve real native metadata; default SDK type overrides omit the
            // native buffer terminator. Only the selected descriptor is held.
            fseGetType: (name, links) => Zone.root.run(
              () => FileSystemEntity.type(name, followLinks: links),
            ),
            fseGetTypeSync: (name, links) => Zone.root.run(
              () => FileSystemEntity.typeSync(name, followLinks: links),
            ),
            stat: (name) => Zone.root.run(() => FileStat.stat(name)),
            statSync: (name) => Zone.root.run(() => FileStat.statSync(name)),
            createFile: (name) {
              final native = Zone.root.run(() => File(name));
              return _File(native, (input) async {
                opens++;
                return input;
              });
            },
          );
        },
      );
    }

    test(
      'legacy mapped=$mapped preserves literal percent underscore case owned path',
      () async {
        final target = File(p.join(vault.path, 'owned%_Case', 'source.txt'));
        await target.parent.create(recursive: true);
        await target.writeAsString('source');
        await seed(
          mapped: mapped,
          hashed: false,
          locator: target.path,
          bytes: utf8.encode('source'),
        );
        expect(
          utf8.decode((await files.readByteSnapshot(scope, path)).bytes),
          'source',
        );
      },
    );
  }

  for (final format in ['docx', 'xlsx']) {
    test(
      'legacy $format extraction is from captured bytes once across pages',
      () async {
        const documents = AgentDocumentService();
        final generated = format == 'docx'
            ? await documents.buildDocx(
                fileName: 'document.docx',
                content: 'First line\nSecond line',
              )
            : await documents.buildXlsx(
                fileName: 'table.xlsx',
                rows: const [
                  ['Name'],
                  ['North'],
                  ['South'],
                ],
              );
        final selectedPath = WorkspacePath.parse('/project/document.$format');
        await seed(
          hashed: false,
          bytes: generated.bytes,
          mime: generated.mimeType,
        );
        await db.customStatement('UPDATE project_files SET file_name=?', [
          selectedPath.name,
        ]);
        final reader = _Reader();
        final adapter = DriftWorkspaceFileStore(
          db,
          storage,
          legacyProjects: files.legacyProjects,
          reader: reader,
        );
        final snapshot = await adapter.readTextSnapshot(scope, selectedPath);
        expect(
          snapshot.text,
          contains(format == 'docx' ? 'First line' : 'North'),
        );
        snapshot.page(limit: 1);
        snapshot.page(offset: 2, limit: 1);
        expect(reader.parses, 1);
        expect(snapshot.source, WorkspaceSnapshotSource.legacyObserved);
      },
    );
  }

  test(
    'legacy oversized cache is not hydrated or promoted to snapshot authority',
    () async {
      await seed(hashed: false);
      await db.customStatement(
        "UPDATE project_files SET extracted_text=replace(hex(zeroblob(?)),'00','x')",
        [WorkspaceTextReader.maxSourceBytes + 1],
      );
      readback.largestString = 0;
      final snapshot = await files.readTextSnapshot(scope, path);
      expect(readback.largestString, lessThanOrEqualTo(4096));
      expect(snapshot.text, 'legacy revision 1');
      expect(snapshot.source, WorkspaceSnapshotSource.legacyObserved);
      await expectLater(files.readText(scope, path), error);
    },
  );

  test(
    'mapped pointer mismatched size and locator cannot use old FK as blanket authority',
    () async {
      await seed(mapped: true, hashed: false);
      await db.customStatement(
        'UPDATE workspace_files SET size_bytes=size_bytes+1',
      );
      await expectLater(files.readByteSnapshot(scope, path), error);
      await db.customStatement(
        "UPDATE workspace_files SET size_bytes=size_bytes-1,storage_path='/foreign/path'",
      );
      await expectLater(files.readByteSnapshot(scope, path), error);
    },
  );

  test(
    'mapped metadata rewrite during original closer refuses old snapshot',
    () async {
      final selected = await seed(mapped: true, hashed: false);
      final entered = Completer<void>();
      final release = Completer<void>();
      await IOOverrides.runZoned(
        () async {
          final reading = files.readByteSnapshot(scope, path);
          final observed = expectLater(reading, error);
          try {
            printOnFailure(
              'event=fixture.legacy_snapshot.await_close_hold.started',
            );
            await entered.future;
            printOnFailure(
              'event=fixture.legacy_snapshot.metadata_mutation.started',
            );
            await db.customStatement(
              'UPDATE workspace_files SET local_revision=local_revision+1',
            );
            printOnFailure(
              'event=fixture.legacy_snapshot.metadata_mutation.settled',
            );
          } finally {
            release.complete();
            await observed;
          }
        },
        // Preserve real native metadata; default SDK type overrides omit the
        // native buffer terminator. Only the selected descriptor is held.
        fseGetType: (name, links) => Zone.root.run(
          () => FileSystemEntity.type(name, followLinks: links),
        ),
        fseGetTypeSync: (name, links) => Zone.root.run(
          () => FileSystemEntity.typeSync(name, followLinks: links),
        ),
        stat: (name) => Zone.root.run(() => FileStat.stat(name)),
        statSync: (name) => Zone.root.run(() => FileStat.statSync(name)),
        createFile: (name) {
          final native = Zone.root.run(() => File(name));
          if (name == selected.source.path) {
            printOnFailure(
              'event=fixture.legacy_snapshot.selected_file_wrapper.created',
            );
          }
          return name == selected.source.path
              ? _File(
                  native,
                  (input) async => _HeldInput(
                    input,
                    closeEntered: entered,
                    closeRelease: release,
                  ),
                )
              : native;
        },
      );
    },
  );

  test(
    'legacy unknown close reports failure and retains original lease and descriptor debt',
    () async {
      final selected = await seed();
      var opens = 0;
      _CloseFailureInput? owned;
      await IOOverrides.runZoned(
        () async {
          await expectLater(
            files.readByteSnapshot(scope, path),
            throwsStateError,
          );
          expect(repository.unsettledWorkspaceSnapshotCloses, 1);
          expect(owned!.path, selected.source.path);
          await expectLater(files.readByteSnapshot(scope, path), error);
          expect(opens, 1);
          var drained = false;
          unawaited(
            admission.closeAndWait().then((_) {
              drained = true;
            }),
          );
          await Future<void>.delayed(const Duration(milliseconds: 20));
          expect(drained, isFalse);
          expect(repository.unsettledWorkspaceSnapshotCloses, 1);
        },
        // Preserve real native metadata; default SDK type overrides omit the
        // native buffer terminator. Only the selected descriptor is held.
        fseGetType: (name, links) => Zone.root.run(
          () => FileSystemEntity.type(name, followLinks: links),
        ),
        fseGetTypeSync: (name, links) => Zone.root.run(
          () => FileSystemEntity.typeSync(name, followLinks: links),
        ),
        stat: (name) => Zone.root.run(() => FileStat.stat(name)),
        statSync: (name) => Zone.root.run(() => FileStat.statSync(name)),
        createFile: (name) {
          final native = Zone.root.run(() => File(name));
          if (name == selected.source.path) {
            printOnFailure(
              'event=fixture.legacy_snapshot.selected_file_wrapper.created',
            );
          }
          return name == selected.source.path
              ? _File(native, (input) async {
                  opens++;
                  return owned = _CloseFailureInput(input);
                })
              : native;
        },
      );
    },
  );

  test(
    'legacy empty descriptor remains an exact zero byte observation',
    () async {
      await seed(hashed: false, bytes: []);
      final snapshot = await files.readByteSnapshot(scope, path, maxBytes: 0);
      expect(snapshot.bytes, isEmpty);
      expect(snapshot.entry.sizeBytes, 0);
      expect(snapshot.entry.contentHash, isNull);
      expect(snapshot.observedByteSha256, sha256.convert([]).toString());
    },
  );

  for (final content in [
    <int>[0xff],
    <int>[65, 0, 66],
  ]) {
    test(
      'legacy invalid text byte=${content.last} cannot promote cache into extraction',
      () async {
        await seed(hashed: false, bytes: content);
        await db.customStatement(
          "UPDATE project_files SET extracted_text='cached valid text'",
        );
        final observed = await files.readByteSnapshot(scope, path);
        expect(observed.source, WorkspaceSnapshotSource.legacyObserved);
        expect(observed.bytes, content);
        await expectLater(files.readTextSnapshot(scope, path), error);
      },
    );
  }

  test(
    'legacy original storage resolver cannot reacquire a reopened generation',
    () async {
      await seed();
      final entered = Completer<void>();
      final release = Completer<WorkspaceStoragePaths>();
      final retained = ProjectRepository(
        db,
        workspaceStorage: () {
          entered.complete();
          return release.future;
        },
      );
      final reading = retained.readWorkspaceByteSnapshot(
        database: db,
        projectId: 1,
        path: path,
        maxBytes: 1024,
      );
      final observed = expectLater(
        reading,
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      try {
        await entered.future;
        await admission.closeAndWait();
        admission.open(LocalDataIdentity.authenticated('foreign-account'));
        await admission.closeAndWait();
        admission.open(db.localDataIdentity);
      } finally {
        release.complete(storage);
        await observed;
      }
    },
  );
}
