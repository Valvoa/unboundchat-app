// SPDX-License-Identifier: MIT
// Explicit two-process fixture, not automatic unit-suite discovery. The root
// coordinator supplies one owned private root and runs record then recover in
// distinct Flutter test processes, verifying actual process exit between them.
// Returned close uncertainty is modeled BEFORE closing the real byte delegate;
// ordinary test-process exit, not application SIGKILL, settles the retained
// stripe descriptor. No leaked native handle is credited as a settled owner.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import '../helpers/native_file_delegate.dart';

const _identity = LocalDataIdentity.guest();
const _content = 'synthetic native unknown-close candidate';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final rootPath = Platform.environment['PUBLICATION_CLOSE_PROBE_ROOT'];
  final phase = Platform.environment['PUBLICATION_CLOSE_PROBE_PHASE'];
  if (rootPath == null || !['record', 'recover'].contains(phase)) {
    throw StateError('Explicit owned process probe root and phase required');
  }
  test(
    'modeled byte-close unknown $phase retains exact process-owned debt',
    () async {
      final root = Directory(p.normalize(p.absolute(rootPath)));
      expect(await root.resolveSymbolicLinks(), root.path);
      final db = AppDatabase.forTesting(
        NativeDatabase(File(p.join(root.path, 'database.sqlite'))),
      );
      addTearDown(db.close);
      final container = ProviderContainer(
        overrides: [
          localDataIdentityPersistenceProvider.overrideWithValue(
            _Persistence(),
          ),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            _Confirmation(),
          ),
          localDataPartitionHooksProvider.overrideWithValue(_Hooks()),
        ],
      );
      addTearDown(container.dispose);
      final barrier = container.read(localDataWorkAdmissionBarrierProvider);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      final storage = WorkspaceStoragePaths(
        Directory(p.join(root.path, 'workspace')),
        identity: _identity,
        admission: barrier,
      );
      final store = DriftWorkspaceFileStore(
        db,
        storage,
        legacyProjects: LegacyProjectMountBackend(
          ProjectRepository(db, workspaceStorage: () async => storage),
        ),
      );
      final path = WorkspacePath.parse('/home/current.md');
      const scope = WorkspaceScopeBinding();
      final receipt = File(p.join(root.path, 'phase-receipt.json'));
      if (phase == 'record') {
        expect(await receipt.exists(), isFalse);
        await store.writeText(
          scope,
          path,
          'synthetic original',
          actor: WorkspaceActor.user,
        );
        await store.writeText(
          scope,
          WorkspacePath.parse('/home/other.md'),
          'synthetic other',
          actor: WorkspaceActor.user,
        );
        final original = await db.select(db.workspaceFiles).get();
        _UnknownByteClose? wrapped;
        try {
          await IOOverrides.runZoned(
            () => expectLater(
              store.writeText(
                scope,
                path,
                _content,
                actor: WorkspaceActor.user,
              ),
              throwsA(isA<WorkspacePublicationByteSettlementUnknown>()),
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
                  ? _ByteFile(native, (handle) {
                      wrapped = _UnknownByteClose(handle);
                      return wrapped!;
                    })
                  : native;
            },
          );
          expect(wrapped!.closeAttempts, 1);
          final debt = await db
              .select(db.workspacePublicationStages)
              .getSingle();
          expect(debt.phase, 'cleanupPending');
          expect(
            await File(storage.absolute(debt.temporaryLocator)).readAsString(),
            _content,
          );
          expect(await File(storage.absolute(debt.locator)).exists(), isFalse);
          expect(await db.select(db.workspaceFiles).get(), original);
          expect(
            await db.select(db.workspaceFileRevisions).get(),
            hasLength(2),
          );
          var prepared = false;
          // This Future must remain blocked. Never await a deliberately unknown
          // descriptor drain or infer retry credit from its age/test cleanup.
          unawaited(
            controller.replaceActiveDatabase(
              prepare: () async {
                prepared = true;
              },
              install: () async {},
              canResumePreviousDatabase: (_) => true,
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 30));
          expect(prepared, isFalse);
          expect(
            () => barrier.acquire(_identity),
            throwsA(isA<LocalDataWorkAdmissionException>()),
          );
          await receipt.writeAsString(
            jsonEncode({
              'phase': 'modeled_unknown_before_real_process_exit',
              'pid': pid,
              'processBirth': await _processBirth(pid),
              'currentRss': ProcessInfo.currentRss,
              'stageUuid': debt.stageUuid,
              'locator': debt.locator,
              'temporaryLocator': debt.temporaryLocator,
              'heads': original
                  .map(
                    (row) => {
                      'uuid': row.fileUuid,
                      'locator': row.storagePath,
                      'hash': row.contentHash,
                    },
                  )
                  .toList(),
            }),
            flush: true,
          );
        } finally {
          // Capture only this real byte delegate, never the private stripe FD.
          // Manual model cleanup grants no production-owner/admission credit.
          await wrapped?.native.close();
        }
        expect(
          container.read(localDataPartitionControllerProvider).isReady,
          isFalse,
        );
        expect(
          await db.select(db.workspacePublicationStages).get(),
          hasLength(1),
        );
      } else {
        final prior =
            jsonDecode(await receipt.readAsString()) as Map<String, dynamic>;
        expect(prior['pid'], isNot(pid));
        final priorPid = prior['pid'] as int;
        final priorStat = File('/proc/$priorPid/stat');
        if (await priorStat.exists()) {
          expect(
            await _processBirth(priorPid),
            isNot(prior['processBirth']),
            reason:
                'The recorded test VM birth must have departed, even if PID is reused',
          );
        }
        final debt = await db.select(db.workspacePublicationStages).getSingle();
        expect(debt.stageUuid, prior['stageUuid']);
        expect(debt.locator, prior['locator']);
        expect(
          await File(storage.absolute(debt.temporaryLocator)).readAsString(),
          _content,
        );
        final readonly = WorkspaceStoragePaths(
          storage.root,
          identity: _identity,
          readOnly: true,
        );
        final recovered = await controller.runQuiescentMaintenance(
          expectedIdentity: _identity,
          isCurrent: () => true,
          mutate: () async {},
          finalize: () => readonly.recoverPublicationStages(database: db),
        );
        expect(recovered.success, isTrue);
        expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
        expect(
          await File(storage.absolute(debt.temporaryLocator)).exists(),
          isFalse,
        );
        expect(await File(storage.absolute(debt.locator)).exists(), isFalse);
        final heads = await db.select(db.workspaceFiles).get();
        expect(
          heads
              .map(
                (row) => {
                  'uuid': row.fileUuid,
                  'locator': row.storagePath,
                  'hash': row.contentHash,
                },
              )
              .toList(),
          prior['heads'],
        );
        for (final row in heads) {
          expect(
            sha256
                .convert(
                  await File(storage.absolute(row.storagePath)).readAsBytes(),
                )
                .toString(),
            row.contentHash,
          );
        }
        expect(await db.select(db.workspaceFileRevisions).get(), hasLength(2));
        expect(
          container.read(localDataPartitionControllerProvider).isReady,
          isTrue,
        );
        final lease = barrier.acquire(_identity);
        lease.release();
      }
    },
  );
}

final class _ByteFile extends NativeFileDelegate {
  _ByteFile(super.native, this.wrap);
  final RandomAccessFile Function(RandomAccessFile) wrap;
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      wrap(await native.open(mode: mode));
}

final class _UnknownByteClose extends NativeRandomAccessFileDelegate {
  _UnknownByteClose(super.native);
  int closeAttempts = 0;
  @override
  Future<void> close() async {
    closeAttempts++;
    throw const FileSystemException(
      'modeled close before real delegate settlement',
      null,
      OSError('modeled native error', 5),
    );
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
  Future<void> cancelAgentRunsIfActive() async {}
  @override
  Future<void> cancelChatStreamingIfActive() async {}
  @override
  Future<void> closeDatabaseIfActive() async {}
  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async {}
  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async {}
  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity identity) async {}
  @override
  Future<void> quiesceBackupsIfActive() async {}
  @override
  Future<void> quiesceSyncIfActive() async {}
}

Future<Map<String, String>> _processBirth(int processId) async {
  if (!Platform.isLinux) {
    throw StateError('This explicit birth/boot process probe requires Linux');
  }
  final stat = await File('/proc/$processId/stat').readAsString();
  final fields = stat
      .substring(stat.lastIndexOf(')') + 2)
      .trim()
      .split(RegExp(r'\s+'));
  return {
    'bootIdentity': (await File(
      '/proc/sys/kernel/random/boot_id',
    ).readAsString()).trim(),
    'startTicks': fields[19],
  };
}
