// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';

final class _MemoryIdentityPersistence implements LocalDataIdentityPersistence {
  LocalDataIdentity value = const LocalDataIdentity.guest();

  @override
  Future<LocalDataIdentity> read() async => value;

  @override
  Future<void> write(LocalDataIdentity identity) async {
    value = identity;
  }
}

final class _MemorySyncConfirmationPersistence
    implements LocalDataSyncConfirmationPersistence {
  @override
  Future<void> clear(LocalDataIdentity identity) async {}

  @override
  Future<bool> isRequired(LocalDataIdentity identity) async => false;

  @override
  Future<void> setRequired(LocalDataIdentity identity) async {}
}

final class _FailFirstRebuildHooks implements LocalDataPartitionHooks {
  var rebuildCalls = 0;
  bool failAlways = false;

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
  Future<void> invalidateAndRebuild(LocalDataIdentity targetIdentity) async {
    rebuildCalls++;
    if (failAlways || rebuildCalls == 1) {
      throw StateError('injected post-install rebuild failure');
    }
  }

  @override
  Future<void> quiesceBackupsIfActive() async {}

  @override
  Future<void> quiesceSyncIfActive() async {}
}

Future<void> _createDatabase(File file, int marker) async {
  await file.parent.create(recursive: true);
  final database = AppDatabase.forTesting(NativeDatabase(file));
  await database.customSelect('SELECT 1').getSingle();
  await database.customStatement('PRAGMA application_id = $marker');
  await database.close();
}

void main() {
  for (final persistent in [false, true]) {
    test(
      'recoveringPreviousDatabase preserves disk persistent=$persistent',
      () async {
        final parent = Directory('build/test-tmp')..createSync(recursive: true);
        final root = await parent.createTemp(
          'unbound-local-data-recovery-stage-',
        );
        addTearDown(() async {
          if (await root.exists()) await root.delete(recursive: true);
        });
        final liveFile = File(p.join(root.path, 'live.sqlite'));
        final candidateFile = File(p.join(root.path, 'candidate.sqlite'));
        await _createDatabase(liveFile, 11);
        await _createDatabase(candidateFile, 22);

        final liveDatabase = AppDatabase.forTesting(
          NativeDatabase(liveFile),
          databaseFileOverride: liveFile,
        );
        final hooks = _FailFirstRebuildHooks()..failAlways = persistent;
        var installs = 0;
        final stages = <LocalDataDatabaseReplacementStage>[];
        final container = ProviderContainer(
          overrides: [
            localDataIdentityPersistenceProvider.overrideWithValue(
              _MemoryIdentityPersistence(),
            ),
            localDataSyncConfirmationPersistenceProvider.overrideWithValue(
              _MemorySyncConfirmationPersistence(),
            ),
            localDataPartitionHooksProvider.overrideWithValue(hooks),
          ],
        );
        addTearDown(container.dispose);

        final result = await container
            .read(localDataPartitionControllerProvider.notifier)
            .replaceActiveDatabase(
              install: () {
                installs++;
                return liveDatabase.closeAndReplace(candidateFile);
              },
              canResumePreviousDatabase: (error) =>
                  error is DatabaseRestoreException &&
                  error.canResumePreviousDatabase,
              onStage: stages.add,
            );

        expect(result.success, isFalse);
        expect(result.recoveredPreviousDatabase, isTrue);
        expect(
          result.errorCode,
          persistent
              ? AppErrorCode.databaseRestorePreviousDatabaseAvailable
              : AppErrorCode.databaseRestoreRecoveryUnavailable,
        );
        expect(
          stages,
          contains(
            LocalDataDatabaseReplacementStage.recoveringPreviousDatabase,
          ),
        );
        expect(
          stages.indexOf(
            LocalDataDatabaseReplacementStage.recoveringPreviousDatabase,
          ),
          greaterThan(
            stages.indexOf(
              LocalDataDatabaseReplacementStage.rebuildingProviders,
            ),
          ),
        );
        expect(hooks.rebuildCalls, 2);
        expect(
          container.read(localDataPartitionControllerProvider).status,
          persistent
              ? LocalDataPartitionStatus.error
              : LocalDataPartitionStatus.ready,
        );
        expect(
          container.read(localDataPartitionAccessProvider),
          persistent
              ? LocalDataPartitionAccess.error
              : LocalDataPartitionAccess.ready,
        );

        final recovered = AppDatabase.forTesting(NativeDatabase(liveFile));
        addTearDown(recovered.close);
        final marker = await recovered
            .customSelect('PRAGMA application_id')
            .getSingle();
        expect(marker.read<int>('application_id'), 11);
        expect(
          await File('${liveFile.path}.restore-rollback').exists(),
          isFalse,
        );
        if (persistent) {
          final code = container
              .read(localDataPartitionControllerProvider)
              .errorCode;
          await container
              .read(localDataPartitionControllerProvider.notifier)
              .retryFailedOperation();
          expect(
            container.read(localDataPartitionControllerProvider).errorCode,
            code,
          );
          expect(installs, 1);
          hooks.failAlways = false;
          expect(
            await container
                .read(localDataPartitionControllerProvider.notifier)
                .retryFailedOperation(),
            isTrue,
          );
          expect(
            installs,
            1,
            reason: 'Retry must never reinstall the failed backup',
          );
          expect(
            (await recovered.customSelect('PRAGMA application_id').getSingle())
                .read<int>('application_id'),
            11,
          );
        }
      },
    );
  }
}
