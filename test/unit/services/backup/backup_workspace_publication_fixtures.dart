// SPDX-License-Identifier: MIT
part of 'backup_service_test.dart';

void _registerPublicationRestoreTests({
  required AppDatabase Function() database,
  required BackupService Function() backup,
  required Directory Function() temporaryRoot,
  required ProviderContainer Function() container,
  required Future<void> Function(
    Directory,
    LocalDataIdentity,
    void Function(BackupRestoreCrashPoint)?,
  )
  destination,
  required void Function(Future<void> Function()?) hooks,
}) {
  for (final refuse in [false, true]) {
    test(
      'restore destination publication debt ${refuse ? 'refusal retains owner and blocks readiness' : 'settles before native database replacement'}',
      () async {
        const identity = LocalDataIdentity.guest();
        await insertTestConversation(database(), title: 'archive conversation');
        final archive = await backup().createBackup(
          customPath: temporaryRoot().path,
          options: const BackupOptions(
            includeSettings: false,
            includeApiKeys: false,
          ),
        );
        expect(archive.success, isTrue, reason: archive.error);
        final device = Directory(
          p.join(temporaryRoot().path, 'publication-destination'),
        );
        await device.create();
        await destination(device, identity, null);
        final oldDatabase = database();
        await insertTestConversation(
          oldDatabase,
          title: 'original destination',
        );
        final storage = await WorkspaceStoragePaths.forIdentity(identity);
        const fileUuid = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
        const stageUuid = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
        const locator = '$fileUuid/pulled-$stageUuid.blob';
        final candidate = File(storage.absolute(locator));
        await candidate.parent.create(recursive: true);
        await candidate.writeAsString('rejected candidate');
        final protected = File(storage.absolute('$fileUuid/1.blob'));
        await protected.writeAsString('retained current and revision');
        await oldDatabase.customStatement(
          'INSERT INTO workspace_files (file_uuid,scope,path,name,kind,size_bytes,storage_path,origin) '
          "VALUES (?,'home','retained.md','retained.md','document',29,?,'user')",
          [fileUuid, '$fileUuid/1.blob'],
        );
        await oldDatabase.customStatement(
          'INSERT INTO workspace_file_revisions (file_id,revision_number,storage_path,size_bytes,actor) '
          "VALUES (1,1,?,29,'user')",
          ['$fileUuid/1.blob'],
        );
        await oldDatabase.customStatement(
          'INSERT INTO workspace_publication_stages '
          '(stage_uuid,partition_key,captured_generation,storage_kind,root_id,file_uuid,locator,temporary_locator,phase) '
          "VALUES (?,'guest',0,'workspace','workspace',?,?,?,'cleanupPending')",
          [stageUuid, fileUuid, locator, '$locator.tmp'],
        );
        var rebuilds = 0;
        final recoveryOrder = <String>[];
        // The real controller fallback must consult pending debt before granting
        // readiness. This synthetic graph hook owns no plugin or provider swap.
        hooks(() async {
          rebuilds++;
          recoveryOrder.add('rebuild');
          if (await candidate.exists()) {
            await (await WorkspaceStoragePaths.forIdentity(
              identity,
            )).recoverPublicationStages(database: oldDatabase);
          }
        });
        var deleteAttempts = 0;
        Future<RestoreResult> restore() =>
            backup().restoreFromFile(filePath: archive.filePath!);
        final result = refuse
            ? await IOOverrides.runZoned(
                restore,
                createDirectory: (path) => Zone.root.run(() => Directory(path)),
                createLink: (path) => Zone.root.run(() => Link(path)),
                fseGetType: (path, links) => Zone.root.run(
                  () => FileSystemEntity.type(path, followLinks: links),
                ),
                fseGetTypeSync: (path, links) => Zone.root.run(
                  () => FileSystemEntity.typeSync(path, followLinks: links),
                ),
                stat: (path) => Zone.root.run(() => FileStat.stat(path)),
                statSync: (path) =>
                    Zone.root.run(() => FileStat.statSync(path)),
                createFile: (path) {
                  final native = Zone.root.run(() => File(path));
                  return path == candidate.path
                      ? _PublicationRefusedDelete(native, () {
                          deleteAttempts++;
                          recoveryOrder.add('delete');
                        })
                      : native;
                },
              )
            : await restore();
        if (refuse) {
          expect(result.success, isFalse);
          expect(
            deleteAttempts,
            2,
            reason:
                'Joined-close graph recovery retries the exact retained debt',
          );
          expect(rebuilds, 1);
          // Preparation refuses first. The closed-owner graph recovery then
          // retries the same journaled candidate and also refuses readiness.
          expect(recoveryOrder, ['delete', 'rebuild', 'delete']);
          expect(
            container().read(localDataPartitionControllerProvider).isReady,
            isFalse,
          );
          expect(
            () => container()
                .read(localDataWorkAdmissionBarrierProvider)
                .acquire(identity),
            throwsA(isA<LocalDataWorkAdmissionException>()),
          );
          expect(
            await oldDatabase
                .select(oldDatabase.conversations)
                .get()
                .then((rows) => rows.map((r) => r.title).toList()),
            ['original destination'],
          );
          expect(
            await oldDatabase
                .select(oldDatabase.workspacePublicationStages)
                .get(),
            hasLength(1),
          );
          expect(await candidate.readAsString(), 'rejected candidate');
          expect(
            await protected.readAsString(),
            'retained current and revision',
          );
          // A fresh, explicitly closed recovery owner consumes the recorded
          // debt; it does not replay the already-settled restore's old candidate.
          final recovery = await container()
              .read(localDataPartitionControllerProvider.notifier)
              .runQuiescentMaintenance(
                expectedIdentity: identity,
                isCurrent: () => true,
                mutate: () async {},
                finalize: () =>
                    storage.recoverPublicationStages(database: oldDatabase),
              );
          expect(recovery.success, isTrue);
          expect(
            await oldDatabase
                .select(oldDatabase.workspacePublicationStages)
                .get(),
            isEmpty,
          );
          expect(await candidate.exists(), isFalse);
          expect(
            container().read(localDataPartitionControllerProvider).isReady,
            isTrue,
          );
          hooks(null);
          final freshRestore = await restore();
          expect(freshRestore.success, isTrue, reason: freshRestore.error);
        } else {
          expect(result.success, isTrue, reason: result.error);
        }
        hooks(null);
        expect(await candidate.exists(), isFalse);
        expect(await protected.readAsString(), 'retained current and revision');
        await destination(device, identity, null);
        expect(
          await database()
              .select(database().conversations)
              .get()
              .then((rows) => rows.map((r) => r.title).toList()),
          ['archive conversation'],
        );
        expect(
          await database().select(database().workspacePublicationStages).get(),
          isEmpty,
        );
      },
    );
  }
}

final class _PublicationRefusedDelete extends NativeFileDelegate {
  _PublicationRefusedDelete(super.native, this.attempt);
  final void Function() attempt;
  @override
  Future<File> delete({bool recursive = false}) async {
    attempt();
    throw FileSystemException(
      'synthetic exact candidate delete refusal',
      path,
      const OSError('permission denied', 13),
    );
  }
}
