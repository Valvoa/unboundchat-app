// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:async';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/storage/owned_file_lock.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import '../../../../helpers/native_file_delegate.dart';

const _identity = LocalDataIdentity.guest();
const _uuid = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const _stageUuid = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
const _locator = '$_uuid/pulled-$_stageUuid.blob';

DriftWorkspaceFileStore _store(AppDatabase db, WorkspaceStoragePaths storage) =>
    DriftWorkspaceFileStore(
      db,
      storage,
      legacyProjects: LegacyProjectMountBackend(
        ProjectRepository(db, workspaceStorage: () async => storage),
      ),
    );

void main() {
  test(
    'settled native delete refusal preserves typed CAS and exact recovery debt',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final temporary = await Directory.systemTemp.createTemp(
        'publication-debt-',
      );
      addTearDown(() => temporary.delete(recursive: true));
      final root = Directory(p.join(temporary.path, 'workspace'));
      final owner = _RecoveryOwner();
      addTearDown(owner.container.dispose);
      final storage = WorkspaceStoragePaths(
        root,
        identity: _identity,
        admission: owner.barrier,
      );
      final files = _store(db, storage);
      const scope = WorkspaceScopeBinding();
      final path = WorkspacePath.parse('/home/owned.md');
      final other = WorkspacePath.parse('/home/other.md');
      await files.writeText(
        scope,
        path,
        'original',
        actor: WorkspaceActor.user,
      );
      await files.writeText(
        scope,
        other,
        'independent',
        actor: WorkspaceActor.user,
      );
      final original = await (db.select(
        db.workspaceFiles,
      )..where((t) => t.path.equals('owned.md'))).getSingle();
      final protectedPaths = (await db.select(db.workspaceFiles).get())
          .map((r) => storage.absolute(r.storagePath))
          .toSet();
      final failure = _DeleteFailure();
      await IOOverrides.runZoned(
        () => expectLater(
          files.writeText(
            scope,
            path,
            'rejected',
            actor: WorkspaceActor.user,
            expectation: WorkspaceFileExpectation.revision(
              999,
              fileUuid: original.fileUuid,
            ),
          ),
          throwsA(
            isA<WorkspaceException>().having(
              (e) => e.errorCode,
              'typed CAS',
              AppErrorCode.workspaceRevisionConflict,
            ),
          ),
        ),
        createDirectory: (path) => Zone.root.run(() => Directory(path)),
        createLink: (path) => Zone.root.run(() => Link(path)),
        fseGetType: (path, links) => Zone.root.run(
          () => FileSystemEntity.type(path, followLinks: links),
        ),
        fseGetTypeSync: (path, links) => Zone.root.run(
          () => FileSystemEntity.typeSync(path, followLinks: links),
        ),
        stat: (path) => Zone.root.run(() => FileStat.stat(path)),
        statSync: (path) => Zone.root.run(() => FileStat.statSync(path)),
        createFile: (path) => _nativeOrRefused(
          path,
          failure,
          (path) => path.endsWith('.blob') && !protectedPaths.contains(path),
        ),
      );
      expect(failure.attempts, 1);
      expect(failure.lastError?.osError?.errorCode, 13);
      final debt = await db.select(db.workspacePublicationStages).getSingle();
      expect(debt.phase, 'cleanupPending');
      expect(debt.fileUuid, original.fileUuid);
      expect(debt.locator, isNot(original.storagePath));
      expect(await File(storage.absolute(debt.locator)).exists(), isTrue);
      expect(await files.readBytes(scope, path), 'original'.codeUnits);
      expect(await files.readBytes(scope, other), 'independent'.codeUnits);

      // A new storage owner reads only durable SQL, after the writer released its
      // settled failed-delete admission. Actual refusal keeps readiness closed.
      final reconstructed = WorkspaceStoragePaths(
        root,
        identity: _identity,
        readOnly: true,
      );
      final blocked = await IOOverrides.runZoned(
        () => owner.recover(db, reconstructed),
        createDirectory: (path) => Zone.root.run(() => Directory(path)),
        createLink: (path) => Zone.root.run(() => Link(path)),
        fseGetType: (path, links) => Zone.root.run(
          () => FileSystemEntity.type(path, followLinks: links),
        ),
        fseGetTypeSync: (path, links) => Zone.root.run(
          () => FileSystemEntity.typeSync(path, followLinks: links),
        ),
        stat: (path) => Zone.root.run(() => FileStat.stat(path)),
        statSync: (path) => Zone.root.run(() => FileStat.statSync(path)),
        createFile: (path) => _nativeOrRefused(
          path,
          failure,
          (path) => path == storage.absolute(debt.locator),
        ),
      );
      expect(blocked.success, isFalse);
      expect(failure.attempts, 2);
      expect(
        owner.container.read(localDataPartitionControllerProvider).isReady,
        isFalse,
      );
      expect(
        () => owner.barrier.acquire(_identity),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      expect(await db.select(db.workspacePublicationStages).getSingle(), debt);
      await owner.controller.retryFailedOperation();
      expect(
        owner.container.read(localDataPartitionControllerProvider).isReady,
        isTrue,
      );
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
      expect(await File(storage.absolute(debt.locator)).exists(), isFalse);
      for (final path in protectedPaths) {
        expect(await File(path).exists(), isTrue);
      }
      expect(await db.select(db.workspaceFileRevisions).get(), hasLength(2));
      // The old captured generation cannot publish into the rebuilt graph.
      await expectLater(
        files.writeText(scope, path, 'stale', actor: WorkspaceActor.user),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
    },
  );

  for (final phase in ['planned-before-bytes', 'planned-temp', 'written']) {
    test(
      'reconstructed recovery consumes exact simulated $phase stage',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final root = await Directory.systemTemp.createTemp(
          'publication-boundary-',
        );
        addTearDown(() => root.delete(recursive: true));
        addTearDown(() async {
          final locks = Directory('${root.path}.publication-locks');
          if (await locks.exists()) await locks.delete(recursive: true);
        });
        await _seed(db, phase: phase == 'written' ? 'written' : 'planned');
        final storage = WorkspaceStoragePaths(
          root,
          identity: _identity,
          readOnly: true,
        );
        final protected = File(p.join(root.path, _uuid, '1.blob'));
        await protected.parent.create(recursive: true);
        await protected.writeAsString('another retained revision');
        if (phase != 'planned-before-bytes') {
          await File(
            storage.absolute(phase == 'written' ? _locator : '$_locator.tmp'),
          ).writeAsString('prepared bytes');
        }
        final owner = _RecoveryOwner();
        addTearDown(owner.container.dispose);
        expect((await owner.recover(db, storage)).success, isTrue);
        expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
        expect(await File(storage.absolute(_locator)).exists(), isFalse);
        expect(await File(storage.absolute('$_locator.tmp')).exists(), isFalse);
        expect(await protected.readAsString(), 'another retained revision');
      },
    );
  }

  test(
    'recovery refuses a live permanent stripe owner before native cleanup',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final temporary = await Directory.systemTemp.createTemp(
        'publication-live-',
      );
      addTearDown(() => temporary.delete(recursive: true));
      final root = Directory(p.join(temporary.path, 'workspace'));
      final first = _RecoveryOwner();
      final second = _RecoveryOwner();
      addTearDown(first.container.dispose);
      addTearDown(second.container.dispose);
      final live = WorkspaceStoragePaths(
        root,
        identity: _identity,
        admission: first.barrier,
      );
      live.bindPublicationDatabase(db);
      final locator = await live.writeOwnedUnique(
        _uuid,
        Uint8List.fromList('live stage'.codeUnits),
      );
      try {
        final fresh = WorkspaceStoragePaths(
          root,
          identity: _identity,
          readOnly: true,
        );
        final blocked = await second.recover(db, fresh);
        expect(blocked.success, isFalse);
        expect(
          await db.select(db.workspacePublicationStages).get(),
          hasLength(1),
        );
        expect(await File(live.absolute(locator)).readAsString(), 'live stage');
      } finally {
        await live.rejectPublication(locator);
      }
      await second.controller.retryFailedOperation();
      expect(
        second.container.read(localDataPartitionControllerProvider).isReady,
        isTrue,
      );
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
    },
  );

  test(
    'committed stage consume retains admission through actual held native close',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final temporary = await Directory.systemTemp.createTemp(
        'publication-close-',
      );
      addTearDown(() => temporary.delete(recursive: true));
      final owner = _RecoveryOwner();
      addTearDown(owner.container.dispose);
      final entered = Completer<void>();
      final release = Completer<void>();
      final storage = WorkspaceStoragePaths(
        Directory(p.join(temporary.path, 'workspace')),
        identity: _identity,
        admission: owner.barrier,
        publicationCloser: (lock) async {
          entered.complete();
          await release.future;
          await lock.close();
        },
      );
      final writing = _store(db, storage).writeText(
        const WorkspaceScopeBinding(),
        WorkspacePath.parse('/home/held.md'),
        'committed',
        actor: WorkspaceActor.user,
      );
      Future<LocalDataPartitionOperationResult>? replacing;
      var prepared = false;
      var installed = false;
      try {
        await entered.future.timeout(const Duration(seconds: 5));
        expect(await db.select(db.workspaceFiles).get(), hasLength(1));
        expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
        replacing = owner.controller.replaceActiveDatabase(
          prepare: () async {
            prepared = true;
          },
          install: () async {
            installed = true;
          },
          canResumePreviousDatabase: (_) => true,
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(prepared, isFalse);
        expect(installed, isFalse);
        expect(
          () => owner.barrier.acquire(_identity),
          throwsA(isA<LocalDataWorkAdmissionException>()),
        );
      } finally {
        if (!release.isCompleted) release.complete();
        await writing;
        await replacing;
      }
      expect(prepared, isTrue);
      expect(installed, isTrue);
      expect(await db.select(db.workspaceFiles).get(), hasLength(1));
    },
  );

  test(
    'modeled unknown close retains rejected debt and blocks destructive admission',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final temporary = await Directory.systemTemp.createTemp(
        'publication-unknown-',
      );
      addTearDown(() => temporary.delete(recursive: true));
      final root = Directory(p.join(temporary.path, 'workspace'));
      final owner = _RecoveryOwner();
      final unrelated = _RecoveryOwner();
      addTearDown(owner.container.dispose);
      addTearDown(unrelated.container.dispose);
      var allowKnownClose = false;
      final storage = WorkspaceStoragePaths(
        root,
        identity: _identity,
        admission: owner.barrier,
        publicationCloser: (lock) async {
          if (!allowKnownClose) throw OwnedFileLockSettlementUnknown(5);
          await lock.close();
        },
      );
      storage.bindPublicationDatabase(db);
      final locator = await storage.writeOwnedUnique(
        _uuid,
        Uint8List.fromList('candidate'.codeUnits),
      );
      Future<LocalDataMaintenanceResult>? maintenance;
      var mutated = false;
      try {
        await storage.rejectPublication(locator, preservePrimaryFailure: true);
        expect(await File(storage.absolute(locator)).exists(), isFalse);
        final debt = await db.select(db.workspacePublicationStages).getSingle();
        expect(debt.phase, 'cleanupPending');
        final reconstructed = WorkspaceStoragePaths(
          root,
          identity: _identity,
          readOnly: true,
        );
        expect(
          (await unrelated.recover(db, reconstructed)).success,
          isFalse,
          reason:
              'The still-owned descriptor must not grant reconstruction cleanup',
        );
        expect(
          await db.select(db.workspacePublicationStages).getSingle(),
          debt,
        );
        maintenance = owner.controller.runQuiescentMaintenance(
          expectedIdentity: _identity,
          isCurrent: () => true,
          mutate: () async {
            mutated = true;
          },
          finalize: () => reconstructed.recoverPublicationStages(database: db),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(mutated, isFalse);
        expect(
          () => owner.barrier.acquire(_identity),
          throwsA(isA<LocalDataWorkAdmissionException>()),
        );
        expect(
          await db.select(db.workspacePublicationStages).getSingle(),
          debt,
        );
      } finally {
        // This fixture modeled uncertainty before close; explicitly settle its
        // real descriptor. This does not qualify retry after an OS close error.
        allowKnownClose = true;
        await storage.finishPublication(locator);
        await maintenance;
      }
      expect(mutated, isTrue);
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
    },
  );

  for (final failFlush in [false, true]) {
    test(
      'native byte ${failFlush ? 'flush error settles close before cleanup' : 'close remains owned before metadata and replacement'}',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final temporary = await Directory.systemTemp.createTemp(
          'publication-byte-close-',
        );
        addTearDown(() => temporary.delete(recursive: true));
        final owner = _RecoveryOwner();
        addTearDown(owner.container.dispose);
        final storage = WorkspaceStoragePaths(
          Directory(p.join(temporary.path, 'workspace')),
          identity: _identity,
          admission: owner.barrier,
        );
        final entered = Completer<void>();
        final release = Completer<void>();
        _OwnedByteFixture? handle;
        Future<LocalDataPartitionOperationResult>? replacing;
        var prepared = false;
        const error = FileSystemException(
          'synthetic flush refusal',
          null,
          OSError('permission denied', 13),
        );
        final writing = IOOverrides.runZoned(
          () => _store(db, storage).writeText(
            const WorkspaceScopeBinding(),
            WorkspacePath.parse('/home/bytes.md'),
            'native bytes',
            actor: WorkspaceActor.user,
          ),
          createDirectory: (path) => Zone.root.run(() => Directory(path)),
          createLink: (path) => Zone.root.run(() => Link(path)),
          fseGetType: (path, links) => Zone.root.run(
            () => FileSystemEntity.type(path, followLinks: links),
          ),
          fseGetTypeSync: (path, links) => Zone.root.run(
            () => FileSystemEntity.typeSync(path, followLinks: links),
          ),
          createFile: (path) {
            final native = Zone.root.run(() => File(path));
            return path.endsWith('.blob.tmp')
                ? _OwnedByteFile(native, (nativeHandle) {
                    handle = _OwnedByteFixture(
                      nativeHandle,
                      entered,
                      release,
                      failFlush ? error : null,
                    );
                    return handle!;
                  })
                : native;
          },
        );
        final observed = failFlush
            ? expectLater(writing, throwsA(same(error)))
            : writing.then<void>((_) {});
        try {
          await entered.future.timeout(const Duration(seconds: 5));
          expect(await db.select(db.workspaceFiles).get(), isEmpty);
          expect(
            await db.select(db.workspacePublicationStages).get(),
            hasLength(1),
          );
          expect(handle!.nativeClosed, isFalse);
          // The real native byte close is held, while unrelated SQL remains free.
          expect(
            await db.select(db.tasks).get().timeout(const Duration(seconds: 2)),
            isEmpty,
          );
          replacing = owner.controller.replaceActiveDatabase(
            prepare: () async {
              prepared = true;
            },
            install: () async {},
            canResumePreviousDatabase: (_) => true,
          );
          await Future<void>.delayed(const Duration(milliseconds: 30));
          expect(prepared, isFalse);
          expect(
            () => owner.barrier.acquire(_identity),
            throwsA(isA<LocalDataWorkAdmissionException>()),
          );
        } finally {
          if (!release.isCompleted) release.complete();
          await observed;
          await replacing;
        }
        expect(handle!.nativeClosed, isTrue);
        expect(handle!.closeAttempts, 1);
        expect(prepared, isTrue);
        expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
        expect(
          await db.select(db.workspaceFiles).get(),
          failFlush ? isEmpty : hasLength(1),
        );
      },
    );
  }

  test('production-shaped storage refuses a synthetic descriptor closer', () {
    expect(
      () => WorkspaceStoragePaths(
        Directory.systemTemp,
        isolatedRoot: false,
        publicationCloser: (lock) => lock.close(),
      ),
      throwsArgumentError,
    );
  });

  for (final invalid in ['foreign-partition', 'alias', 'symlink']) {
    test(
      'recovery rejects $invalid stage and retains durable refusal',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final temporary = await Directory.systemTemp.createTemp(
          'publication-invalid-',
        );
        addTearDown(() => temporary.delete(recursive: true));
        final root = Directory(p.join(temporary.path, 'workspace'));
        final foreign = File(p.join(temporary.path, 'foreign'));
        await foreign.writeAsString('foreign bytes');
        await _seed(
          db,
          partition: invalid == 'foreign-partition'
              ? List.filled(64, 'a').join()
              : 'guest',
          locator: invalid == 'alias' ? '../foreign' : _locator,
        );
        if (invalid == 'symlink') {
          final target = Link(p.join(root.path, _locator));
          await target.parent.create(recursive: true);
          await target.create(foreign.path);
        }
        final owner = _RecoveryOwner();
        addTearDown(owner.container.dispose);
        final storage = WorkspaceStoragePaths(
          root,
          identity: _identity,
          readOnly: true,
        );
        expect((await owner.recover(db, storage)).success, isFalse);
        expect(
          await db.select(db.workspacePublicationStages).get(),
          hasLength(1),
        );
        expect(await foreign.readAsString(), 'foreign bytes');
      },
    );
  }
}

Future<void> _seed(
  AppDatabase db, {
  String partition = 'guest',
  String locator = _locator,
  String phase = 'planned',
}) => db
    .into(db.workspacePublicationStages)
    .insert(
      WorkspacePublicationStagesCompanion.insert(
        stageUuid: _stageUuid,
        partitionKey: partition,
        capturedGeneration: 42,
        storageKind: 'workspace',
        rootId: 'workspace',
        fileUuid: _uuid,
        locator: locator,
        temporaryLocator: '$locator.tmp',
        phase: phase,
      ),
    );

final class _DeleteFailure {
  int attempts = 0;
  FileSystemException? lastError;
}

File _nativeOrRefused(
  String path,
  _DeleteFailure failure,
  bool Function(String) reject,
) {
  final native = Zone.root.run(() => File(path));
  return reject(path) ? _RefusedDeleteFile(native, failure) : native;
}

final class _RefusedDeleteFile extends NativeFileDelegate {
  _RefusedDeleteFile(super.native, this.failure);
  final _DeleteFailure failure;
  @override
  Future<File> delete({bool recursive = false}) async {
    failure.attempts++;
    final error = FileSystemException(
      'synthetic owned deletion refusal',
      path,
      const OSError('permission denied', 13),
    );
    failure.lastError = error;
    throw error;
  }
}

final class _Persistence implements LocalDataIdentityPersistence {
  @override
  Future<LocalDataIdentity> read() async => _identity;
  @override
  Future<void> write(LocalDataIdentity identity) async {}
}

final class _Confirmation implements LocalDataSyncConfirmationPersistence {
  @override
  Future<void> clear(LocalDataIdentity identity) async {}
  @override
  Future<bool> isRequired(LocalDataIdentity identity) async => false;
  @override
  Future<void> setRequired(LocalDataIdentity identity) async {}
}

final class _Hooks implements LocalDataPartitionHooks {
  @override
  Future<void> cancelChatStreamingIfActive() async {}
  @override
  Future<void> cancelAgentRunsIfActive() async {}
  @override
  Future<void> quiesceBackupsIfActive() async {}
  @override
  Future<void> quiesceSyncIfActive() async {}
  @override
  Future<void> closeDatabaseIfActive() async {}
  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity identity) async {}
  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async {}
  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async {}
}

final class _RecoveryOwner {
  final container = ProviderContainer(
    overrides: [
      localDataIdentityPersistenceProvider.overrideWithValue(_Persistence()),
      localDataSyncConfirmationPersistenceProvider.overrideWithValue(
        _Confirmation(),
      ),
      localDataPartitionHooksProvider.overrideWithValue(_Hooks()),
    ],
  );
  LocalDataPartitionController get controller =>
      container.read(localDataPartitionControllerProvider.notifier);
  LocalDataWorkAdmissionBarrier get barrier =>
      container.read(localDataWorkAdmissionBarrierProvider);
  Future<LocalDataMaintenanceResult> recover(
    AppDatabase db,
    WorkspaceStoragePaths storage,
  ) => controller.runQuiescentMaintenance(
    expectedIdentity: _identity,
    isCurrent: () => true,
    mutate: () async {},
    finalize: () => storage.recoverPublicationStages(database: db),
  );
}

final class _OwnedByteFile extends NativeFileDelegate {
  _OwnedByteFile(super.native, this.wrap);
  final RandomAccessFile Function(RandomAccessFile) wrap;
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      wrap(await native.open(mode: mode));
}

final class _OwnedByteFixture extends NativeRandomAccessFileDelegate {
  _OwnedByteFixture(super.native, this.entered, this.release, this.flushError);
  final Completer<void> entered;
  final Completer<void> release;
  final FileSystemException? flushError;
  bool nativeClosed = false;
  int closeAttempts = 0;
  @override
  Future<RandomAccessFile> flush() async {
    if (flushError case final error?) throw error;
    return native.flush();
  }

  @override
  Future<void> close() async {
    closeAttempts++;
    entered.complete();
    await release.future;
    await native.close();
    nativeClosed = true;
  }
}
