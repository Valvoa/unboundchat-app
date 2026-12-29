// SPDX-License-Identifier: MIT
part of 'backup_service_test.dart';

void _registerBackupSweepTests({
  required AppDatabase Function() database,
  required BackupService Function() backup,
  required Directory Function() temporaryRoot,
}) {
  const options = BackupOptions(includeApiKeys: false, includeSettings: false);

  Future<ExtractedBackup> extract(BackupResult result) async {
    expect(result.success, isTrue, reason: result.error);
    return BackupFileService().extractArchive(
      await BackupEncryptionService().extractBackupData(
        fileData: await File(result.filePath!).readAsBytes(),
      ),
    );
  }

  Future<void> attachment(String path) async {
    final conversation = await insertTestConversation(database());
    final message = await insertTestMessage(
      database(),
      conversationId: conversation.id,
    );
    await database().customStatement(
      "INSERT INTO attachments (message_id,file_path,file_name,type,file_size) "
      "VALUES (?,?,'file.bin','document',3)",
      [message.id, path],
    );
  }

  List<String> captureLogs() {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    return lines;
  }

  void logged(List<String> lines, String event) =>
      expect(lines.any((line) => line.contains('event=$event')), isTrue);

  Future<void> optionalSourceDenied(
    BackupResult result,
    List<String> lines,
    String kind,
  ) async {
    final captured = await extract(result);
    expect(
      kind == 'attachment' ? captured.attachments : captured.projectVaultFiles,
      isEmpty,
    );
    final warning = lines.singleWhere(
      (line) =>
          line.contains('event=${LogEvents.backupSourceSkippedDegraded.id}'),
    );
    expect(warning, contains('reason=linked_source'));
    expect(
      warning,
      contains(
        'sourceKind=${kind == 'attachment' ? 'attachment' : 'project_vault'}',
      ),
    );
    expect(warning, contains('count=1'));
    expect(warning, isNot(contains('outside-content-sentinel')));
  }

  Future<void> legacyAgent() async {
    final root = await AppDirectories.getAgentWorkspaceDirectory(
      'sweep-run',
      identity: database().localDataIdentity,
    );
    for (final name in ['current', 'revision']) {
      await File(p.join(root.path, name)).writeAsBytes([1, 2, 3]);
    }
    await database().customStatement(
      "INSERT INTO agent_runs (id,title,query,status,sync_id) "
      "VALUES (1,'run','query','completed','sweep-run')",
    );
    await database().customStatement(
      'INSERT INTO agent_workspace_files '
      '(id,run_id,file_path,file_name,kind,file_size) '
      "VALUES (1,1,?,'current','artifact',3)",
      [p.join(root.path, 'current')],
    );
    await database().customStatement(
      'INSERT INTO agent_artifact_revisions '
      '(id,workspace_file_id,run_id,revision_number,file_path,file_size) '
      'VALUES (1,1,1,1,?,3)',
      [p.join(root.path, 'revision')],
    );
  }

  test('sweep imc4u excludes legacy agent rows and bytes', () async {
    await legacyAgent();
    final result = await backup().createBackup(
      customPath: temporaryRoot().path,
      options: const BackupOptions(
        includeApiKeys: false,
        includeSettings: false,
        includeAttachments: false,
      ),
    );
    final extracted = await extract(result);
    expect(extracted.agentFiles, isEmpty);
    expect(extracted.manifest.agentFileHashes, isEmpty);
    final snapshot = File(p.join(temporaryRoot().path, 'excluded.sqlite'));
    await snapshot.writeAsBytes(extracted.databaseData);
    await AppDatabase.inspectFileReadOnly(snapshot, (candidate) async {
      for (final table in [
        'agent_workspace_files',
        'agent_artifact_revisions',
      ]) {
        expect(
          await candidate.customSelect('SELECT * FROM $table').get(),
          isEmpty,
        );
      }
    });
    // The source is unchanged, and strict restore accepts the excluded snapshot.
    expect(
      await database()
          .customSelect('SELECT * FROM agent_workspace_files')
          .get(),
      hasLength(1),
    );
    final restored = await backup().restoreFromFile(filePath: result.filePath!);
    expect(restored.success, isTrue, reason: restored.error);
  });

  test(
    'sweep dhuhj rejects missing promised attachment before restore',
    () async {
      final root = await AppDirectories.getAttachmentsDirectory(
        identity: database().localDataIdentity,
      );
      final source = File(p.join(root.path, 'promised.bin'));
      await source.writeAsBytes([7, 8, 9]);
      await attachment(source.path);
      final created = await backup().createBackup(
        customPath: temporaryRoot().path,
        options: options,
      );
      expect(created.success, isTrue, reason: created.error);
      final encryption = BackupEncryptionService();
      final zip = ZipDecoder().decodeBytes(
        await encryption.extractBackupData(
          fileData: await File(created.filePath!).readAsBytes(),
        ),
      );
      final damaged = Archive();
      for (final entry in zip.files) {
        if (!entry.name.startsWith('attachments/')) damaged.addFile(entry);
      }
      final path = File(
        p.join(temporaryRoot().path, 'missing-attachment.unboundbackup'),
      );
      await path.writeAsBytes(
        encryption.createUnencryptedBackup(
          archiveData: Uint8List.fromList(ZipEncoder().encode(damaged)),
        ),
      );
      final lines = captureLogs();
      final restored = await backup().restoreFromFile(filePath: path.path);
      expect(restored.success, isFalse);
      expect(restored.errorType, BackupErrorType.checksumMismatch);
      logged(lines, LogEvents.backupRestoreFailed.id);
      expect(await source.readAsBytes(), [7, 8, 9]);
    },
  );

  for (final kind in ['attachment', 'project', 'agent']) {
    test(
      'local backup accepts canonical Android-style app alias for $kind',
      () async {
        // Android's platform root and persisted paths may spell the same private
        // app directory differently (/data/data vs /data/user/0 after an update).
        final real = await Directory(
          p.join(temporaryRoot().path, 'real-app'),
        ).create();
        final alias = await Link(
          p.join(temporaryRoot().path, 'alias-app'),
        ).create(real.path);
        PathProviderPlatform.instance = _FakePathProviderPlatform(alias.path);
        AppDirectories.clearCache();
        final identity = database().localDataIdentity;
        final root = switch (kind) {
          'attachment' => await AppDirectories.getAttachmentsDirectory(
            identity: identity,
          ),
          'project' => await AppDirectories.getProjectVaultsDirectory(
            identity: identity,
          ),
          _ => await AppDirectories.getAgentWorkspaceDirectory(
            'sweep-run',
            identity: identity,
          ),
        };
        final source = File(p.join(root.path, 'retained.bin'));
        await source.writeAsBytes([4, 5, 6]);
        final persisted = await source.resolveSymbolicLinks();
        expect(persisted, isNot(source.path));
        if (kind == 'attachment') {
          await attachment(persisted);
        } else if (kind == 'project') {
          final project = await insertTestProject(database());
          await database().customStatement(
            'INSERT INTO project_files (project_id,file_path,file_name,kind,file_size) '
            "VALUES (?,?,'retained.bin','document',3)",
            [project.id, persisted],
          );
        } else {
          await legacyAgent();
          await database().customStatement(
            'UPDATE agent_workspace_files SET file_path=?',
            [persisted],
          );
          await database().customStatement(
            'UPDATE agent_artifact_revisions SET file_path=?',
            [persisted],
          );
        }
        // The ordinary Local destination, without a custom directory or picker.
        final created = await backup().createBackup(options: options);
        final extracted = await extract(created);
        final files = switch (kind) {
          'attachment' => extracted.attachments,
          'project' => extracted.projectVaultFiles,
          _ => extracted.agentFiles,
        };
        expect(files, isNotEmpty);
        expect(files.values, everyElement([4, 5, 6]));
        final destination = await AppDirectories.getBackupsDirectory(
          identity: identity,
        );
        expect(p.dirname(created.filePath!), destination.path);
        expect(
          await destination
              .list()
              .where((entry) => entry is Directory)
              .toList(),
          isEmpty,
        );
        // Rebased spelling must not turn a child link into owned data.
        final outside = File(
          p.join(temporaryRoot().path, 'outside-content-sentinel'),
        );
        await outside.writeAsBytes([9, 8, 7]);
        await source.delete();
        await Link(source.path).create(outside.path);
        final lines = captureLogs();
        final refused = await backup().createBackup(options: options);
        if (kind == 'agent') {
          expect(refused.success, isFalse);
          expect(refused.errorType, BackupErrorType.fileAccessDenied);
          final failure = lines.singleWhere(
            (line) => line.contains('event=backup.create.failed'),
          );
          expect(failure, contains('stage=agent_files'));
          expect(failure, isNot(contains('outside-content-sentinel')));
        } else {
          await optionalSourceDenied(refused, lines, kind);
        }
        expect(await outside.readAsBytes(), [9, 8, 7]);
      },
    );
  }

  for (final kind in ['attachment', 'project', 'agent']) {
    for (final linkedParent in [false, true]) {
      test('sweep zqmss refuses linked $kind parent=$linkedParent', () async {
        final outside = File(p.join(temporaryRoot().path, 'private.bin'));
        await outside.writeAsBytes([4, 5, 6]);
        final identity = database().localDataIdentity;
        final root = switch (kind) {
          'attachment' => await AppDirectories.getAttachmentsDirectory(
            identity: identity,
          ),
          'project' => await AppDirectories.getProjectVaultsDirectory(
            identity: identity,
          ),
          _ => await AppDirectories.getAgentWorkspaceDirectory(
            'sweep-run',
            identity: identity,
          ),
        };
        final path = linkedParent
            ? p.join(root.path, 'linked', 'private.bin')
            : p.join(root.path, 'linked.bin');
        if (linkedParent) {
          await Link(p.join(root.path, 'linked')).create(temporaryRoot().path);
        } else {
          await Link(path).create(outside.path);
        }
        if (kind == 'attachment') {
          await attachment(path);
        } else if (kind == 'project') {
          final project = await insertTestProject(database());
          await database().customStatement(
            'INSERT INTO project_files (project_id,file_path,file_name,kind,file_size) '
            "VALUES (?,?,'file.bin','document',3)",
            [project.id, path],
          );
        } else {
          await legacyAgent();
          await database().customStatement(
            'UPDATE agent_workspace_files SET file_path=?',
            [path],
          );
        }
        final lines = captureLogs();
        final result = await backup().createBackup(
          customPath: temporaryRoot().path,
          options: options,
        );
        if (kind == 'agent') {
          expect(result.success, isFalse);
          expect(result.errorType, BackupErrorType.fileAccessDenied);
          logged(lines, LogEvents.backupCreateFailed.id);
        } else {
          await optionalSourceDenied(result, lines, kind);
        }
        expect(await outside.readAsBytes(), [4, 5, 6]);
      });
    }
  }

  MockCloudProvider provider() {
    final provider = MockCloudProvider();
    when(() => provider.type).thenReturn(CloudProviderType.googleDrive);
    when(() => provider.displayName).thenReturn('Test Drive');
    return provider;
  }

  Future<File> unknown(MockCloudProvider provider) async {
    final file = File(p.join(temporaryRoot().path, 'attempt-A.bak'));
    await file.writeAsBytes([1, 2, 3]);
    when(
      () => provider.uploadBackupFile(
        fileName: any(named: 'fileName'),
        file: any(named: 'file'),
        onProgress: any(named: 'onProgress'),
      ),
    ).thenThrow(StateError('response lost'));
    final result = await backup().uploadBackup(
      filePath: file.path,
      provider: provider,
    );
    expect(result.errorType, BackupErrorType.cloudUploadOutcomeUnknown);
    when(() => provider.listBackups()).thenAnswer(
      (_) async => [
        CloudBackupInfo(
          id: 'landed-A',
          fileName: p.basename(file.path),
          createdAt: DateTime.utc(2026),
          fileSize: 3,
        ),
      ],
    );
    return file;
  }

  for (final sameFile in [false, true]) {
    test(
      'sweep aicjm direct upload adopts only requested file same=$sameFile',
      () async {
        final remote = provider();
        final a = await unknown(remote);
        final b = sameFile
            ? a
            : File(p.join(temporaryRoot().path, 'attempt-B.bak'));
        if (!sameFile) await b.writeAsBytes([4, 5, 6]);
        var uploads = 0;
        when(
          () => remote.uploadBackupFile(
            fileName: any(named: 'fileName'),
            file: any(named: 'file'),
            onProgress: any(named: 'onProgress'),
          ),
        ).thenAnswer((invocation) async {
          uploads++;
          expect((invocation.namedArguments[#file] as File).path, b.path);
          return 'landed-B';
        });
        final result = await backup().uploadBackup(
          filePath: b.path,
          provider: remote,
          deleteLocalAfterUpload: false,
        );
        expect(result.success, isTrue, reason: result.error);
        expect(result.cloudFileId, sameFile ? 'landed-A' : 'landed-B');
        expect(uploads, sameFile ? 0 : 1);
      },
    );
  }

  test(
    'sweep aicjm same-name same-size replacement is still uploaded',
    () async {
      final remote = provider();
      final file = await unknown(remote);
      await file.writeAsBytes([7, 8, 9]);
      var uploads = 0;
      when(
        () => remote.uploadBackupFile(
          fileName: any(named: 'fileName'),
          file: any(named: 'file'),
          onProgress: any(named: 'onProgress'),
        ),
      ).thenAnswer((_) async {
        uploads++;
        return 'replacement';
      });
      final result = await backup().uploadBackup(
        filePath: file.path,
        provider: remote,
        deleteLocalAfterUpload: false,
      );
      expect(result.success, isTrue, reason: result.error);
      expect(result.cloudFileId, 'replacement');
      expect(uploads, 1);
    },
  );

  for (final metadata in [null, 'invalid', 17]) {
    test(
      'sweep aicjm unavailable source identity prevents duplicate metadata=$metadata',
      () async {
        final remote = provider();
        final file = await unknown(remote);
        final preferences = await SharedPreferences.getInstance();
        final key = BackupService.unknownUploadReconciliationPreferenceKey(
          database().localDataIdentity,
          remote.type,
        );
        final record =
            jsonDecode(preferences.getString(key)!) as Map<String, dynamic>;
        if (metadata == null) {
          record.remove('sourceSha256');
        } else {
          record['sourceSha256'] = metadata;
        }
        await preferences.setString(key, jsonEncode(record));
        final lines = captureLogs();
        final result = await backup().uploadBackup(
          filePath: file.path,
          provider: remote,
        );
        expect(result.errorType, BackupErrorType.cloudUploadOutcomeUnknown);
        logged(lines, LogEvents.backupUploadReconciliationBlocked.id);
        expect(
          lines.where(
            (line) => line.contains(
              'event=${LogEvents.backupUploadReconciliationBlocked.id}',
            ),
          ),
          everyElement(
            contains('errorCode=backup_cloud_upload_outcome_unknown'),
          ),
        );
        expect(
          await backup().readUnknownUploadReconciliation(remote.type),
          isNotNull,
        );
      },
    );
  }

  for (final many in [false, true]) {
    test(
      'sweep n9cq5 reconciled remote also creates local many=$many',
      () async {
        final remote = provider();
        await unknown(remote);
        final destination = p.join(temporaryRoot().path, 'selected-local');
        final result = many
            ? await backup().createAndUploadBackupToProviders(
                providers: [remote],
                keepLocal: true,
                customPath: destination,
                options: options,
              )
            : await backup().createAndUploadBackup(
                provider: remote,
                keepLocal: true,
                customPath: destination,
                options: options,
              );
        expect(result.success, isTrue, reason: result.error);
        expect(result.remoteFileIds, {
          CloudProviderType.googleDrive: 'landed-A',
        });
        expect(result.filePath, isNotNull);
        expect(p.isWithin(destination, result.filePath!), isTrue);
        await extract(result);
      },
    );
  }

  for (final many in [false, true]) {
    test(
      'sweep n9cq5 local failure prevents aggregate success many=$many',
      () async {
        final remote = provider();
        await unknown(remote);
        final destination = File(p.join(temporaryRoot().path, 'blocked-local'));
        await destination.writeAsString('occupied');
        final lines = captureLogs();
        final result = many
            ? await backup().createAndUploadBackupToProviders(
                providers: [remote],
                keepLocal: true,
                customPath: destination.path,
                options: options,
              )
            : await backup().createAndUploadBackup(
                provider: remote,
                keepLocal: true,
                customPath: destination.path,
                options: options,
              );
        expect(result.success, isFalse);
        expect(result.remoteFileIds, {
          CloudProviderType.googleDrive: 'landed-A',
        });
        logged(lines, LogEvents.backupCreateFailed.id);
      },
    );
  }

  test(
    'sweep 96wc7 retry waits for cancelled publication settlement',
    () async {
      final remote = provider();
      final file = File(p.join(temporaryRoot().path, 'slow-upload.bak'));
      await file.writeAsBytes([1, 2, 3]);
      final dispatched = Completer<void>();
      final settled = Completer<String>();
      addTearDown(() async {
        if (!settled.isCompleted) settled.complete('late-A');
        await Future<void>.delayed(Duration.zero);
      });
      var uploads = 0;
      when(
        () => remote.uploadBackupFile(
          fileName: any(named: 'fileName'),
          file: any(named: 'file'),
          onProgress: any(named: 'onProgress'),
        ),
      ).thenAnswer((_) {
        uploads++;
        if (!dispatched.isCompleted) dispatched.complete();
        return uploads == 1 ? settled.future : Future.value('duplicate');
      });
      when(() => remote.listBackups()).thenAnswer((_) async => []);
      final token = BackupCancellationToken();
      final pending = backup().uploadBackup(
        filePath: file.path,
        provider: remote,
        cancellationToken: token,
      );
      await dispatched.future;
      token.cancel();
      await expectLater(
        pending.timeout(const Duration(milliseconds: 100)),
        throwsA(isA<TimeoutException>()),
      );
      await expectLater(
        backup().createAndUploadBackupToProviders(providers: [remote]),
        throwsA(isA<BackupRunLockBusy>()),
      );
      expect(uploads, 1);
      final lines = captureLogs();
      settled.complete('late-A');
      final cancelled = await pending;
      expect(cancelled.errorType, BackupErrorType.cloudUploadOutcomeUnknown);
      logged(lines, LogEvents.backupUploadOutcomeUnknownDegraded.id);
      when(() => remote.listBackups()).thenAnswer(
        (_) async => [
          CloudBackupInfo(
            id: 'late-A',
            fileName: p.basename(file.path),
            createdAt: DateTime.utc(2026),
            fileSize: 3,
          ),
        ],
      );
      final after = await backup().createAndUploadBackupToProviders(
        providers: [remote],
      );
      expect(after.success, isTrue, reason: after.error);
      expect(after.cloudFileId, 'late-A');
      expect(uploads, 1);
    },
  );
}
