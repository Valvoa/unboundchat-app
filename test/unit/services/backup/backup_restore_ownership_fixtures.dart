// SPDX-License-Identifier: MIT
part of 'backup_service_test.dart';

// Frozen 3d31eee2f decoder's version admission. Its asset reader only consumed
// stage/active and ignored future fields, so new obligations must change version.
Map<String, dynamic> _legacyRestoreJournalHeader(String encoded) {
  final value = jsonDecode(encoded);
  if (value is! Map<String, dynamic> ||
      (value['version'] != 1 && value['version'] != 2)) {
    throw const FormatException('Invalid backup restore transaction');
  }
  return value;
}

void _registerRestoreOwnershipTests({
  required AppDatabase Function() database,
  required BackupService Function() backup,
  required Directory Function() temporaryRoot,
  required SecureStorageService Function() secure,
  required Future<void> Function(
    Directory,
    LocalDataIdentity,
    void Function(BackupRestoreCrashPoint)?,
  )
  destination,
  required void Function(
    void Function(BackupRestoreCrashPoint)?,
    Future<void> Function(Directory)?,
  )
  configure,
  required void Function(LocalDataIdentity) setIdentity,
  required void Function(
    Future<void> Function()?,
    Future<void> Function()?,
    Future<void> Function()?,
  )
  hooks,
  required void Function(Future<void> Function()?) holdJournalRead,
  required void Function() failJournalWrite,
}) {
  for (final cohort in ['project', 'agent']) {
    for (final revision in [false, true]) {
      test(
        'Guest workspace capture rejects foreign $cohort ${revision ? 'revision' : 'head'}',
        () async {
          final root = cohort == 'project'
              ? await AppDirectories.getProjectVaultsDirectory(
                  identity: database().localDataIdentity,
                )
              : await AppDirectories.getAgentWorkspacesDirectory(
                  identity: database().localDataIdentity,
                );
          final foreign = File(
            p.join(root.path, 'accounts', 'foreign', 'secret.txt'),
          );
          await foreign.parent.create(recursive: true);
          await foreign.writeAsString('foreign');
          final owned = File(p.join(root.path, 'owned.txt'));
          await owned.writeAsString('owned');
          final mapping = cohort == 'project'
              ? 'legacy_project_file_id'
              : 'legacy_agent_workspace_file_id';
          await database().customStatement(
            "INSERT INTO workspace_files (file_uuid,scope,path,name,kind,size_bytes,storage_path,origin,$mapping) VALUES ('44444444-4444-4444-8444-444444444444','home','secret.txt','secret.txt','document',?,?,'migration',1)",
            [revision ? 5 : 7, revision ? owned.path : foreign.path],
          );
          if (revision) {
            final mapped = cohort == 'project'
                ? 'legacy_project_file_revision_id'
                : 'legacy_artifact_revision_id';
            await database().customStatement(
              "INSERT INTO workspace_file_revisions (file_id,revision_number,storage_path,size_bytes,actor,$mapped) VALUES (1,1,?,7,'migration',1)",
              [foreign.path],
            );
          }
          final result = await backup().createBackup(
            customPath: temporaryRoot().path,
            options: const BackupOptions(
              includeApiKeys: false,
              includeSettings: false,
            ),
          );
          expect(result.success, isFalse);
          expect(await foreign.readAsString(), 'foreign');
          expect(
            temporaryRoot().listSync().whereType<File>().where(
              (file) => file.path.endsWith('.unboundbackup'),
            ),
            isEmpty,
          );
        },
      );
    }
  }

  for (final cohort in ['attachments', 'project', 'agent']) {
    test('Guest recovery rejects foreign $cohort old journal paths', () async {
      final root = cohort == 'attachments'
          ? await AppDirectories.getAttachmentsDirectory(
              identity: database().localDataIdentity,
            )
          : cohort == 'project'
          ? await AppDirectories.getProjectVaultsDirectory(
              identity: database().localDataIdentity,
            )
          : await AppDirectories.getAgentWorkspacesDirectory(
              identity: database().localDataIdentity,
            );
      final foreign = Directory(p.join(root.path, 'accounts', 'foreign'));
      final stage = Directory(p.join(foreign.path, '.restore-stage-test'));
      final active = Directory(p.join(foreign.path, 'restored', 'test'));
      await stage.create(recursive: true);
      await active.create(recursive: true);
      final untouched = File(p.join(active.path, 'secret'));
      await untouched.writeAsString('foreign');
      await secure().writePendingBackupRestoreTransaction(
        jsonEncode({
          'version': 1,
          'identity': 'guest',
          'phase': 'prepared',
          'candidateFingerprint': '0' * 64,
          'preferencesIncluded': false,
          'oldPreferences': {},
          'newPreferences': {},
          'apiKeysIncluded': false,
          'oldApiKeys': {},
          'newApiKeys': {},
          'assets': [
            {'stage': stage.path, 'active': active.path},
          ],
        }),
      );
      await expectLater(
        backup().recoverPendingRestore(),
        throwsA(isA<BackupException>()),
      );
      expect(await secure().readPendingBackupRestoreTransaction(), isNotNull);
      expect(await stage.exists(), isTrue);
      expect(await untouched.readAsString(), 'foreign');
    });
  }

  for (final source in [null, 'foreign-temp', 'linked-temp']) {
    test(
      'recovery source admission and old stage-only journal: $source',
      () async {
        final root = await AppDirectories.getAttachmentsDirectory(
          identity: database().localDataIdentity,
        );
        final stage = Directory(p.join(root.path, '.restore-stage-legacy'));
        final active = Directory(p.join(root.path, 'restored', 'legacy'));
        await stage.create(recursive: true);
        final staged = File(p.join(stage.path, 'plain.txt'));
        await staged.writeAsString('legacy plaintext');
        String? sourcePath;
        File? foreign;
        if (source != null) {
          foreign = File(
            p.join(temporaryRoot().path, 'foreign-restore', 'secret'),
          );
          await foreign.parent.create(recursive: true);
          await foreign.writeAsString('foreign');
          sourcePath = foreign.parent.path;
          if (source == 'linked-temp') {
            final parent = Directory(
              p.join(
                temporaryRoot().path,
                'tmp',
                'unboundchat_backup',
                'guest',
                'preflight-1-2-3',
              ),
            );
            await parent.create(recursive: true);
            sourcePath = p.join(parent.path, 'attachments');
            await Link(sourcePath).create(foreign.parent.path);
          }
        }
        await secure().writePendingBackupRestoreTransaction(
          jsonEncode({
            'version': source == null ? 1 : 3,
            'identity': 'guest',
            'phase': 'prepared',
            'candidateFingerprint': '0' * 64,
            'preferencesIncluded': false,
            'oldPreferences': {},
            'newPreferences': {},
            'apiKeysIncluded': false,
            'oldApiKeys': {},
            'newApiKeys': {},
            'assets': [
              {
                'stage': stage.path,
                'active': active.path,
                'sourceStage': ?sourcePath,
                if (sourcePath != null) 'files': <String, dynamic>{},
              },
            ],
          }),
        );
        if (source == null) {
          await backup().recoverPendingRestore();
          expect(await stage.exists(), isFalse);
          expect(await secure().readPendingBackupRestoreTransaction(), isNull);
        } else {
          await expectLater(
            backup().recoverPendingRestore(),
            throwsA(isA<BackupException>()),
          );
          expect(await staged.readAsString(), 'legacy plaintext');
          expect(await foreign!.readAsString(), 'foreign');
          expect(
            await secure().readPendingBackupRestoreTransaction(),
            isNotNull,
          );
        }
      },
    );
  }

  test(
    'startup temporary plaintext cleanup refusal is observable and retryable',
    () async {
      final partition = Directory(
        p.join(temporaryRoot().path, 'tmp', 'unboundchat_backup', 'guest'),
      );
      await partition.create(recursive: true);
      final plaintext = File(p.join(partition.path, 'abandoned.sqlite'));
      await plaintext.writeAsString('abandoned plaintext');
      await expectLater(
        IOOverrides.runWithIOOverrides(
          () => backup().recoverPendingRestore(),
          _RestoreCleanupOverrides(partition.path),
        ),
        throwsA(isA<BackupException>()),
      );
      expect(await plaintext.readAsString(), 'abandoned plaintext');
      await backup().recoverPendingRestore();
      expect(await partition.exists(), isFalse);
    },
  );

  Future<String> fixture() async {
    final storage = WorkspaceStoragePaths(
      (await WorkspaceStoragePaths.forIdentity(
        database().localDataIdentity,
      )).root,
    );
    await DriftWorkspaceFileStore(
      database(),
      storage,
      legacyProjects: LegacyProjectMountBackend(ProjectRepository(database())),
    ).writeText(
      const WorkspaceScopeBinding(),
      WorkspacePath.parse('/home/staged.txt'),
      'portable source',
      actor: WorkspaceActor.user,
    );
    await insertTestConversation(database(), title: 'archive database');
    final created = await backup().createBackup(
      customPath: temporaryRoot().path,
      options: const BackupOptions(
        includeApiKeys: false,
        includeSettings: false,
      ),
    );
    expect(created.success, isTrue, reason: created.error);
    return created.filePath!;
  }

  Directory temporaryPartition(Directory device) =>
      Directory(p.join(device.path, 'tmp', 'unboundchat_backup', 'guest'));
  Future<void> expectOriginal() async {
    expect(
      (await database()
              .customSelect('SELECT title FROM conversations')
              .getSingle())
          .read<String>('title'),
      'original database',
    );
  }

  for (final fault in [
    'prepared-interruption',
    'source-corruption',
    'source-cleanup',
    'journal-write',
  ]) {
    test('durable restore source ownership: $fault', () async {
      final archive = await fixture();
      final device = Directory(
        p.join(temporaryRoot().path, 'source-stage-device'),
      );
      await destination(device, const LocalDataIdentity.guest(), null);
      await insertTestConversation(database(), title: 'original database');
      final partition = temporaryPartition(device);
      var reached = false;
      configure(
        (point) {
          if (point != BackupRestoreCrashPoint.prepared) return;
          reached = true;
          final app = Directory(p.join(device.path, 'support', 'unboundchat'));
          // Check exact app stages from the persisted record below as well.
          if (app.existsSync()) {
            expect(
              app
                  .listSync(recursive: true)
                  .whereType<Directory>()
                  .where(
                    (entry) =>
                        p.basename(entry.path).startsWith('.restore-stage-'),
                  ),
              isEmpty,
            );
          }
          expect(
            partition.listSync(recursive: true).whereType<File>(),
            isNotEmpty,
          );
          if (fault == 'prepared-interruption') {
            throw StateError('simulated journal boundary interruption');
          }
          if (fault == 'source-corruption') {
            final file = partition
                .listSync(recursive: true)
                .whereType<File>()
                .where(
                  (file) => p
                      .split(file.path)
                      .any((part) => part.startsWith('preflight-')),
                )
                .single;
            file.writeAsBytesSync(List.filled(file.lengthSync(), 0));
          }
        },
        fault == 'source-cleanup'
            ? (directory) async {
                if (p.basename(directory.path).startsWith('preflight-')) {
                  throw const FileSystemException(
                    'simulated source deletion refusal',
                  );
                }
                await directory.delete(recursive: true);
              }
            : null,
      );
      if (fault == 'journal-write') failJournalWrite();
      final result = await backup().restoreFromFile(filePath: archive);
      expect(result.success, isFalse, reason: fault);
      await expectOriginal();
      if (fault != 'journal-write') expect(reached, isTrue);
      final encoded = await secure().readPendingBackupRestoreTransaction();
      if (fault == 'prepared-interruption' || fault == 'source-cleanup') {
        expect(encoded, isNotNull);
        final journal = jsonDecode(encoded!) as Map<String, dynamic>;
        expect(journal['version'], 4);
        expect((journal['portability'] as Map)['state'], 'freshSanitized');
        expect(
          () => _legacyRestoreJournalHeader(encoded),
          throwsFormatException,
        );
        for (final asset in journal['assets'] as List) {
          expect(asset['sourceStage'], isA<String>());
          expect(await Directory(asset['stage'] as String).exists(), isFalse);
        }
        expect(
          partition.listSync(recursive: true).whereType<File>(),
          isNotEmpty,
        );
      } else {
        expect(encoded, isNull);
        expect(
          partition.existsSync()
              ? partition.listSync(recursive: true).whereType<File>()
              : <File>[],
          isEmpty,
        );
      }
      configure(null, null);
      await backup().recoverPendingRestore();
      expect(await secure().readPendingBackupRestoreTransaction(), isNull);
      expect(await partition.exists(), isFalse);
      await expectOriginal();
      final retried = await backup().restoreFromFile(filePath: archive);
      expect(retried.success, isTrue, reason: retried.error);
    });
  }

  for (final invalid in [
    'future-version',
    'missing-promises',
    'unpaired-media-phase',
  ]) {
    test('restore journal v4 fails closed for $invalid', () async {
      final archive = await fixture();
      final device = Directory(
        p.join(temporaryRoot().path, 'invalid-journal-device'),
      );
      await destination(device, const LocalDataIdentity.guest(), null);
      await insertTestConversation(database(), title: 'original database');
      configure((point) {
        if (point == BackupRestoreCrashPoint.prepared) {
          throw StateError('simulated journal interruption');
        }
      }, null);
      expect(
        (await backup().restoreFromFile(filePath: archive)).success,
        isFalse,
      );
      final encoded = (await secure().readPendingBackupRestoreTransaction())!;
      final journal = jsonDecode(encoded) as Map<String, dynamic>;
      expect(journal['version'], 4);
      expect((journal['portability'] as Map)['state'], 'freshSanitized');
      switch (invalid) {
        case 'future-version':
          journal['version'] = 5;
        case 'missing-promises':
          (journal['assets'] as List).last.remove('files');
        case 'unpaired-media-phase':
          journal['mediaPhase'] = 'committed';
      }
      final malformed = jsonEncode(journal);
      await secure().writePendingBackupRestoreTransaction(malformed);
      configure(null, null);
      await expectLater(
        backup().recoverPendingRestore(),
        throwsA(isA<BackupException>()),
      );
      expect(await secure().readPendingBackupRestoreTransaction(), malformed);
      expect(
        temporaryPartition(device).listSync(recursive: true).whereType<File>(),
        isNotEmpty,
      );
      await expectOriginal();
      await secure().writePendingBackupRestoreTransaction(encoded);
      await backup().recoverPendingRestore();
      expect(await secure().readPendingBackupRestoreTransaction(), isNull);
    });
  }

  _registerRestoreRecoveryLifecycleTests(
    database: database,
    backup: backup,
    temporaryRoot: temporaryRoot,
    secure: secure,
    destination: destination,
    fixture: fixture,
    hooks: hooks,
    holdJournalRead: holdJournalRead,
  );

  _registerInstallPlaintextFaultTests(
    database: database,
    backup: backup,
    temporaryRoot: temporaryRoot,
    destination: destination,
    configure: configure,
    setIdentity: setIdentity,
    secure: secure,
    fixture: fixture,
  );
}
