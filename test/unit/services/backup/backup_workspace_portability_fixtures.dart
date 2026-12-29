// SPDX-License-Identifier: MIT
part of 'backup_service_test.dart';

void _registerWorkspaceBackupTests({
  required AppDatabase Function() database,
  required BackupService Function() backup,
  required Directory Function() temporaryRoot,
  required Future<void> Function(
    Directory,
    LocalDataIdentity,
    void Function(BackupRestoreCrashPoint)?,
  )
  destination,
  required Future<WorkspaceFileStore> Function() rehydratedWorkspace,
}) {
  DriftWorkspaceFileStore store(
    AppDatabase db,
    WorkspaceStoragePaths storage,
  ) => DriftWorkspaceFileStore(
    db,
    storage,
    legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
  );

  _registerWorkspaceDiskFullTest(
    database: database,
    backup: backup,
    temporaryRoot: temporaryRoot,
    destination: destination,
    store: store,
  );

  for (final (files, chats) in [(true, true), (false, true), (true, false)]) {
    test('portable tool cache exclusion files=$files chats=$chats', () async {
      final db = database();
      final sourceApp = await AppDirectories.getAppDataDirectory();
      final source = WorkspaceStoragePaths(
        (await WorkspaceStoragePaths.forIdentity(db.localDataIdentity)).root,
      );
      final writer = store(db, source);
      final chat = await insertTestConversation(db);
      final scope = WorkspaceScopeBinding(conversationId: chat.id);
      const privateBytes = 'private-only cache bytes';
      const sharedBytes = 'bytes shared with an ordinary file';
      const rowCanary = 'TOOL_CACHE_ROW_CONTENT_CANARY';
      const sessionCanary = 'LOCAL_SESSION_CONTENT_CANARY';
      const marker = 'tool-cache-11111111-1111-4111-8111-111111111111.blob';
      const otherMarker =
          'tool-cache-22222222-2222-4222-8222-222222222222.blob';
      final cachePath = WorkspacePath.parse('/chat/cache/copy.txt');
      final ordinaryPath = WorkspacePath.parse('/chat/cache/ordinary.txt');
      final sharedPath = WorkspacePath.parse('/chat/cache/shared.txt');
      for (final (path, content) in [
        (cachePath, privateBytes),
        (cachePath, sharedBytes),
        (ordinaryPath, 'ordinary document'),
        (sharedPath, sharedBytes),
      ]) {
        await writer.writeText(
          scope,
          path,
          content,
          actor: WorkspaceActor.user,
        );
      }

      Future<WorkspaceFile> head(WorkspacePath path) => (db.select(
        db.workspaceFiles,
      )..where((row) => row.path.equals(path.relative))).getSingle();

      Future<List<WorkspaceFileRevision>> revisions(WorkspaceFile file) =>
          (db.select(
            db.workspaceFileRevisions,
          )..where((row) => row.fileId.equals(file.id))).get();

      Future<void> moveRevision(
        WorkspaceFile file,
        WorkspaceFileRevision revision,
        String locator,
      ) async {
        final target = File(source.absolute(locator));
        await target.parent.create(recursive: true);
        await File(source.absolute(revision.storagePath)).rename(target.path);
        await db.customStatement(
          'UPDATE workspace_file_revisions SET storage_path=? WHERE id=?',
          [locator, revision.id],
        );
        if (revision.revisionNumber == file.currentRevision) {
          await db.customStatement(
            'UPDATE workspace_files SET storage_path=? WHERE id=?',
            [locator, file.id],
          );
        }
      }

      final cache = await head(cachePath);
      final cacheRevisions = await revisions(cache);
      final cacheLocators = [
        p.join(cache.fileUuid, marker),
        p.join(cache.fileUuid, otherMarker),
      ];
      for (final revision in cacheRevisions) {
        await moveRevision(
          cache,
          revision,
          cacheLocators[revision.revisionNumber - 1],
        );
      }
      final ordinary = await head(ordinaryPath);
      final ordinaryRevisions = await revisions(ordinary);
      // The exact marker shape alone grants no authority over another file.
      const ordinaryMarker =
          'tool-cache-33333333-3333-4333-8333-333333333333.blob';
      final ordinaryLocator = p.join(cache.fileUuid, ordinaryMarker);
      await moveRevision(ordinary, ordinaryRevisions.single, ordinaryLocator);
      final shared = await head(sharedPath);
      final sharedRevisions = await revisions(shared);
      await db.customStatement(
        "UPDATE workspace_files SET sync_disposition='localOnly', sync_id=NULL, "
        'pending_sync=0, metadata=? WHERE id=?',
        [
          jsonEncode({'label': rowCanary}),
          cache.id,
        ],
      );
      await db.customStatement(
        "UPDATE workspace_files SET sync_disposition='localOnly', metadata=? "
        'WHERE id=?',
        [
          jsonEncode({'label': p.join(ordinary.fileUuid, ordinaryMarker)}),
          ordinary.id,
        ],
      );
      await db.customStatement(
        'INSERT INTO agent_sessions (session_uuid,kind,conversation_id,state_json) '
        "VALUES ('44444444-4444-4444-8444-444444444444','chat',?,?)",
        [
          chat.id,
          jsonEncode({'label': sessionCanary}),
        ],
      );

      final created = await backup().createBackup(
        customPath: temporaryRoot().path,
        options: BackupOptions(
          includeConversations: chats,
          includeAttachments: files,
          includeSettings: false,
          includeApiKeys: false,
        ),
      );
      expect(created.success, isTrue, reason: created.error);
      final extracted = await BackupFileService().extractArchive(
        await BackupEncryptionService().extractBackupData(
          fileData: await File(created.filePath!).readAsBytes(),
        ),
      );
      final promises = extracted.manifest.workspaceFiles;
      expect(promises, isNot(contains('file-${cache.id}')));
      for (final revision in cacheRevisions) {
        expect(promises, isNot(contains('revision-${revision.id}')));
      }
      final sqliteBytes = latin1.decode(extracted.databaseData);
      for (final canary in [marker, otherMarker, rowCanary, sessionCanary]) {
        expect(sqliteBytes, isNot(contains(canary)));
      }
      expect(await head(cachePath), isNotNull);
      expect(await revisions(cache), hasLength(2));
      expect(
        utf8.decode(await writer.readRevision(scope, cachePath, 1)),
        privateBytes,
      );
      expect(
        utf8.decode(await writer.readBytes(scope, cachePath)),
        sharedBytes,
      );

      final sharedDigest = sha256.convert(utf8.encode(sharedBytes)).toString();
      final ordinaryDigest = sha256
          .convert(utf8.encode('ordinary document'))
          .toString();
      expect(
        extracted.workspaceFiles.keys,
        unorderedEquals(
          files && chats ? [ordinaryDigest, sharedDigest] : <String>[],
        ),
      );
      if (!chats) {
        expect(promises, isEmpty);
        return;
      }
      for (final (file, revision, digest) in [
        (ordinary, ordinaryRevisions.single, ordinaryDigest),
        (shared, sharedRevisions.single, sharedDigest),
      ]) {
        expect(promises['file-${file.id}']!.digest, files ? digest : isNull);
        expect(
          promises['revision-${revision.id}']!.digest,
          files ? digest : isNull,
        );
      }
      if (!files) return;

      final target = Directory(
        p.join(temporaryRoot().path, 'cache-destination'),
      );
      final identity = LocalDataIdentity.authenticated('cache-destination');
      await destination(target, identity, null);
      await sourceApp.delete(recursive: true);
      final restored = await backup().restoreFromFile(
        filePath: created.filePath!,
      );
      expect(restored.success, isTrue, reason: restored.error);
      await destination(target, identity, null);
      await backup().recoverPendingRestore();
      final reader = await rehydratedWorkspace();
      expect(await reader.stat(scope, cachePath), isNull);
      expect(
        utf8.decode(await reader.readBytes(scope, ordinaryPath)),
        'ordinary document',
      );
      expect(
        utf8.decode(await reader.readBytes(scope, sharedPath)),
        sharedBytes,
      );
      final restoredOrdinary = await (database().select(
        database().workspaceFiles,
      )..where((row) => row.id.equals(ordinary.id))).getSingle();
      expect(p.split(restoredOrdinary.storagePath).take(2), [
        ordinary.fileUuid,
        'restored',
      ]);
      final recaptured = await backup().createBackup(
        customPath: temporaryRoot().path,
        options: const BackupOptions(
          includeSettings: false,
          includeApiKeys: false,
        ),
      );
      expect(recaptured.success, isTrue, reason: recaptured.error);
      expect(
        recaptured.manifest!.workspaceFiles['file-${ordinary.id}']!.digest,
        ordinaryDigest,
      );
    });
  }

  for (final missingOld in [false, true]) {
    test(
      'portable repair state preserves readable history missingOld=$missingOld',
      () async {
        final db = database();
        final sourceApp = await AppDirectories.getAppDataDirectory();
        final source = WorkspaceStoragePaths(
          (await WorkspaceStoragePaths.forIdentity(db.localDataIdentity)).root,
        );
        const binding = WorkspaceScopeBinding();
        final path = WorkspacePath.parse('/home/repair.md');
        final writer = store(db, source);
        final capturedSourceReader = await rehydratedWorkspace();
        await writer.writeText(
          binding,
          path,
          'Retained old bytes',
          actor: WorkspaceActor.user,
        );
        await writer.writeText(
          binding,
          path,
          'Missing current bytes',
          actor: WorkspaceActor.user,
        );
        final current = await db
            .customSelect('SELECT id,storage_path FROM workspace_files')
            .getSingle();
        await File(
          source.absolute(current.read<String>('storage_path')),
        ).delete();
        await db.customStatement(
          "UPDATE workspace_files SET sync_disposition='repairRequired' WHERE id=?",
          [current.read<int>('id')],
        );
        if (missingOld) {
          final old = await db
              .customSelect(
                'SELECT storage_path FROM workspace_file_revisions WHERE revision_number=1',
              )
              .getSingle();
          await File(
            source.absolute(old.read<String>('storage_path')),
          ).delete();
        }
        final created = await backup().createBackup(
          customPath: temporaryRoot().path,
          options: const BackupOptions(
            includeApiKeys: false,
            includeSettings: false,
          ),
        );
        expect(created.success, !missingOld, reason: created.error);
        if (missingOld) return;
        final extracted = await BackupFileService().extractArchive(
          await BackupEncryptionService().extractBackupData(
            fileData: await File(created.filePath!).readAsBytes(),
          ),
        );
        expect(extracted.manifest.workspaceFiles['file-1']!.digest, isNull);
        expect(extracted.manifest.workspaceFiles['revision-2']!.digest, isNull);
        expect(
          extracted.manifest.workspaceFiles['revision-1']!.digest,
          isNotNull,
        );
        final target = Directory(
          p.join(temporaryRoot().path, 'repair-clean-device'),
        );
        final identity = LocalDataIdentity.authenticated('repair-destination');
        await destination(target, identity, null);
        await expectLater(
          capturedSourceReader.readBytes(binding, path),
          throwsA(isA<LocalDataWorkAdmissionException>()),
        );
        await sourceApp.delete(recursive: true);
        final restored = await backup().restoreFromFile(
          filePath: created.filePath!,
        );
        expect(restored.success, isTrue, reason: restored.error);
        await destination(target, identity, null);
        await backup().recoverPendingRestore();
        // Resolve through the public provider after the destination graph is
        // rebuilt; an unowned forIdentity root deliberately cannot do work.
        final reader = await rehydratedWorkspace();
        final retained = await database()
            .customSelect(
              'SELECT sync_disposition,pending_sync,sync_id,extracted_text FROM workspace_files',
            )
            .getSingle();
        expect(retained.read<String>('sync_disposition'), 'repairRequired');
        expect(retained.read<int>('pending_sync'), 0);
        expect(retained.read<String?>('sync_id'), isNull);
        expect(retained.read<String?>('extracted_text'), isNull);
        await expectLater(
          reader.readBytes(binding, path),
          throwsA(
            isA<WorkspaceException>().having(
              (error) => error.errorCode,
              'errorCode',
              AppErrorCode.workspaceNotFound,
            ),
          ),
        );
        expect(
          utf8.decode(await reader.readRevision(binding, path, 1)),
          'Retained old bytes',
        );
        await expectLater(
          reader.readRevision(binding, path, 2),
          throwsA(
            isA<WorkspaceException>().having(
              (error) => error.errorCode,
              'errorCode',
              AppErrorCode.workspaceNotFound,
            ),
          ),
        );
        final recaptured = await backup().createBackup(
          customPath: temporaryRoot().path,
          options: const BackupOptions(
            includeApiKeys: false,
            includeSettings: false,
          ),
        );
        expect(recaptured.success, isTrue, reason: recaptured.error);
        expect(recaptured.manifest!.workspaceFiles['file-1']!.digest, isNull);
        expect(
          recaptured.manifest!.workspaceFiles['revision-2']!.digest,
          isNull,
        );
        expect(
          recaptured.manifest!.workspaceFiles['revision-1']!.digest,
          isNotNull,
        );
      },
    );
  }

  for (final revision in [1, 2]) {
    for (final corrupt in [false, true]) {
      test(
        'portable workspace promised bytes fail revision=$revision corrupt=$corrupt',
        () async {
          final storage = WorkspaceStoragePaths(
            (await WorkspaceStoragePaths.forIdentity(
              database().localDataIdentity,
            )).root,
          );
          final writer = store(database(), storage);
          const scope = WorkspaceScopeBinding();
          final path = WorkspacePath.parse('/home/promised.txt');
          for (final text in ['old bytes', 'new bytes']) {
            await writer.writeText(
              scope,
              path,
              text,
              actor: WorkspaceActor.user,
            );
          }
          final row = await database()
              .customSelect(
                'SELECT storage_path FROM workspace_file_revisions WHERE revision_number=?',
                variables: [Variable(revision)],
              )
              .getSingle();
          final file = File(storage.absolute(row.read<String>('storage_path')));
          if (corrupt) {
            // Equal length forces validation of the retained digest as well.
            await file.writeAsString('bad bytes');
          } else {
            await file.delete();
          }
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final result = await backup().createBackup(
            customPath: temporaryRoot().path,
            options: const BackupOptions(
              includeApiKeys: false,
              includeSettings: false,
            ),
          );
          expect(result.success, isFalse);
          expect(
            lines.any(
              (line) =>
                  line.contains('event=${LogEvents.backupCreateFailed.id}'),
            ),
            isTrue,
          );
        },
      );
    }
  }

  for (final attack in ['traversal', 'file-link', 'root-link']) {
    test(
      'portable workspace capture rejects $attack across ownership roots',
      () async {
        final storage = await WorkspaceStoragePaths.forIdentity(
          database().localDataIdentity,
        );
        await storage.root.create(recursive: true);
        final private = File(
          p.join(temporaryRoot().path, 'other-owner', 'private.blob'),
        );
        await private.parent.create(recursive: true);
        await private.writeAsString('private');
        String locator;
        if (attack == 'traversal') {
          locator = p.relative(private.path, from: storage.root.path);
        } else if (attack == 'root-link') {
          await storage.root.delete();
          await Link(storage.root.path).create(private.parent.path);
          locator = p.basename(private.path);
        } else {
          locator = 'linked.blob';
          await Link(p.join(storage.root.path, locator)).create(private.path);
        }
        await database().customStatement(
          "INSERT INTO workspace_files (file_uuid,scope,path,name,kind,size_bytes,storage_path,origin) VALUES ('44444444-4444-4444-8444-444444444444','home','private.txt','private.txt','document',7,?,'user')",
          [locator],
        );
        final result = await backup().createBackup(
          customPath: temporaryRoot().path,
        );
        expect(result.success, isFalse);
        expect(await private.readAsString(), 'private');
      },
    );
  }

  for (final failure in [
    'missing-blob',
    'corrupt-blob',
    'missing-row-promise',
    'missing-inventory',
    'corrupt-length',
    'publication-failure',
    'prepared-crash',
    'assets-crash',
    'installed-crash',
    'legacy-archive',
  ]) {
    test('portable workspace restore preserves owned data: $failure', () async {
      final source = WorkspaceStoragePaths(
        (await WorkspaceStoragePaths.forIdentity(
          database().localDataIdentity,
        )).root,
      );
      final path = WorkspacePath.parse('/home/portable.txt');
      const scope = WorkspaceScopeBinding();
      final writer = store(database(), source);
      await writer.writeText(
        scope,
        path,
        'source old',
        actor: WorkspaceActor.user,
      );
      final sourceUuid =
          (await database()
                  .customSelect('SELECT file_uuid FROM workspace_files')
                  .getSingle())
              .read<String>('file_uuid');
      await writer.writeText(
        scope,
        path,
        'source current',
        actor: WorkspaceActor.user,
      );
      final created = await backup().createBackup(
        customPath: temporaryRoot().path,
        options: const BackupOptions(
          includeApiKeys: false,
          includeSettings: false,
        ),
      );
      expect(created.success, isTrue, reason: created.error);
      final archiveData = await BackupEncryptionService().extractBackupData(
        fileData: await File(created.filePath!).readAsBytes(),
      );
      final original = ZipDecoder().decodeBytes(archiveData);
      final manifest =
          jsonDecode(
                utf8.decode(
                  original.findFile('manifest.json')!.content as List<int>,
                ),
              )
              as Map<String, dynamic>;
      if (failure == 'missing-row-promise') {
        (manifest['workspace_files'] as Map).remove('file-1');
      }
      if (failure == 'legacy-archive') {
        manifest['version'] = 4;
        manifest.remove('workspace_files');
      }
      if (failure == 'missing-inventory') manifest.remove('workspace_files');
      if (failure == 'corrupt-length') {
        ((manifest['workspace_files'] as Map)['file-1'] as Map)['size'] = 1;
      }
      final modified = Archive();
      var changedBlob = false;
      for (final file in original.files) {
        final workspace = file.name.startsWith('workspace_v2/');
        if (failure == 'legacy-archive' && workspace) continue;
        if (failure == 'missing-blob' && workspace && !changedBlob) {
          changedBlob = true;
          continue;
        }
        final bytes = file.name == 'manifest.json'
            ? utf8.encode(jsonEncode(manifest))
            : failure == 'corrupt-blob' && workspace && !changedBlob
            ? List<int>.filled(file.size, 0)
            : file.content as List<int>;
        if (workspace) changedBlob = true;
        modified.addFile(
          ArchiveFile.noCompress(file.name, bytes.length, bytes),
        );
      }
      final fixture = File(
        p.join(temporaryRoot().path, 'workspace-fault.unboundbackup'),
      );
      await fixture.writeAsBytes(
        BackupEncryptionService().createUnencryptedBackup(
          archiveData: Uint8List.fromList(ZipEncoder().encode(modified)),
        ),
      );
      final targetDevice = Directory(
        p.join(temporaryRoot().path, 'target-device'),
      );
      const identity = LocalDataIdentity.guest();
      WorkspaceStoragePaths? target;
      final point =
          failure == 'prepared-crash' || failure == 'publication-failure'
          ? BackupRestoreCrashPoint.prepared
          : failure == 'assets-crash'
          ? BackupRestoreCrashPoint.assetsActivated
          : failure == 'installed-crash'
          ? BackupRestoreCrashPoint.databaseInstalled
          : null;
      var hit = false;
      await destination(
        targetDevice,
        identity,
        point == null
            ? null
            : (observed) {
                if (observed != point) return;
                hit = true;
                if (failure == 'publication-failure') {
                  File(
                    p.join(target!.root.path, sourceUuid, 'restored'),
                  ).writeAsStringSync('cannot create publication parent');
                } else {
                  throw StateError('simulated workspace restore interruption');
                }
              },
      );
      target = WorkspaceStoragePaths(
        (await WorkspaceStoragePaths.forIdentity(identity)).root,
      );
      await store(database(), target).writeText(
        scope,
        path,
        'destination current',
        actor: WorkspaceActor.user,
      );
      final result = await backup().restoreFromFile(filePath: fixture.path);
      expect(result.success, failure == 'legacy-archive', reason: result.error);
      if (point != null) expect(hit, isTrue);
      await destination(targetDevice, identity, null);
      await backup().recoverPendingRestore();
      final reader = await rehydratedWorkspace();
      if (failure == 'legacy-archive') {
        final current = await database()
            .customSelect(
              'SELECT storage_path,extracted_text FROM workspace_files',
            )
            .getSingle();
        expect(
          current.read<String>('storage_path'),
          contains('${p.separator}restored${p.separator}'),
        );
        expect(current.read<String?>('extracted_text'), isNull);
        await expectLater(
          reader.readBytes(scope, path),
          throwsA(
            isA<WorkspaceException>().having(
              (error) => error.errorCode,
              'errorCode',
              AppErrorCode.workspaceNotFound,
            ),
          ),
        );
        final recaptured = await backup().createBackup(
          customPath: temporaryRoot().path,
          options: const BackupOptions(
            includeApiKeys: false,
            includeSettings: false,
          ),
        );
        expect(recaptured.success, isTrue, reason: recaptured.error);
        expect(
          recaptured.manifest!.workspaceFiles.values.every(
            (entry) => entry.digest == null,
          ),
          isTrue,
        );
      } else {
        expect(
          utf8.decode(await reader.readBytes(scope, path)),
          'destination current',
        );
        expect(
          utf8.decode(await reader.readRevision(scope, path, 1)),
          'destination current',
        );
        final stage = target.root
            .listSync(recursive: true)
            .whereType<Directory>()
            .where(
              (directory) =>
                  p.basename(directory.path).startsWith('.restore-stage-'),
            );
        expect(stage, isEmpty);
      }
    });
  }

  for (final includeFiles in [true, false]) {
    for (final includeChats in [true, false]) {
      test(
        'portable workspace clean device files=$includeFiles chats=$includeChats',
        () async {
          final db = database();
          final sourceApp = await AppDirectories.getAppDataDirectory();
          final source = WorkspaceStoragePaths(
            (await WorkspaceStoragePaths.forIdentity(
              db.localDataIdentity,
            )).root,
          );
          final writer = store(db, source);
          final project = await insertTestProject(db);
          final chat = await insertTestConversation(db);
          await db.customStatement(
            "INSERT INTO app_data_migrations (migration_key,status) VALUES ('workspace_project_files_v1','completed')",
          );
          final scope = WorkspaceScopeBinding(
            projectId: project.id,
            conversationId: chat.id,
          );
          final expected = <String, List<String>>{
            '/home/home.txt': ['home-1', 'home-2'],
            '/chat/chat.txt': ['chat-1', 'chat-2'],
            '/project/native.txt': ['project-1', 'project-2'],
            '/home/synced.txt': ['sync-1', 'sync-2'],
            '/home/no-history.txt': ['forgotten', 'retained'],
            '/home/equal-a.txt': ['shared-old', 'shared-current'],
            '/home/equal-b.txt': ['shared-old', 'shared-current'],
          };
          for (final entry in expected.entries) {
            for (final text in entry.value) {
              await writer.writeText(
                scope,
                WorkspacePath.parse(entry.key),
                text,
                actor: entry.key.contains('synced')
                    ? WorkspaceActor.sync
                    : WorkspaceActor.user,
              );
            }
          }
          await writer.forgetOlderRevisions(
            scope,
            WorkspacePath.parse('/home/no-history.txt'),
          );
          // A already-mapped v58 pointer has independent current/revision rows.
          final oldRoot = await AppDirectories.getProjectVaultsDirectory(
            identity: db.localDataIdentity,
          );
          final oldPaths = <String>[];
          for (var revision = 1; revision <= 2; revision++) {
            final old = File(p.join(oldRoot.path, 'mapped-$revision.txt'));
            await old.writeAsString('legacy-$revision');
            oldPaths.add(old.path);
          }
          await db.customStatement(
            'INSERT INTO project_files (project_id,file_path,file_name,kind,file_size,current_revision) VALUES (?,?,?,\'document\',8,2)',
            [project.id, oldPaths.last, 'legacy.txt'],
          );
          for (var revision = 1; revision <= 2; revision++) {
            await db.customStatement(
              'INSERT INTO project_file_revisions (project_file_id,revision_number,file_path,file_size) VALUES (1,?,?,8)',
              [revision, oldPaths[revision - 1]],
            );
          }
          await db.customStatement(
            "INSERT INTO workspace_files (file_uuid,scope,project_id,path,name,kind,size_bytes,storage_path,origin,current_revision,legacy_project_file_id) VALUES ('44444444-4444-4444-8444-444444444444','project',?,'legacy.txt','legacy.txt','document',8,?,'migration',2,1)",
            [project.id, oldPaths.last],
          );
          final mapped = await db
              .customSelect(
                "SELECT id FROM workspace_files WHERE path='legacy.txt'",
              )
              .getSingle();
          for (var revision = 1; revision <= 2; revision++) {
            await db.customStatement(
              "INSERT INTO workspace_file_revisions (file_id,revision_number,storage_path,size_bytes,actor,legacy_project_file_revision_id) VALUES (?,?,?,8,'migration',?)",
              [
                mapped.read<int>('id'),
                revision,
                oldPaths[revision - 1],
                revision,
              ],
            );
          }
          expected['/project/legacy.txt'] = ['legacy-1', 'legacy-2'];
          final passphrase = includeFiles && includeChats
              ? 'portable-passphrase'
              : null;
          final created = await backup().createBackup(
            securityKey: passphrase,
            customPath: temporaryRoot().path,
            options: BackupOptions(
              includeAttachments: includeFiles,
              includeConversations: includeChats,
              includeApiKeys: false,
              includeSettings: false,
            ),
          );
          expect(created.success, isTrue, reason: created.error);
          final envelope = await File(created.filePath!).readAsBytes();
          final archive = await BackupEncryptionService().extractBackupData(
            fileData: envelope,
            securityKey: passphrase,
          );
          final extracted = await BackupFileService().extractArchive(archive);
          expect(extracted.workspaceFiles.isNotEmpty, includeFiles);
          expect(
            extracted.workspaceFiles.values.any(
              (bytes) => utf8.decode(bytes) == 'forgotten',
            ),
            isFalse,
          );
          if (!includeFiles) {
            expect(
              extracted.manifest.workspaceFiles.values.every(
                (entry) => entry.digest == null,
              ),
              isTrue,
            );
          }

          final targetDevice = Directory(
            p.join(temporaryRoot().path, 'clean-device'),
          );
          final identity = LocalDataIdentity.authenticated(
            'portable-destination',
          );
          await destination(targetDevice, identity, null);
          await insertTestConversation(
            database(),
            title: 'destination before restore',
          );
          await sourceApp.delete(recursive: true);
          final restored = await backup().restoreFromFile(
            filePath: created.filePath!,
            securityKey: passphrase,
          );
          expect(restored.success, isTrue, reason: restored.error);
          await destination(targetDevice, identity, null);
          await backup().recoverPendingRestore();
          final reader = await rehydratedWorkspace();
          final restoredStore = reader as DriftWorkspaceFileStore;
          final targetStorage = restoredStore.storage;
          for (final entry in expected.entries) {
            final path = WorkspacePath.parse(entry.key);
            if (!includeChats && path.mount == WorkspaceMount.chat) {
              expect(await reader.stat(scope, path), isNull);
              continue;
            }
            final current = await database()
                .customSelect(
                  'SELECT storage_path,extracted_text FROM workspace_files WHERE path=? AND scope=?',
                  variables: [
                    Variable(path.relative),
                    Variable(path.mount.name),
                  ],
                )
                .getSingle();
            expect(p.isAbsolute(current.read<String>('storage_path')), isFalse);
            expect(
              current.read<String>('storage_path'),
              contains('${p.separator}restored${p.separator}'),
            );
            if (includeFiles) {
              expect(
                utf8.decode(await reader.readBytes(scope, path)),
                entry.value.last,
              );
              for (var revision = 1; revision <= 2; revision++) {
                if (path.name == 'no-history.txt' && revision == 1) {
                  await expectLater(
                    reader.readRevision(scope, path, revision),
                    throwsA(isA<WorkspaceException>()),
                  );
                } else {
                  expect(
                    utf8.decode(
                      await reader.readRevision(scope, path, revision),
                    ),
                    entry.value[revision - 1],
                  );
                }
              }
            } else {
              expect(current.read<String?>('extracted_text'), isNull);
              await expectLater(
                reader.readBytes(scope, path),
                throwsA(
                  isA<WorkspaceException>().having(
                    (error) => error.errorCode,
                    'errorCode',
                    AppErrorCode.workspaceNotFound,
                  ),
                ),
              );
              await expectLater(
                reader.readRevision(scope, path, 2),
                throwsA(
                  isA<WorkspaceException>().having(
                    (error) => error.errorCode,
                    'errorCode',
                    AppErrorCode.workspaceNotFound,
                  ),
                ),
              );
            }
          }
          expect(
            await database().customSelect('PRAGMA foreign_key_check').get(),
            isEmpty,
          );
          if (!includeFiles) {
            final lines = <String>[];
            AppLogger.instance.installSessionSink(lines.add);
            addTearDown(AppLogger.instance.clearSessionSink);
            // Reopen above deliberately discards all in-memory restore state.
            // Both current rows and older revisions must retain their exclusion.
            final recaptured = await backup().createBackup(
              customPath: temporaryRoot().path,
              options: const BackupOptions(
                includeApiKeys: false,
                includeSettings: false,
              ),
            );
            expect(recaptured.success, isTrue, reason: recaptured.error);
            expect(
              recaptured.manifest!.workspaceFiles.length,
              extracted.manifest.workspaceFiles.length,
            );
            expect(
              recaptured.manifest!.workspaceFiles.values.every(
                (entry) => entry.digest == null,
              ),
              isTrue,
            );
            expect(
              lines.any(
                (line) =>
                    line.contains(
                      'event=${LogEvents.backupCreateProgress.id}',
                    ) &&
                    line.contains('phase=workspace_inventory') &&
                    line.contains(
                      'excludedCount=${recaptured.manifest!.workspaceFiles.length}',
                    ),
              ),
              isTrue,
            );
            final unavailable = await database()
                .customSelect('SELECT sync_disposition FROM workspace_files')
                .get();
            expect(
              unavailable.every(
                (row) =>
                    row.read<String>('sync_disposition') == 'repairRequired',
              ),
              isTrue,
            );

            await restoredStore.writeText(
              scope,
              WorkspacePath.parse('/home/home.txt'),
              'replacement bytes',
              actor: WorkspaceActor.user,
            );
            final replaced = await backup().createBackup(
              customPath: temporaryRoot().path,
              options: const BackupOptions(
                includeApiKeys: false,
                includeSettings: false,
              ),
            );
            expect(replaced.success, isTrue, reason: replaced.error);
            expect(
              replaced.manifest!.workspaceFiles.values.where(
                (entry) => entry.digest != null,
              ),
              hasLength(2),
            );
          }
          if (includeFiles) {
            await restoredStore.forgetOlderRevisions(
              scope,
              WorkspacePath.parse('/home/equal-a.txt'),
            );
            expect(
              utf8.decode(
                await reader.readRevision(
                  scope,
                  WorkspacePath.parse('/home/equal-b.txt'),
                  1,
                ),
              ),
              'shared-old',
            );
            if (includeChats) {
              final chatRow = await database()
                  .customSelect(
                    "SELECT file_uuid,storage_path FROM workspace_files WHERE scope='chat'",
                  )
                  .getSingle();
              final chatLocator = chatRow.read<String>('storage_path');
              await targetStorage.deleteChatBlobs([
                chatRow.read<String>('file_uuid'),
              ]);
              expect(
                await File(targetStorage.absolute(chatLocator)).exists(),
                isFalse,
              );
              expect(
                utf8.decode(
                  await reader.readBytes(
                    scope,
                    WorkspacePath.parse('/home/home.txt'),
                  ),
                ),
                'home-2',
              );
            }
          }
        },
      );
    }
  }
}
