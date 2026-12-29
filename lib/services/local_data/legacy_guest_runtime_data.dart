// SPDX-License-Identifier: MIT
part of 'legacy_guest_workspace_service.dart';

Future<Directory> _defaultWorkspaceRootResolver(
  LocalDataIdentity identity,
) async => (await WorkspaceStoragePaths.forIdentity(identity)).root;

extension _LegacyGuestRuntimeOwnership on LegacyGuestWorkspaceService {
  /// Only an explicit missing-file errno is evidence for unavailable bytes.
  /// Links and another account's subtree never qualify, even if broken.
  Future<bool> _runtimeSourceMissing(
    File source,
    Directory root, {
    required bool platformOwned,
  }) async {
    final rootPath = p.normalize(p.absolute(root.path));
    final sourcePath = p.normalize(p.absolute(source.path));
    if (!p.isWithin(rootPath, sourcePath) ||
        p.equals(p.join(rootPath, 'accounts'), sourcePath) ||
        p.isWithin(p.join(rootPath, 'accounts'), sourcePath)) {
      throw const _LegacyImportPreflightException(
        LegacyGuestImportOutcome.unsupportedFileAssets,
      );
    }
    // Default resolvers own children of the platform root, including the
    // storage folder itself. Explicit fixture roots supply their own boundary.
    final boundary = platformOwned
        ? p.normalize(
            (await AppDirectories.getAppDataDirectory()).absolute.path,
          )
        : rootPath;
    if (platformOwned && !p.isWithin(boundary, rootPath)) {
      throw const _LegacyImportPreflightException(
        LegacyGuestImportOutcome.unsupportedFileAssets,
      );
    }
    var component = sourcePath;
    while (true) {
      if (platformOwned && p.equals(component, boundary)) break;
      if (await FileSystemEntity.type(component, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const _LegacyImportPreflightException(
          LegacyGuestImportOutcome.unsupportedFileAssets,
        );
      }
      if (p.equals(component, boundary)) break;
      component = p.dirname(component);
    }
    try {
      final canonical = await source.resolveSymbolicLinks();
      final canonicalRoot = await root.resolveSymbolicLinks();
      if (!p.isWithin(canonicalRoot, canonical)) {
        throw const _LegacyImportPreflightException(
          LegacyGuestImportOutcome.unsupportedFileAssets,
        );
      }
      return false;
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode == 2 ||
          Platform.isWindows && error.osError?.errorCode == 3) {
        return true;
      }
      rethrow;
    }
  }

  String _unavailableRuntimeLocator(WorkspaceFile file) =>
      'unavailable/${file.fileUuid}/r${file.currentRevision}.blob';

  bool _isForgottenRuntimeTombstone(WorkspaceFile file) =>
      file.isDeleted &&
      file.storagePath == 'unavailable/file-${file.id}' &&
      file.extractedText == null;

  Future<bool> _verifyTargetRuntimeWorkspaceBytes() async {
    final root = await _workspaceRootResolver(_targetIdentity);
    final storage = WorkspaceStoragePaths(root, readOnly: true);
    Future<bool> verify(String locator, int size, String? hash) async {
      final normalized = p.normalize(locator);
      if (hash == null ||
          p.isAbsolute(locator) ||
          normalized == '..' ||
          normalized.startsWith('..${p.separator}')) {
        return false;
      }
      final file = File(storage.absolute(locator));
      if (!await file.exists()) return false;
      final canonicalRoot = await root.resolveSymbolicLinks();
      final canonicalFile = await file.resolveSymbolicLinks();
      return p.isWithin(canonicalRoot, canonicalFile) &&
          await file.length() == size &&
          await _fileDigest(file) == hash;
    }

    final files = await _targetDatabase
        .select(_targetDatabase.workspaceFiles)
        .get();
    final byId = {for (final file in files) file.id: file};
    for (final file in files) {
      if (_isForgottenRuntimeTombstone(file)) continue;
      if (file.syncDisposition == 'repairRequired' &&
          file.storagePath == _unavailableRuntimeLocator(file) &&
          await _runtimeSourceMissing(
            File(storage.absolute(file.storagePath)),
            root,
            platformOwned:
                _workspaceRootResolver == _defaultWorkspaceRootResolver,
          )) {
        continue;
      }
      if (!await verify(file.storagePath, file.sizeBytes, file.contentHash)) {
        return false;
      }
    }
    for (final revision
        in await _targetDatabase
            .select(_targetDatabase.workspaceFileRevisions)
            .get()) {
      final owner = byId[revision.fileId];
      if (owner != null &&
          owner.syncDisposition == 'repairRequired' &&
          revision.revisionNumber == owner.currentRevision &&
          revision.storagePath == owner.storagePath &&
          owner.storagePath == _unavailableRuntimeLocator(owner) &&
          revision.sizeBytes == owner.sizeBytes &&
          revision.contentHash == owner.contentHash &&
          await _runtimeSourceMissing(
            File(storage.absolute(revision.storagePath)),
            root,
            platformOwned:
                _workspaceRootResolver == _defaultWorkspaceRootResolver,
          )) {
        continue;
      }
      if (!await verify(
        revision.storagePath,
        revision.sizeBytes,
        revision.contentHash,
      )) {
        return false;
      }
    }
    return true;
  }

  Future<_OwnedSyncIdentitySnapshot?> _readMigratedOwnedSyncSnapshot(
    File source,
  ) async {
    final temporary = File(
      '${source.path}.owned-sync-verify-$pid-${DateTime.now().microsecondsSinceEpoch}',
    );
    final stagePath = p.normalize(p.absolute(temporary.path));
    LegacyGuestWorkspaceService._activePlaintextStages.add(stagePath);
    AppDatabase? db;
    try {
      await _portableSnapshotCreator(
        source,
        temporary,
        const LocalDataIdentity.guest(),
      );
      db = AppDatabase.forTesting(
        NativeDatabase.createInBackground(temporary),
        localDataIdentity: const LocalDataIdentity.guest(),
      );
      await db.customSelect('SELECT 1').getSingle();
      final heads = await db.select(db.workspaceFiles).get();
      final revisions = await db.select(db.workspaceFileRevisions).get();
      // Recorded hashes in the immutable snapshot remain evidence after Guest
      // roots are removed. Older pointer migrations need source-byte evidence.
      if (heads.any((file) => file.contentHash == null) ||
          revisions.any((revision) => revision.contentHash == null)) {
        await _prepareRuntimeWorkspaceRebase(db);
      }
      await _quarantineImportedRuntimeExecution(db);
      return _OwnedSyncIdentitySnapshot(
        contentProfile: await _syncContentProfile(db),
        metadata: await _readSyncMetadata(db),
        queue: await _readRawRows(db, 'sync_queue'),
        state: await _readRawRows(db, 'sync_state'),
        queueHasAttemptMarker: await db.columnExists(
          'sync_queue',
          'has_attempted_write',
        ),
      );
      // log-hygiene: ignore _observeSyncRecovery emits the owned_sync_asset_evidence_unavailable recovery checkpoint; callers return remoteTargetConflict.
    } on _LegacyImportPreflightException {
      _observeSyncRecovery('owned_sync_asset_evidence_unavailable');
      return null;
    } finally {
      try {
        await db?.close();
        if (await temporary.exists()) await temporary.delete();
      } finally {
        LegacyGuestWorkspaceService._activePlaintextStages.remove(stagePath);
      }
    }
  }

  /// Planning edits only the portable staged database. Physical copying is
  /// performed by the existing quiescent replacement journal, never while a
  /// work-admission lease is waiting for that same replacement to quiesce.
  Future<List<_OwnedFileCopy>> _prepareRuntimeWorkspaceRebase(
    AppDatabase db,
  ) async {
    final files = await db.select(db.workspaceFiles).get();
    final revisions = await db.select(db.workspaceFileRevisions).get();
    if (files.isEmpty && revisions.isEmpty) return const [];
    final guestRoot = await _workspaceRootResolver(
      const LocalDataIdentity.guest(),
    );
    final targetRoot = await _workspaceRootResolver(_targetIdentity);
    final guestProjectRoot = await _projectVaultRootResolver(
      const LocalDataIdentity.guest(),
    );
    final guestAgentRoot = await _agentWorkspaceRootResolver(
      const LocalDataIdentity.guest(),
    );
    final copies = <String, _OwnedFileCopy>{};
    final currentDigests = <int, String?>{};
    final filesById = {for (final file in files) file.id: file};

    Future<_PreparedOwnedFile> prepare({
      required WorkspaceFile file,
      required String locator,
      required int revision,
      required int sizeBytes,
      required String? contentHash,
      required bool projectPointer,
      required bool agentPointer,
      required bool allowUnavailable,
    }) async {
      Directory sourceRoot;
      String sourcePath;
      if (p.isAbsolute(locator)) {
        if (projectPointer) {
          sourceRoot = guestProjectRoot;
        } else if (agentPointer) {
          sourceRoot = guestAgentRoot;
        } else {
          throw const _LegacyImportPreflightException(
            LegacyGuestImportOutcome.unsupportedFileAssets,
          );
        }
        sourcePath = locator;
      } else {
        sourceRoot = guestRoot;
        final normalized = p.normalize(locator);
        if (normalized == '.' ||
            normalized == '..' ||
            normalized.startsWith('..${p.separator}')) {
          throw const _LegacyImportPreflightException(
            LegacyGuestImportOutcome.unsupportedFileAssets,
          );
        }
        sourcePath = p.join(guestRoot.path, normalized);
      }
      // Each logical file owns its own deletion directory, even equal bytes.
      if (!RegExp(r'^[0-9a-fA-F-]{36}$').hasMatch(file.fileUuid)) {
        throw const _LegacyImportPreflightException(
          LegacyGuestImportOutcome.unsupportedFileAssets,
        );
      }
      final missing = await _runtimeSourceMissing(
        File(sourcePath),
        sourceRoot,
        platformOwned: p.isAbsolute(locator)
            ? projectPointer
                  ? _projectVaultRootResolver ==
                        _defaultProjectVaultRootResolver
                  : _agentWorkspaceRootResolver ==
                        _defaultAgentWorkspaceRootResolver
            : _workspaceRootResolver == _defaultWorkspaceRootResolver,
      );
      if (missing && allowUnavailable) {
        return _PreparedOwnedFile.unavailable(
          destinationPath: p.join(
            targetRoot.path,
            _unavailableRuntimeLocator(file),
          ),
          reason: _OwnedFileUnavailableReason.missing,
        );
      }
      if (missing) {
        throw const _LegacyImportPreflightException(
          LegacyGuestImportOutcome.unsupportedFileAssets,
        );
      }
      final prepared = await _prepareOwnedFileCopy(
        sourcePath: sourcePath,
        guestRoot: sourceRoot,
        targetRoot: targetRoot,
        suggestedName: 'revision.blob',
        destinationSegments: [file.fileUuid, 'import-r$revision'],
      );
      final copy = prepared.copy;
      if (copy == null ||
          await copy.source.length() != sizeBytes ||
          contentHash != null && contentHash != copy.digest) {
        throw const _LegacyImportPreflightException(
          LegacyGuestImportOutcome.unsupportedFileAssets,
        );
      }
      // Duplicate current/history references may share bytes only within the
      // same file+revision lifetime. Different logical files never share paths.
      copies[copy.target.path] = copy;
      return prepared;
    }

    var forgottenCount = 0;
    for (final file in files) {
      // Forgetting retires the byte alias deliberately. Keep its sync identity
      // and exact marker; retained revision rows still require real bytes.
      if (_isForgottenRuntimeTombstone(file)) {
        currentDigests[file.id] = file.contentHash;
        forgottenCount++;
        continue;
      }
      final prepared = await prepare(
        file: file,
        locator: file.storagePath,
        revision: file.currentRevision,
        sizeBytes: file.sizeBytes,
        contentHash: file.contentHash,
        projectPointer: file.legacyProjectFileId != null,
        agentPointer: file.legacyAgentWorkspaceFileId != null,
        allowUnavailable: file.syncDisposition == 'repairRequired',
      );
      currentDigests[file.id] = prepared.copy?.digest ?? file.contentHash;
      await (db.update(
        db.workspaceFiles,
      )..where((row) => row.id.equals(file.id))).write(
        WorkspaceFilesCompanion(
          storagePath: Value(
            p.relative(prepared.destinationPath, from: targetRoot.path),
          ),
          contentHash: Value(prepared.copy?.digest ?? file.contentHash),
          extractedText: prepared.copy == null
              ? const Value(null)
              : const Value.absent(),
        ),
      );
    }
    for (final revision in revisions) {
      final file = filesById[revision.fileId];
      if (file == null) {
        throw const _LegacyImportPreflightException(
          LegacyGuestImportOutcome.unsupportedFileAssets,
        );
      }
      final prepared = await prepare(
        file: file,
        locator: revision.storagePath,
        revision: revision.revisionNumber,
        sizeBytes: revision.sizeBytes,
        contentHash: revision.contentHash,
        projectPointer:
            revision.legacyProjectFileRevisionId != null ||
            file.legacyProjectFileId != null,
        agentPointer:
            revision.legacyArtifactRevisionId != null ||
            file.legacyAgentWorkspaceFileId != null,
        allowUnavailable:
            file.syncDisposition == 'repairRequired' &&
            revision.revisionNumber == file.currentRevision &&
            revision.storagePath == file.storagePath &&
            revision.sizeBytes == file.sizeBytes &&
            revision.contentHash == file.contentHash,
      );
      if (revision.revisionNumber == file.currentRevision &&
          currentDigests[file.id] !=
              (prepared.copy?.digest ?? revision.contentHash)) {
        throw const _LegacyImportPreflightException(
          LegacyGuestImportOutcome.unsupportedFileAssets,
        );
      }
      await (db.update(
        db.workspaceFileRevisions,
      )..where((row) => row.id.equals(revision.id))).write(
        WorkspaceFileRevisionsCompanion(
          storagePath: Value(
            p.relative(prepared.destinationPath, from: targetRoot.path),
          ),
          contentHash: Value(prepared.copy?.digest ?? revision.contentHash),
        ),
      );
    }
    if (forgottenCount > 0) {
      _observeImportRecovery(
        'forgotten_runtime_tombstones',
        count: forgottenCount,
      );
    }
    return copies.values.toList();
  }
}

Future<void> _detachRuntimeSync(AppDatabase db) async {
  await db.customStatement('DELETE FROM runtime_v2_sync_aliases');
  await db.customStatement('DELETE FROM runtime_v2_file_cleanup_intents');
  await db.customStatement('DELETE FROM sync_generation_reconciliations');
  await db.customStatement(
    "UPDATE workspace_files SET sync_disposition = CASE "
    "WHEN sync_disposition IN ('localOnly','repairRequired') THEN sync_disposition ELSE 'detached' END",
  );
  for (final table in [
    'tasks',
    'agent_skills',
    'agent_skill_files',
    'workspace_files',
  ]) {
    await db.customStatement(
      'UPDATE $table SET sync_id = NULL, local_revision = 0, pending_sync = 0',
    );
  }
}

Future<void> _quarantineImportedRuntimeExecution(AppDatabase db) async {
  await db.transaction(() async {
    await db.customStatement('DELETE FROM agent_schedule_occurrences');
    await db.customStatement('DELETE FROM agent_learning_jobs');
    await db.customStatement('DELETE FROM agent_session_messages');
    await db.customStatement('DELETE FROM agent_sessions');
    await db.clearPrivateAgentTraces();
    await db.customStatement(
      "UPDATE agent_schedule_jobs SET paused = 1, "
      "paused_reason = 'paused', next_due_at = NULL, "
      'last_run_at = NULL, last_outcome = NULL, attach_to_session = 0, continuity = 0, '
      "context_from_json = '[]'",
    );
    // Resume controls preserve the due field. Recompute it from the retained
    // definition so a later explicit enable works without replaying missed work.
    final now = DateTime.now().toUtc();
    for (final job in await db.select(db.agentScheduleJobs).get()) {
      DateTime? due;
      try {
        due = parseSchedule(
          job.scheduleExpr,
          timeZone: job.timeZone,
          now: now,
        ).nextAfter(now, anchor: job.createdAt);
        // log-hygiene: ignore malformed recovered jobs stay paused with the UI's existing None fallback.
      } on FormatException {
        due = null;
      }
      await (db.update(db.agentScheduleJobs)
            ..where((row) => row.id.equals(job.id)))
          .write(AgentScheduleJobsCompanion(nextDueAt: Value(due)));
    }
    // Device identifiers and file ownership cannot be inherited by the target.
    await db.customStatement(
      'UPDATE tasks SET reminder_notification_id = NULL',
    );
    for (final table in [
      'runtime_v2_sync_aliases',
      'runtime_v2_file_cleanup_intents',
      'sync_generation_reconciliations',
      'private_file_leases',
      'private_file_operations',
      'private_file_references',
      'private_file_objects',
    ]) {
      if (await db.tableExists(table)) {
        await db.customStatement('DELETE FROM $table');
      }
    }
  });
}

Future<int> _markImportedRuntimeSyncPending(AppDatabase db) async {
  var count = 0;
  await db.transaction(() async {
    await db.customStatement(
      "UPDATE workspace_files SET sync_disposition = 'eligible' "
      "WHERE is_deleted = 0 AND sync_disposition NOT IN ('localOnly','repairRequired')",
    );
    final seeds = await _untouchedRuntimeSkillIds(db);
    for (final entry in {
      'projects': 'is_deleted = 0',
      'tasks': 'is_deleted = 0',
      'agent_skills': 'is_deleted = 0 AND ${_excludeSeedIds('id', seeds)}',
      'agent_skill_files':
          'is_deleted = 0 AND ${_excludeSeedIds('skill_id', seeds)} '
          'AND skill_id IN (SELECT id FROM agent_skills WHERE is_deleted = 0)',
      'workspace_files':
          "is_deleted = 0 AND sync_disposition NOT IN ('localOnly','repairRequired')",
    }.entries) {
      count += await db.customUpdate(
        'UPDATE ${entry.key} SET pending_sync = 1 '
        'WHERE ${entry.value} AND (sync_id IS NULL OR sync_id = \'\')',
        updateKind: UpdateKind.update,
      );
      final missing = await db
          .customSelect(
            'SELECT EXISTS(SELECT 1 FROM ${entry.key} WHERE ${entry.value} '
            "AND (sync_id IS NULL OR sync_id = '') AND pending_sync = 0) AS missing",
          )
          .getSingle();
      if (missing.read<int>('missing') != 0) {
        throw StateError('Runtime initial sync marking was incomplete');
      }
    }
  });
  return count;
}
