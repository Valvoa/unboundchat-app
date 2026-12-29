// SPDX-License-Identifier: MIT
part of 'legacy_guest_workspace_service_test.dart';

typedef _RuntimeImportBuilder =
    LegacyGuestWorkspaceService Function(
      AppDatabase db, {
      Future<void> Function()? beforePrepare,
      Future<void> Function()? afterPrepare,
      Future<void> Function()? afterInstall,
      LegacyDatabaseReplacement? replaceDatabase,
      Future<String?> Function()? installSecretReader,
      Future<bool> Function()? hasAnyRemoteSyncRows,
      AppLogger? diagnosticLogger,
      LegacyPortableDatabaseSnapshotCreator? portableSnapshotCreator,
    });

final class _RuntimeImportFixture {
  const _RuntimeImportFixture({
    required this.guestFile,
    required this.targetFile,
    required this.identity,
    required this.guestRoot,
    required this.targetRoot,
    required this.guestProjectRoot,
    required this.buildService,
  });
  final File guestFile;
  final File targetFile;
  final LocalDataIdentity identity;
  final Directory guestRoot;
  final Directory targetRoot;
  final Directory guestProjectRoot;
  final _RuntimeImportBuilder buildService;
  Future<AppDatabase> guest() =>
      _openDatabase(guestFile, const LocalDataIdentity.guest());
  Future<AppDatabase> target() => _openDatabase(targetFile, identity);
}

const _runtimeUuid = '11111111-1111-4111-8111-111111111111';
const _secondRuntimeUuid = '22222222-2222-4222-8222-222222222222';

SkillPackage _runtimePackage({bool bundled = false}) =>
    SkillPackage.fromSkillMd(
      '---\nname: sample\ndescription: Test package\n---\nPackage body',
      provenance: bundled ? SkillProvenance.bundled : SkillProvenance.user,
    ).copyWith(
      files: {
        'references/example.txt': const SkillFile(
          content: 'Reference',
          kind: SkillFileKind.references,
        ),
      },
    );

Future<void> _seedRuntimeTask(AppDatabase db) async {
  await db
      .into(db.tasks)
      .insert(
        TasksCompanion.insert(
          taskUuid: _runtimeUuid,
          title: 'Task',
          syncId: const Value('source-task'),
          localRevision: const Value(9),
          pendingSync: const Value(true),
          reminderNotificationId: const Value(123),
        ),
      );
}

Future<int> _seedRuntimeSchedule(AppDatabase db) async => db
    .into(db.agentScheduleJobs)
    .insert(
      AgentScheduleJobsCompanion.insert(
        jobUuid: _runtimeUuid,
        prompt: 'Paid scheduled work',
        scheduleExpr: 'every 1h',
        scheduleKind: 'interval',
        timeZone: 'UTC',
        nextDueAt: Value(DateTime.utc(2020)),
        lastRunAt: Value(DateTime.utc(2020)),
        lastOutcome: const Value('success'),
        attachToSession: const Value(true),
        continuity: const Value(true),
        contextFromJson: const Value('["old-session"]'),
      ),
    );

Future<int> _seedRuntimeFile(
  AppDatabase db,
  Directory root, {
  String uuid = _runtimeUuid,
  String name = 'file.bin',
  String? absolutePointer,
  int? legacyId,
  bool history = true,
}) async {
  final storage = WorkspaceStoragePaths(root);
  final current = history ? 2 : 1;
  final old = <int>[1, 2, 3];
  final bytes = <int>[4, 5, 6];
  final locator =
      absolutePointer ??
      await storage.writeAtomic(uuid, current, Uint8List.fromList(bytes));
  final id = await db
      .into(db.workspaceFiles)
      .insert(
        WorkspaceFilesCompanion.insert(
          fileUuid: uuid,
          scope: 'home',
          path: name,
          name: name,
          kind: 'binary',
          sizeBytes: bytes.length,
          storagePath: locator,
          origin: 'user',
          currentRevision: Value(current),
          contentHash: Value(sha256.convert(bytes).toString()),
          legacyProjectFileId: Value(legacyId),
          syncId: Value('source-$uuid'),
          localRevision: const Value(8),
          pendingSync: const Value(true),
        ),
      );
  if (history) {
    final previous = await storage.writeAtomic(
      uuid,
      1,
      Uint8List.fromList(old),
    );
    await db
        .into(db.workspaceFileRevisions)
        .insert(
          WorkspaceFileRevisionsCompanion.insert(
            fileId: id,
            revisionNumber: 1,
            storagePath: previous,
            sizeBytes: old.length,
            actor: 'user',
            contentHash: Value(sha256.convert(old).toString()),
          ),
        );
  }
  await db
      .into(db.workspaceFileRevisions)
      .insert(
        WorkspaceFileRevisionsCompanion.insert(
          fileId: id,
          revisionNumber: current,
          storagePath: locator,
          sizeBytes: bytes.length,
          actor: 'user',
          contentHash: Value(sha256.convert(bytes).toString()),
        ),
      );
  return id;
}

void _runtimeImportRegressions(_RuntimeImportFixture Function() fixture) {
  group('runtime Guest import ownership', () {
    test(
      'lost secret never adopts labelled unsynced Guest automatically',
      () async {
        final f = fixture();
        final guest = await f.guest();
        await insertTestConversation(guest);
        await guest
            .into(guest.workspaceOwners)
            .insert(
              WorkspaceOwnersCompanion.insert(
                ownerLabel: WorkspaceOwnershipLabel.compute(
                  installSecret: base64Encode(List.filled(32, 42)),
                  userId: 'other-account',
                ),
              ),
            );
        await guest.close();
        final target = await f.target();
        final diagnosticFile = await File(
          p.join(f.targetFile.parent.path, 'ownership-diagnostics.txt'),
        ).create();
        final logger = AppLogger.forTesting(logFile: diagnosticFile);
        // Import emits more diagnostics after the initial ownership assertion.
        addTearDown(logger.waitForPendingWrites);
        final service = f.buildService(
          target,
          installSecretReader: () async => null,
          diagnosticLogger: logger,
        );
        final detection = await service.detect();
        expect(detection.hasLegacyData, isTrue);
        expect(detection.automaticImportEligible, isFalse);
        await logger.waitForPendingWrites();
        expect(
          await diagnosticFile.readAsString(),
          contains('ownership_labels_unverifiable'),
        );
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
        expect((await service.detect()).automaticImportEligible, isTrue);
        expect((await service.importGuestWorkspace()).succeeded, isTrue);
        final imported = await f.target();
        addTearDown(imported.close);
        expect(
          await imported.select(imported.conversations).get(),
          hasLength(1),
        );
      },
    );

    test(
      'forgotten tombstone imports and resumes without resurrecting bytes',
      () async {
        final f = fixture();
        final guest = await f.guest();
        final id = await _seedRuntimeFile(guest, f.guestRoot);
        await insertTestConversation(guest, syncId: 'conversation-sync');
        await guest.customStatement(
          "UPDATE workspace_files SET is_deleted = 1, storage_path = 'unavailable/file-$id', extracted_text = NULL",
        );
        await guest.delete(guest.workspaceFileRevisions).go();
        await f.guestRoot.delete(recursive: true);
        await guest
            .into(guest.subscriptionCache)
            .insert(
              SubscriptionCacheCompanion.insert(
                userId: f.identity.userId!,
                status: SubscriptionPlanStatus.active,
              ),
            );
        await guest.close();
        final target = await f.target();
        final diagnosticFile = await File(
          p.join(f.targetFile.parent.path, 'forgotten-diagnostics.txt'),
        ).create();
        final logger = AppLogger.forTesting(logFile: diagnosticFile);
        final service = f.buildService(target, diagnosticLogger: logger);
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
        final result = await service.importGuestWorkspace();
        expect(result.succeeded, isTrue, reason: result.outcome.name);
        expect(result.copiedAssetCount, 0);
        await logger.waitForPendingWrites();
        expect(
          await diagnosticFile.readAsString(),
          contains('forgotten_runtime_tombstones'),
        );
        final imported = await f.target();
        addTearDown(imported.close);
        final head = await imported.select(imported.workspaceFiles).getSingle();
        expect(head.isDeleted, isTrue);
        expect(head.storagePath, 'unavailable/file-$id');
        expect(head.extractedText, isNull);
        expect(
          await imported.select(imported.workspaceFileRevisions).get(),
          isEmpty,
        );
        expect(
          await imported.select(imported.conversations).get(),
          hasLength(1),
        );
        expect(
          (await f
                  .buildService(
                    imported,
                    hasAnyRemoteSyncRows: () async => true,
                  )
                  .resumeOwnedRemoteMirror())
              .confirmed,
          isTrue,
        );
        expect(await f.targetRoot.list(recursive: true).toList(), isEmpty);
      },
    );

    for (final invalid in [
      'live marker',
      'missing retained history',
      'deleted ordinary locator',
    ]) {
      test('forgotten tombstone exception rejects $invalid', () async {
        final f = fixture();
        final guest = await f.guest();
        final id = await _seedRuntimeFile(guest, f.guestRoot);
        if (invalid != 'missing retained history') {
          await guest.delete(guest.workspaceFileRevisions).go();
        }
        await guest.customStatement(
          'UPDATE workspace_files SET is_deleted = ?, storage_path = ?, extracted_text = NULL',
          [
            invalid == 'live marker' ? 0 : 1,
            invalid == 'deleted ordinary locator'
                ? 'erased/current.blob'
                : 'unavailable/file-$id',
          ],
        );
        await f.guestRoot.delete(recursive: true);
        await guest.close();
        final target = await f.target();
        addTearDown(target.close);
        final diagnosticFile = await File(
          p.join(f.targetFile.parent.path, 'invalid-tombstone-diagnostics.txt'),
        ).create();
        final logger = AppLogger.forTesting(logFile: diagnosticFile);
        final service = f.buildService(target, diagnosticLogger: logger);
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
        expect(
          (await service.importGuestWorkspace()).outcome,
          LegacyGuestImportOutcome.unsupportedFileAssets,
        );
        expect(await target.select(target.workspaceFiles).get(), isEmpty);
        await logger.waitForPendingWrites();
        expect(
          await diagnosticFile.readAsString(),
          contains('errorCode=legacy_import_unsupported_file_assets'),
        );
      });
    }

    test(
      'orphan sweep removes verification and exporter plaintext only',
      () async {
        final f = fixture();
        final target = await f.target();
        addTearDown(target.close);
        final service = f.buildService(target);
        await service.recordChoice(LegacyGuestWorkspaceChoice.importCompleted);
        final snapshot = p.join(
          f.guestFile.parent.path,
          'chatapp.legacy-guest.${f.identity.namespace}.snapshot.sqlite',
        );
        final orphanPaths = [
          '$snapshot.owned-sync-verify-111-1000',
          '$snapshot.owned-sync-verify-111-1000.snapshot-staging-111-2000',
          '$snapshot.owned-sync-verify-111-1000-journal',
          '$snapshot.owned-sync-verify-111-1000-wal',
          '$snapshot.owned-sync-verify-111-1000-shm',
          '${f.targetFile.path}.legacy-import-stage-111-1000.snapshot-staging-111-2000',
        ];
        final retained = [
          snapshot,
          '$snapshot.owned-sync-verify-invalid',
          '$snapshot.snapshot-staging-111-2000',
        ];
        for (final path in [...orphanPaths, ...retained]) {
          await File(path).writeAsString('sentinel');
        }
        await service.detect();
        for (final path in orphanPaths) {
          expect(await File(path).exists(), isFalse, reason: p.basename(path));
        }
        for (final path in retained) {
          expect(await File(path).readAsString(), 'sentinel');
        }
      },
    );

    test(
      'sweep preserves active import and verification exporter stages across services',
      () async {
        final f = fixture();
        final guest = await f.guest();
        await insertTestConversation(guest, syncId: 'conversation-sync');
        await guest
            .into(guest.subscriptionCache)
            .insert(
              SubscriptionCacheCompanion.insert(
                userId: f.identity.userId!,
                status: SubscriptionPlanStatus.active,
              ),
            );
        await guest.close();
        final target = await f.target();
        final destinations = <String>[];
        Future<void> export(
          File source,
          File destination,
          LocalDataIdentity identity,
        ) async {
          destinations.add(destination.path);
          final intermediate = await File(
            '${destination.path}.snapshot-staging-222-2000',
          ).writeAsString('active');
          final sidecar = await File(
            '${destination.path}-journal',
          ).writeAsString('active');
          await source.copy(destination.path);
          final observer = await f.target();
          try {
            await f.buildService(observer).detect();
            expect(await destination.exists(), isTrue);
            expect(await intermediate.readAsString(), 'active');
            expect(await sidecar.readAsString(), 'active');
          } finally {
            await observer.close();
            await intermediate.delete();
            await sidecar.delete();
          }
        }

        final service = f.buildService(target, portableSnapshotCreator: export);
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
        expect((await service.importGuestWorkspace()).succeeded, isTrue);
        final imported = await f.target();
        addTearDown(imported.close);
        expect(
          (await f
                  .buildService(
                    imported,
                    portableSnapshotCreator: export,
                    hasAnyRemoteSyncRows: () async => true,
                  )
                  .resumeOwnedRemoteMirror())
              .confirmed,
          isTrue,
        );
        expect(destinations, hasLength(2));
        for (final path in destinations) {
          expect(await File(path).exists(), isFalse);
        }
      },
    );

    test(
      'owned mirror pages large content reads with exact row and column proofs',
      () async {
        final f = fixture();
        final guest = await f.guest();
        final conversation = await insertTestConversation(
          guest,
          syncId: 'conversation-sync',
        );
        await guest.transaction(() async {
          for (var i = 0; i < 513; i++) {
            await insertTestMessage(
              guest,
              conversationId: conversation.id,
              content: '$i:${'x' * 4096}',
              syncId: 'message-$i',
            );
          }
        });
        await guest
            .into(guest.subscriptionCache)
            .insert(
              SubscriptionCacheCompanion.insert(
                userId: f.identity.userId!,
                status: SubscriptionPlanStatus.active,
              ),
            );
        await guest.close();
        final target = await f.target();
        final service = f.buildService(target);
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
        expect((await service.importGuestWorkspace()).succeeded, isTrue);
        final reads = _ProfileReadBudget();
        final imported = AppDatabase.forTesting(
          NativeDatabase(f.targetFile).interceptWith(reads),
          localDataIdentity: f.identity,
        );
        addTearDown(imported.close);
        expect(
          (await f
                  .buildService(
                    imported,
                    hasAnyRemoteSyncRows: () async => true,
                  )
                  .resumeOwnedRemoteMirror())
              .confirmed,
          isTrue,
        );
        expect(reads.messagePageSizes, isNotEmpty);
        expect(
          reads.messagePageSizes.every((size) => size <= 128),
          isTrue,
          reason: 'Content reads must stay bounded as history grows',
        );
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(
          localDataSyncConfirmationPreferenceKey(f.identity),
          true,
        );
        final first = await imported
            .customSelect(
              'SELECT id, content FROM messages ORDER BY id LIMIT 2',
            )
            .get();
        await imported.customStatement(
          'UPDATE messages SET content = ? WHERE id = ?',
          [first[1].read<String>('content'), first[0].read<int>('id')],
        );
        await imported.customStatement(
          'UPDATE messages SET content = ? WHERE id = ?',
          [first[0].read<String>('content'), first[1].read<int>('id')],
        );
        final diagnosticFile = await File(
          p.join(f.targetFile.parent.path, 'profile-diagnostics.txt'),
        ).create();
        final logger = AppLogger.forTesting(logFile: diagnosticFile);
        final changed = f.buildService(
          imported,
          hasAnyRemoteSyncRows: () async => true,
          diagnosticLogger: logger,
        );
        expect((await changed.resumeOwnedRemoteMirror()).confirmed, isFalse);
        await logger.waitForPendingWrites();
        expect(
          await diagnosticFile.readAsString(),
          contains('owned_sync_mismatch_row_association_messages'),
        );
        // Even a one-byte edit must remain visible after swapping the rows back.
        await imported.customStatement(
          'UPDATE messages SET content = ? WHERE id = ?',
          [first[0].read<String>('content'), first[0].read<int>('id')],
        );
        await imported.customStatement(
          'UPDATE messages SET content = ? WHERE id = ?',
          ['${first[1].read<String>('content')}!', first[1].read<int>('id')],
        );
        expect((await changed.resumeOwnedRemoteMirror()).confirmed, isFalse);
        await logger.waitForPendingWrites();
        expect(
          await diagnosticFile.readAsString(),
          contains('owned_sync_mismatch_column_messages_content'),
        );
        await imported.customStatement(
          'UPDATE messages SET content = ? WHERE id = ?',
          [first[1].read<String>('content'), first[1].read<int>('id')],
        );
        await imported.customStatement('PRAGMA reverse_unordered_selects = ON');
        expect((await changed.resumeOwnedRemoteMirror()).confirmed, isTrue);
        await logger.waitForPendingWrites();
      },
    );

    for (final missingHistory in [false, true]) {
      test(
        'Guest repair imports unavailable current only missingHistory=$missingHistory',
        () async {
          final f = fixture();
          final guest = await f.guest();
          await _seedRuntimeFile(guest, f.guestRoot);
          final head = await guest.select(guest.workspaceFiles).getSingle();
          final sourceStorage = WorkspaceStoragePaths(f.guestRoot);
          await File(sourceStorage.absolute(head.storagePath)).delete();
          if (missingHistory) {
            final old = (await guest.select(guest.workspaceFileRevisions).get())
                .singleWhere((row) => row.revisionNumber == 1);
            await File(sourceStorage.absolute(old.storagePath)).delete();
          }
          await guest
              .update(guest.workspaceFiles)
              .write(
                const WorkspaceFilesCompanion(
                  syncDisposition: Value('repairRequired'),
                  extractedText: Value('stale cached current'),
                ),
              );
          await guest.close();
          final target = await f.target();
          final service = f.buildService(target);
          await service.recordChoice(
            LegacyGuestWorkspaceChoice.importRequested,
          );
          final result = await service.importGuestWorkspace();
          if (missingHistory) {
            expect(result.succeeded, isFalse);
            expect(
              result.outcome,
              LegacyGuestImportOutcome.unsupportedFileAssets,
            );
            await target.close();
            return;
          }
          expect(result.succeeded, isTrue);
          await f.guestRoot.delete(recursive: true);
          final imported = await f.target();
          addTearDown(imported.close);
          final file = await imported
              .select(imported.workspaceFiles)
              .getSingle();
          expect(file.syncDisposition, 'repairRequired');
          expect(file.syncId, isNull);
          expect(file.pendingSync, isFalse);
          expect(file.extractedText, isNull);
          expect(file.contentHash, head.contentHash);
          final storage = WorkspaceStoragePaths(f.targetRoot);
          expect(p.isAbsolute(file.storagePath), isFalse);
          expect(
            await File(storage.absolute(file.storagePath)).exists(),
            isFalse,
          );
          final revisions = await imported
              .select(imported.workspaceFileRevisions)
              .get();
          final old = revisions.singleWhere((row) => row.revisionNumber == 1);
          final current = revisions.singleWhere(
            (row) => row.revisionNumber == 2,
          );
          expect(await File(storage.absolute(old.storagePath)).readAsBytes(), [
            1,
            2,
            3,
          ]);
          expect(current.storagePath, file.storagePath);
          expect(current.contentHash, head.contentHash);
          expect(
            (await f.buildService(imported).confirmSync()).confirmed,
            isTrue,
          );
          final retained = await imported
              .select(imported.workspaceFiles)
              .getSingle();
          expect(retained.syncDisposition, 'repairRequired');
          expect(retained.syncId, isNull);
          expect(retained.pendingSync, isFalse);
        },
      );
    }

    for (final kind in ['task', 'skill', 'Home file', 'schedule']) {
      test(
        '$kind-only Guest is detected and account target rejects replacement',
        () async {
          final f = fixture();
          final guest = await f.guest();
          Future<void> seed(AppDatabase db) async {
            switch (kind) {
              case 'task':
                await _seedRuntimeTask(db);
              case 'skill':
                await DriftSkillRepository(db).importPackage(
                  _runtimePackage(),
                  provenance: SkillProvenance.user,
                );
              case 'Home file':
                await _seedRuntimeFile(
                  db,
                  db.localDataIdentity.isGuest ? f.guestRoot : f.targetRoot,
                );
              case 'schedule':
                await _seedRuntimeSchedule(db);
            }
          }

          await seed(guest);
          await guest.close();
          final target = await f.target();
          addTearDown(target.close);
          final service = f.buildService(target);
          final detected = await service.detect();
          expect(detected.hasLegacyData, isTrue);
          expect(detected.rowCount, greaterThan(0));
          expect(detected.targetIsEmpty, isTrue);
          await seed(target);
          expect((await service.detect()).targetIsEmpty, isFalse);
          await service.recordChoice(
            LegacyGuestWorkspaceChoice.importRequested,
          );
          expect(
            (await service.importGuestWorkspace()).outcome,
            LegacyGuestImportOutcome.unsupportedTargetConflict,
          );
        },
      );
    }

    test(
      'runtime target appearing inside protected prepare blocks install',
      () async {
        final f = fixture();
        final guest = await f.guest();
        await _seedRuntimeTask(guest);
        await guest.close();
        final target = await f.target();
        addTearDown(target.close);
        final service = f.buildService(
          target,
          beforePrepare: () => _seedRuntimeTask(target),
        );
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
        expect(
          (await service.importGuestWorkspace()).outcome,
          LegacyGuestImportOutcome.unsupportedTargetConflict,
        );
        expect((await target.select(target.tasks).get()).single.title, 'Task');
      },
    );

    for (final edit in [
      'untouched',
      'pinned',
      'support changed',
      'adopted',
      'malformed baseline',
    ]) {
      test('bundled package classifier $edit', () async {
        final f = fixture();
        final guest = await f.guest();
        await _seedRuntimeTask(guest);
        await guest.close();
        final target = await f.target();
        addTearDown(target.close);
        final skills = DriftSkillRepository(target);
        await skills.syncBundled({'sample': _runtimePackage(bundled: true)});
        switch (edit) {
          case 'pinned':
            await skills.setPinned('sample', true);
          case 'support changed':
            await target.customStatement(
              "UPDATE agent_skill_files SET content = 'User edit'",
            );
          case 'adopted':
            await skills.adopt('sample');
          case 'malformed baseline':
            await target.customStatement(
              'UPDATE agent_skills SET bundled_content_hash = NULL',
            );
        }
        expect(
          (await f.buildService(target).detect()).targetIsEmpty,
          edit == 'untouched',
        );
      });
    }

    test(
      'native and synced v2 files own current and all history after Guest removal',
      () async {
        final f = fixture();
        final guest = await f.guest();
        await _seedRuntimeFile(guest, f.guestRoot);
        await _seedRuntimeFile(
          guest,
          f.guestRoot,
          uuid: _secondRuntimeUuid,
          name: 'second.bin',
        );
        await _seedRuntimeTask(guest);
        await DriftSkillRepository(
          guest,
        ).importPackage(_runtimePackage(), provenance: SkillProvenance.user);
        await guest.customStatement(
          "UPDATE agent_skills SET sync_id = 'source-skill', local_revision = 7, pending_sync = 1",
        );
        await guest.customStatement(
          "UPDATE agent_skill_files SET sync_id = 'source-skill-file', local_revision = 6, pending_sync = 1",
        );
        await guest.close();
        final sourceDatabase = await f.guestFile.readAsBytes();
        final target = await f.target();
        final service = f.buildService(target);
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
        final result = await service.importGuestWorkspace();
        expect(
          result.outcome,
          LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
        );
        expect(result.requiresSyncConfirmation, isTrue);
        expect(await f.guestFile.readAsBytes(), sourceDatabase);
        final imported = await f.target();
        addTearDown(imported.close);
        for (final table in [
          'tasks',
          'agent_skills',
          'agent_skill_files',
          'workspace_files',
        ]) {
          for (final row
              in await imported.customSelect('SELECT * FROM $table').get()) {
            expect(row.readNullable<String>('sync_id'), isNull);
            expect(row.read<int>('local_revision'), 0);
            expect(row.read<int>('pending_sync'), 0);
          }
        }
        expect(
          (await imported.select(imported.tasks).get())
              .single
              .reminderNotificationId,
          isNull,
        );
        // Delete only Guest's distinct v2 root; account bytes must survive.
        await f.guestRoot.delete(recursive: true);
        final storage = WorkspaceStoragePaths(f.targetRoot);
        final files = await imported.select(imported.workspaceFiles).get();
        for (final file in files) {
          expect(p.isAbsolute(file.storagePath), isFalse);
          expect(await File(storage.absolute(file.storagePath)).readAsBytes(), [
            4,
            5,
            6,
          ]);
        }
        for (final revision
            in await imported.select(imported.workspaceFileRevisions).get()) {
          expect(
            await File(storage.absolute(revision.storagePath)).readAsBytes(),
            revision.revisionNumber == 1 ? [1, 2, 3] : [4, 5, 6],
          );
        }
        await storage.deleteChatBlobs([_runtimeUuid]);
        expect(
          await File(
            storage.absolute(
              files
                  .singleWhere((file) => file.fileUuid == _secondRuntimeUuid)
                  .storagePath,
            ),
          ).readAsBytes(),
          [4, 5, 6],
        );
        final confirmation = await f.buildService(imported).confirmSync();
        expect(confirmation.confirmed, isTrue);
        for (final table in [
          'tasks',
          'agent_skills',
          'agent_skill_files',
          'workspace_files',
        ]) {
          expect(
            (await imported
                    .customSelect(
                      'SELECT COUNT(*) AS n FROM $table WHERE pending_sync = 1',
                    )
                    .getSingle())
                .read<int>('n'),
            greaterThan(0),
          );
        }
      },
    );

    for (final change in [
      'unchanged',
      'task edit',
      'skill support edit',
      'current bytes',
      'revision bytes',
      'other owner with matching cache',
      'unverified label with matching cache',
      'absent label with approved cache proof',
    ]) {
      test(
        'owned runtime mirror $change requires exact v2 content and bytes',
        () async {
          final f = fixture();
          final secret = List.filled(32, 'x').join();
          final mayResume =
              change == 'unchanged' ||
              change == 'absent label with approved cache proof';
          final labelBlocksResume =
              change == 'other owner with matching cache' ||
              change == 'unverified label with matching cache';
          Future<String?> readSecret() async =>
              change == 'unverified label with matching cache' ? null : secret;
          final guest = await f.guest();
          await _seedRuntimeTask(guest);
          await _seedRuntimeFile(guest, f.guestRoot);
          await DriftSkillRepository(
            guest,
          ).importPackage(_runtimePackage(), provenance: SkillProvenance.user);
          await guest.customStatement(
            "UPDATE agent_skills SET sync_id = 'source-skill', local_revision = 7, pending_sync = 1",
          );
          await guest.customStatement(
            "UPDATE agent_skill_files SET sync_id = 'source-skill-file', local_revision = 6, pending_sync = 1",
          );
          if (change != 'absent label with approved cache proof') {
            await guest
                .into(guest.workspaceOwners)
                .insert(
                  WorkspaceOwnersCompanion.insert(
                    ownerLabel: WorkspaceOwnershipLabel.compute(
                      installSecret: secret,
                      userId: change == 'other owner with matching cache'
                          ? 'other-account'
                          : f.identity.userId!,
                    ),
                  ),
                );
          }
          if (labelBlocksResume ||
              change == 'absent label with approved cache proof') {
            await guest
                .into(guest.subscriptionCache)
                .insert(
                  SubscriptionCacheCompanion.insert(
                    userId: f.identity.userId!,
                    status: SubscriptionPlanStatus.active,
                  ),
                );
          }
          await guest.close();
          final target = await f.target();
          final service = f.buildService(
            target,
            installSecretReader: readSecret,
          );
          await service.recordChoice(
            LegacyGuestWorkspaceChoice.importRequested,
          );
          expect((await service.importGuestWorkspace()).succeeded, isTrue);
          final imported = await f.target();
          addTearDown(imported.close);
          switch (change) {
            case 'task edit':
              await imported.customStatement(
                "UPDATE tasks SET title = 'New target edit'",
              );
            case 'skill support edit':
              await imported.customStatement(
                "UPDATE agent_skill_files SET content = 'New target reference'",
              );
            case 'current bytes':
              final file =
                  (await imported.select(imported.workspaceFiles).get()).single;
              await File(
                WorkspaceStoragePaths(f.targetRoot).absolute(file.storagePath),
              ).writeAsBytes([9, 8, 7]);
            case 'revision bytes':
              final revision =
                  (await imported.select(imported.workspaceFileRevisions).get())
                      .first;
              await File(
                WorkspaceStoragePaths(
                  f.targetRoot,
                ).absolute(revision.storagePath),
              ).writeAsBytes([9, 8, 7]);
          }
          await f.guestRoot.delete(recursive: true);
          final diagnosticFile = File(
            p.join(f.targetFile.parent.path, 'owned-runtime-diagnostics.txt'),
          );
          await diagnosticFile.create();
          final logger = AppLogger.forTesting(logFile: diagnosticFile);
          final resume = await f
              .buildService(
                imported,
                installSecretReader: readSecret,
                hasAnyRemoteSyncRows: () async => true,
                diagnosticLogger: logger,
              )
              .resumeOwnedRemoteMirror();
          expect(resume.confirmed, mayResume);
          await logger.waitForPendingWrites();
          final diagnostics = await diagnosticFile.readAsString();
          if (labelBlocksResume) {
            expect(diagnostics, contains('owned_sync_owner_unverified'));
          } else {
            expect(diagnostics, isNot(contains('owned_sync_owner_unverified')));
          }
          if (!mayResume && !labelBlocksResume) {
            expect(
              diagnostics,
              contains(
                change.endsWith('bytes')
                    ? 'owned_sync_destination_bytes_changed'
                    : 'owned_sync_content_mismatch',
              ),
            );
          }
          final task = (await imported.select(imported.tasks).get()).single;
          final skill =
              (await imported.select(imported.agentSkills).get()).single;
          final support =
              (await imported.select(imported.agentSkillFiles).get()).single;
          final file =
              (await imported.select(imported.workspaceFiles).get()).single;
          if (mayResume) {
            expect(task.syncId, 'source-task');
            expect(task.localRevision, 9);
            expect(skill.syncId, 'source-skill');
            expect(skill.localRevision, 7);
            expect(support.syncId, 'source-skill-file');
            expect(support.localRevision, 6);
            expect(file.syncId, 'source-$_runtimeUuid');
            expect(file.localRevision, 8);
          } else {
            expect(
              resume.outcome,
              LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
            );
            expect(task.syncId, isNull);
            expect(skill.syncId, isNull);
            expect(support.syncId, isNull);
            expect(file.syncId, isNull);
          }
        },
      );
    }

    for (final existingV2 in [false, true]) {
      test(
        'v58 ${existingV2 ? 'existing' : 'newly migrated'} pointer owns destination bytes',
        () async {
          final f = fixture();
          final guest = await f.guest();
          final project = await guest
              .into(guest.projects)
              .insert(ProjectsCompanion.insert(name: 'Project'));
          final sourceDirectory = await Directory(
            p.join(f.guestProjectRoot.path, 'guest-only'),
          ).create();
          final source = await File(
            p.join(sourceDirectory.path, 'file.bin'),
          ).writeAsBytes([4, 5, 6]);
          final legacy = await guest
              .into(guest.projectFiles)
              .insert(
                ProjectFilesCompanion.insert(
                  projectId: project,
                  filePath: source.path,
                  fileName: 'file.bin',
                  kind: ProjectFileKind.binary,
                  fileSize: 3,
                ),
              );
          if (existingV2) {
            await _seedRuntimeFile(
              guest,
              f.guestRoot,
              absolutePointer: source.path,
              legacyId: legacy,
              history: false,
            );
          } else {
            // A pre-v58 database must acquire its pointer rows during staging.
            await guest.customStatement('PRAGMA user_version = 57');
          }
          await guest.close();
          final target = await f.target();
          final service = f.buildService(target);
          await service.recordChoice(
            LegacyGuestWorkspaceChoice.importRequested,
          );
          expect((await service.importGuestWorkspace()).succeeded, isTrue);
          await sourceDirectory.delete(recursive: true);
          final imported = await f.target();
          addTearDown(imported.close);
          final file =
              (await imported.select(imported.workspaceFiles).get()).single;
          expect(
            await File(
              WorkspaceStoragePaths(f.targetRoot).absolute(file.storagePath),
            ).readAsBytes(),
            [4, 5, 6],
          );
        },
      );
    }

    for (final invalid in ['missing', 'outside', 'digest', 'size']) {
      test(
        'invalid v2 $invalid evidence keeps source and target unchanged',
        () async {
          final f = fixture();
          final guest = await f.guest();
          await _seedRuntimeFile(guest, f.guestRoot);
          switch (invalid) {
            case 'missing':
              await f.guestRoot.delete(recursive: true);
            case 'outside':
              await guest.customStatement(
                "UPDATE workspace_files SET storage_path = '../other/private.blob'",
              );
            case 'digest':
              await guest.customStatement(
                "UPDATE workspace_files SET content_hash = '${'0' * 64}'",
              );
            case 'size':
              await guest.customStatement(
                'UPDATE workspace_files SET size_bytes = 999',
              );
          }
          await guest.close();
          final sourceBytes = await f.guestFile.readAsBytes();
          final target = await f.target();
          addTearDown(target.close);
          final targetBytes = await f.targetFile.readAsBytes();
          final service = f.buildService(target);
          await service.recordChoice(
            LegacyGuestWorkspaceChoice.importRequested,
          );
          expect(
            (await service.importGuestWorkspace()).outcome,
            LegacyGuestImportOutcome.unsupportedFileAssets,
          );
          expect(await f.guestFile.readAsBytes(), sourceBytes);
          expect(await f.targetFile.readAsBytes(), targetBytes);
          expect(await f.targetRoot.list(recursive: true).toList(), isEmpty);
        },
      );
    }

    for (final fault in ['copy', 'publication']) {
      test(
        '$fault failure removes only created destination assets and preserves source',
        () async {
          final f = fixture();
          final guest = await f.guest();
          await _seedRuntimeFile(guest, f.guestRoot);
          await guest.close();
          final sourceBytes = await f.guestFile.readAsBytes();
          final target = await f.target();
          final service = f.buildService(
            target,
            afterPrepare: fault == 'copy'
                ? () async {
                    throw StateError('synthetic copy completion fault');
                  }
                : null,
            afterInstall: fault == 'publication'
                ? () async {
                    await File(
                      '${f.targetFile.path}.pre-legacy-import.snapshot',
                    ).copy(f.targetFile.path);
                    throw StateError('synthetic restored publication fault');
                  }
                : null,
          );
          final sentinel = await File(
            p.join(f.targetRoot.path, 'unrelated.blob'),
          ).writeAsString('keep');
          final promptsBefore =
              (await target.select(target.systemPrompts).get())
                  .map((row) => row.toJson())
                  .toList();
          await service.recordChoice(
            LegacyGuestWorkspaceChoice.importRequested,
          );
          expect(
            (await service.importGuestWorkspace()).outcome,
            LegacyGuestImportOutcome.installFailedRolledBack,
          );
          expect(await f.guestFile.readAsBytes(), sourceBytes);
          final restored = await f.target();
          expect(
            (await restored.select(restored.systemPrompts).get())
                .map((row) => row.toJson())
                .toList(),
            promptsBefore,
          );
          expect(await restored.select(restored.workspaceFiles).get(), isEmpty);
          await restored.close();
          expect(await sentinel.readAsString(), 'keep');
          expect(
            await f.targetRoot
                .list(recursive: true)
                .where((entry) => entry is File)
                .toList(),
            [isA<File>().having((file) => file.path, 'path', sentinel.path)],
          );
          await target.close();
        },
      );
    }

    test(
      'schedule definitions import paused without sessions or occurrence history',
      () async {
        final f = fixture();
        final guest = await f.guest();
        final job = await _seedRuntimeSchedule(guest);
        await guest
            .into(guest.agentScheduleOccurrences)
            .insert(
              AgentScheduleOccurrencesCompanion.insert(
                jobId: job,
                dueAt: DateTime.utc(2020),
                status: 'claimed',
              ),
            );
        await guest
            .into(guest.agentSessions)
            .insert(
              AgentSessionsCompanion.insert(
                sessionUuid: _secondRuntimeUuid,
                kind: 'scheduled',
                scheduleJobId: Value(job),
              ),
            );
        await guest.close();
        final target = await f.target();
        final service = f.buildService(target);
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
        expect((await service.importGuestWorkspace()).succeeded, isTrue);
        final imported = await f.target();
        addTearDown(imported.close);
        final schedule =
            (await imported.select(imported.agentScheduleJobs).get()).single;
        expect(schedule.prompt, 'Paid scheduled work');
        expect(schedule.paused, isTrue);
        expect(schedule.pausedReason, 'paused');
        expect(schedule.nextDueAt, isNotNull);
        expect(schedule.nextDueAt!.isAfter(DateTime.now().toUtc()), isTrue);
        expect(schedule.lastRunAt, isNull);
        expect(schedule.lastOutcome, isNull);
        expect(schedule.attachToSession, isFalse);
        expect(schedule.continuity, isFalse);
        expect(schedule.contextFromJson, '[]');
        expect(await imported.select(imported.agentSessions).get(), isEmpty);
        expect(
          await imported.select(imported.agentScheduleOccurrences).get(),
          isEmpty,
        );
      },
    );
  });
}

class _ProfileReadBudget extends QueryInterceptor {
  final messagePageSizes = <int>[];
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (statement.startsWith('SELECT *') &&
        statement.contains(' FROM messages')) {
      messagePageSizes.add(rows.length);
    }
    return rows;
  }
}
