// SPDX-License-Identifier: MIT
part of 'workspace_storage_paths.dart';

/// A crashed staging operation remains owned by its device-local SQL record.
/// Stripe locks exclude cooperating engines; timestamps never grant cleanup.
final class WorkspacePublicationBusy implements Exception {
  const WorkspacePublicationBusy();
  @override
  String toString() => 'Workspace publication ownership is busy';
}

/// A byte descriptor close failed; its native outcome cannot be retried safely.
/// The exact stage, stripe lock and admission remain owned until process exit.
final class WorkspacePublicationByteSettlementUnknown
    extends FileSystemException {
  WorkspacePublicationByteSettlementUnknown(int code)
    : super(
        'Workspace byte descriptor settlement is unknown',
        null,
        OSError('Native byte descriptor close failed', code),
      );
}

// One storage graph owns the exact native descriptor. Each stage retains a
// distinct lease; recovery and another graph never inherit a writer's lease.
final class _WorkspacePublicationStripe {
  _WorkspacePublicationStripe(this.settle, this.isClosed);
  final Future<void> Function() settle;
  final bool Function() isClosed;
  int references = 0;
  bool quarantined = false;
  bool settled = false;
  Future<void>? closing;
  _WorkspacePublicationLease retain() {
    if (closing != null || quarantined || settled || isClosed()) {
      throw const WorkspacePublicationBusy();
    }
    references++;
    return _WorkspacePublicationLease(this);
  }

  Future<void> release() async {
    if (references > 1) {
      references--;
      return;
    }
    await (closing ??= _settleLast());
  }

  Future<void> _settleLast() async {
    try {
      await settle();
      references = 0;
      settled = true;
    } catch (error) {
      // Existing owners may explicitly retry retirement. The native lock
      // itself memoizes an unknown OS-close outcome; no descriptor is retried.
      quarantined = true;
      rethrow;
    } finally {
      closing = null;
    }
  }
}

final class _WorkspacePublicationLease {
  _WorkspacePublicationLease(this.stripe);
  final _WorkspacePublicationStripe stripe;
  bool settled = false;
  Future<void>? closing;
  Future<void> close() {
    if (settled) return Future<void>.value();
    return closing ??= _close();
  }

  Future<void> _close() async {
    try {
      await stripe.release();
      settled = true;
    } finally {
      closing = null;
    }
  }
}

final class _WorkspacePublicationOwner {
  _WorkspacePublicationOwner(this.record, this.lock, this.admission);
  final WorkspacePublicationStage record;
  final _WorkspacePublicationLease lock;
  final _WorkspaceAdmissionOwners? admission;
  RandomAccessFile? byteHandle;
  WorkspacePublicationByteSettlementUnknown? byteSettlementUnknown;
}

/// An exact journal-owned candidate in a legacy project vault.
final class WorkspaceProjectCandidate {
  const WorkspaceProjectCandidate(this.locator, this.file, this.fileUuid);
  final String locator;
  final File file;
  final String fileUuid;
}

extension WorkspacePublicationOwnership on WorkspaceStoragePaths {
  /// Binds the exact partition database before a writer prepares native bytes.
  /// Read-only capture storage cannot acquire publication authority.
  void bindPublicationDatabase(AppDatabase database) {
    if (_readOnly ||
        (_identity != null && _identity != database.localDataIdentity) ||
        (_publicationDatabase != null &&
            !identical(_publicationDatabase, database))) {
      throw const LocalDataWorkAdmissionException();
    }
    _publicationDatabase = database;
  }

  String _partitionKey(AppDatabase db) =>
      db.localDataIdentity.isGuest ? 'guest' : db.localDataIdentity.namespace!;

  Future<_WorkspacePublicationLease> _stageLock(
    AppDatabase db,
    String stageUuid, {
    bool shareLocal = false,
  }) async {
    final engineCurrent = OwnedFileLock.engineAdmissionFence();
    if (!engineCurrent()) throw const WorkspacePublicationBusy();
    final digest = sha256.convert(stageUuid.codeUnits).bytes;
    final stripe = ((digest[0] << 8) | digest[1]) % 4096;
    final lockFile = _isolatedRoot
        ? File(p.join('${root.path}.publication-locks', '$stripe.lock'))
        : await AppDirectories.getWorkspacePublicationLockFile(
            identity: db.localDataIdentity,
            stripe: stripe,
          );
    final key = p.normalize(p.absolute(lockFile.path));
    final existing = _publicationStripes[key];
    if (existing != null) {
      if (!shareLocal) throw const WorkspacePublicationBusy();
      final owned = await existing;
      if (!engineCurrent()) {
        throw const WorkspacePublicationBusy();
      }
      return owned.retain();
    }
    late final Future<_WorkspacePublicationStripe> acquisition;
    acquisition = () async {
      await _requireUnlinked(
        lockFile.parent.path,
        allowMissing: true,
        trustedRoot: _isolatedRoot
            ? trustedAppDataRoot
            : Directory(await trustedAppDataRoot.resolveSymbolicLinks()),
      );
      await lockFile.parent.create(recursive: true);
      _WorkspacePublicationStripe? ownedStripe;
      final lock = await OwnedFileLock.tryAcquire(
        lockFile,
        isCurrent: engineCurrent,
        purpose: OwnedFileLockPurpose.workspacePublication,
        canCloseOnDetach: () =>
            ownedStripe != null &&
            ownedStripe.references == 0 &&
            !ownedStripe.quarantined &&
            ownedStripe.closing == null,
      );
      if (lock == null) throw const WorkspacePublicationBusy();
      return ownedStripe = _WorkspacePublicationStripe(() async {
        await (_publicationCloser?.call(lock) ?? lock.close());
        if (identical(_publicationStripes[key], acquisition)) {
          unawaited(_publicationStripes.remove(key));
        }
      }, () => lock.admissionClosed);
    }();
    _publicationStripes[key] = acquisition;
    final _WorkspacePublicationStripe owned;
    try {
      owned = await acquisition;
    } catch (error) {
      if (identical(_publicationStripes[key], acquisition)) {
        unawaited(_publicationStripes.remove(key));
      }
      rethrow;
    }
    if (!engineCurrent()) {
      // No lease was published, so this original idle lock can be settled.
      await owned.release();
      throw const WorkspacePublicationBusy();
    }
    // Detach may have closed an idle lock between acquisition and handoff.
    // Never publish a lease for a descriptor whose close was already proved.
    return owned.retain();
  }

  Future<void> _requireUnlinked(
    String path, {
    bool allowMissing = false,
    Directory? trustedRoot,
  }) async {
    var current = p.normalize(p.absolute(path));
    final boundary = p.normalize(
      (trustedRoot ?? trustedAppDataRoot).absolute.path,
    );
    if (!p.isWithin(boundary, current)) {
      throw const FormatException('workspace_publication_path_invalid');
    }
    final leaf = current;
    while (!p.equals(current, boundary)) {
      final type = await FileSystemEntity.type(current, followLinks: false);
      if (type == FileSystemEntityType.link ||
          (type == FileSystemEntityType.notFound && !allowMissing) ||
          (type != FileSystemEntityType.notFound &&
              type != FileSystemEntityType.directory &&
              !(current == leaf && type == FileSystemEntityType.file))) {
        throw const FormatException('workspace_publication_path_invalid');
      }
      current = p.dirname(current);
    }
  }

  void _validateStage(AppDatabase db, WorkspacePublicationStage record) {
    final expected = record.storageKind == 'workspace'
        ? p.join(record.fileUuid, 'pulled-${record.stageUuid}.blob')
        : record.locator;
    final agentCandidate =
        record.storageKind == 'agentWorkspace' &&
        RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(record.rootId) &&
        p.dirname(record.locator) == record.rootId &&
        RegExp(
          '^publication-${record.stageUuid}\\.[a-zA-Z0-9]{1,16}\$',
        ).hasMatch(p.basename(record.locator));
    final projectCandidate =
        record.storageKind == 'projectVault' &&
        RegExp(
          r'^(?:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}|[1-9][0-9]*)$',
        ).hasMatch(record.rootId) &&
        p.dirname(record.locator) == record.rootId &&
        p.join(record.rootId, p.basename(record.locator)) == record.locator &&
        RegExp(
          '^publication-${record.stageUuid}\\.[a-zA-Z0-9]{1,16}\$',
        ).hasMatch(p.basename(record.locator));
    if (record.partitionKey != _partitionKey(db) ||
        !(record.storageKind == 'workspace' && record.rootId == 'workspace' ||
            projectCandidate ||
            agentCandidate) ||
        record.locator != expected ||
        record.temporaryLocator != '$expected.tmp') {
      throw const FormatException('workspace_publication_owner_invalid');
    }
    // Also validates UUID/revision shape and rejects aliases/traversal.
    pathFor(record.fileUuid, 1);
    if (!RegExp(
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
    ).hasMatch(record.fileUuid)) {
      throw const FormatException('workspace_publication_owner_invalid');
    }
    if (!RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
    ).hasMatch(record.stageUuid)) {
      throw const FormatException('workspace_publication_owner_invalid');
    }
  }

  Future<String> _candidateAbsolute(
    AppDatabase database,
    WorkspacePublicationStage record,
    String locator,
  ) async {
    _validateStage(database, record);
    if (record.storageKind == 'workspace') return absolute(locator);
    if (record.storageKind == 'agentWorkspace') {
      final agents = await AppDirectories.getAgentWorkspacesDirectory(
        identity: database.localDataIdentity,
      );
      return p.join(agents.path, locator);
    }
    final vaults = await AppDirectories.getProjectVaultsDirectory(
      identity: database.localDataIdentity,
      create: false,
    );
    return p.join(vaults.path, locator);
  }

  Future<bool> _stageReferenced(
    AppDatabase db,
    String locator, {
    WorkspacePublicationStage? record,
  }) async {
    final reference = record != null && record.storageKind != 'workspace'
        ? await _candidateAbsolute(db, record, locator)
        : locator;
    final result = await db
        .customSelect(
          'SELECT EXISTS(SELECT 1 FROM workspace_files WHERE storage_path = ?) '
          'OR EXISTS(SELECT 1 FROM workspace_file_revisions WHERE storage_path = ?) '
          'OR EXISTS(SELECT 1 FROM project_files WHERE file_path = ?) '
          'OR EXISTS(SELECT 1 FROM project_file_revisions WHERE file_path = ?) '
          'OR EXISTS(SELECT 1 FROM agent_workspace_files WHERE file_path = ?) '
          'OR EXISTS(SELECT 1 FROM agent_artifact_revisions WHERE file_path = ?) '
          'OR EXISTS(SELECT 1 FROM attachments WHERE file_path = ? OR thumbnail_path = ?) '
          'OR EXISTS(SELECT 1 FROM private_file_references WHERE legacy_locator = ?) AS referenced',
          variables: [
            for (var index = 0; index < 9; index++)
              Variable.withString(reference),
          ],
        )
        .getSingle();
    return result.read<bool>('referenced');
  }

  /// Plans a unique candidate durably before native write/rename. The caller
  /// must consume its ownership inside the final metadata transaction.
  Future<String> writeOwnedUnique(String fileUuid, Uint8List bytes) =>
      _writeOwnedCandidate(fileUuid, bytes);

  Future<WorkspaceProjectCandidate> writeOwnedProject({
    required String rootId,
    required String fileUuid,
    required List<int> bytes,
    required String extension,
  }) async {
    final suffix = RegExp(r'^[a-zA-Z0-9]{1,16}$').hasMatch(extension)
        ? extension
        : 'blob';
    final locator = await _writeOwnedCandidate(
      fileUuid,
      bytes,
      storageKind: 'projectVault',
      rootId: rootId,
      extension: suffix,
    );
    try {
      final record = _publicationOwners[locator]!.record;
      return WorkspaceProjectCandidate(
        locator,
        File(await _candidateAbsolute(_publicationDatabase!, record, locator)),
        fileUuid,
      );
    } catch (error, stack) {
      await rejectPublication(locator, preservePrimaryFailure: true);
      Error.throwWithStackTrace(error, stack);
    }
  }

  Future<T> publishAgent<T>({
    required String runIdentity,
    required String fileName,
    required int runId,
    required List<int> bytes,
    required Future<T> Function(File) commit,
    String? sourceLocator,
    int? workspaceFileId,
    int? expectedRevision,
  }) => runAdmitted(() async {
    AppLogger.instance.event(
      LogEvents.storageFileJournalStarted,
      fields: {
        'runId': LogValue.count(runId),
        'phase': LogValue.token('prepare'),
      },
    );
    final locator = await _writeOwnedCandidate(
      WorkspaceStoragePaths._uuid.v4(),
      bytes,
      storageKind: 'agentWorkspace',
      rootId: runIdentity,
      extension:
          RegExp(
            r'^[a-zA-Z0-9]{1,16}$',
          ).hasMatch(p.extension(fileName).replaceFirst('.', ''))
          ? p.extension(fileName).replaceFirst('.', '')
          : 'blob',
      sourceLocator: sourceLocator,
      runId: runId,
      workspaceFileId: workspaceFileId,
      expectedRevision: expectedRevision,
    );
    final db = _publicationDatabase!;
    final record = _publicationOwners[locator]!.record;
    try {
      final result = await db.transaction(() async {
        final result = await commit(
          File(await _candidateAbsolute(db, record, locator)),
        );
        await consumePublication(locator);
        if (sourceLocator != null && workspaceFileId != null) {
          final agents = await AppDirectories.getAgentWorkspacesDirectory(
            identity: db.localDataIdentity,
          );
          if (!p.isWithin(agents.path, sourceLocator)) {
            throw const FormatException('workspace_publication_source_invalid');
          }
          await db
              .into(db.localFileCleanupIntents)
              .insertOnConflictUpdate(
                LocalFileCleanupIntentsCompanion.insert(
                  ownerNamespace: db.localDataIdentity.namespace ?? 'guest',
                  rootKind: 'agentWorkspace',
                  relativePath: p.relative(sourceLocator, from: agents.path),
                ),
              );
        }
        return result;
      });
      await finishPublication(locator);
      AppLogger.instance.event(
        LogEvents.storageFileJournalOk,
        fields: {
          'runId': LogValue.count(runId),
          'phase': LogValue.token('committed'),
        },
      );
      return result;
    } catch (error, stack) {
      AppLogger.instance.event(
        LogEvents.storageFileJournalDegraded,
        fields: {
          'runId': LogValue.count(runId),
          'phase': LogValue.token('settlement'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
      // Referenced candidates are never unlinked, including a commit whose
      // native lock close could not be proved. The retained owner reports it.
      await rejectPublication(locator, preservePrimaryFailure: true);
      Error.throwWithStackTrace(error, stack);
    }
  });

  Future<String> _writeOwnedCandidate(
    String fileUuid,
    List<int> bytes, {
    File? source,
    String? sourceHash,
    String storageKind = 'workspace',
    String rootId = 'workspace',
    String extension = 'blob',
    String? sourceLocator,
    int? runId,
    int? workspaceFileId,
    int? expectedRevision,
  }) => runAdmitted(() async {
    final db = _publicationDatabase;
    if (db == null) throw const LocalDataWorkAdmissionException();
    pathFor(fileUuid, 1);
    final stageUuid =
        _publicationStageUuid?.call() ?? WorkspaceStoragePaths._uuid.v4();
    if (!RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
    ).hasMatch(stageUuid)) {
      throw const FormatException('workspace_publication_owner_invalid');
    }
    final locator = storageKind == 'workspace'
        ? p.join(fileUuid, 'pulled-$stageUuid.blob')
        : p.join(rootId, 'publication-$stageUuid.$extension');
    final lock = await _stageLock(db, stageUuid, shareLocal: true);
    final admission =
        (Zone.current[WorkspaceStoragePaths._admissionZoneKey]
                as _WorkspaceAdmissionScope?)
            ?.owners;
    admission?.retain();
    var planned = false;
    try {
      await db
          .into(db.workspacePublicationStages)
          .insert(
            WorkspacePublicationStagesCompanion.insert(
              stageUuid: stageUuid,
              partitionKey: _partitionKey(db),
              capturedGeneration: _admissionGeneration ?? 0,
              storageKind: storageKind,
              rootId: rootId,
              fileUuid: fileUuid,
              locator: locator,
              temporaryLocator: '$locator.tmp',
              phase: 'planned',
              sourceLocator: Value(sourceLocator),
              runId: Value(runId),
              workspaceFileId: Value(workspaceFileId),
              expectedRevision: Value(expectedRevision),
              expectedHash: Value(
                sourceHash ?? sha256.convert(bytes).toString(),
              ),
            ),
          );
      final record = await (db.select(
        db.workspacePublicationStages,
      )..where((t) => t.stageUuid.equals(stageUuid))).getSingle();
      _publicationOwners[locator] = _WorkspacePublicationOwner(
        record,
        lock,
        admission,
      );
      planned = true;
      _validateStage(db, record);
      final target = await _candidateAbsolute(db, record, locator);
      final temporary = await _candidateAbsolute(db, record, '$locator.tmp');
      await _requireUnlinked(target, allowMissing: true);
      await Directory(p.dirname(target)).create(recursive: true);
      // Both target and temporary locator are immutable, journal-owned,
      // and unrelated to any numeric revision another writer may publish.
      for (final candidate in [locator, '$locator.tmp']) {
        if (await FileSystemEntity.type(
              await _candidateAbsolute(db, record, candidate),
              followLinks: false,
            ) !=
            FileSystemEntityType.notFound) {
          throw const FormatException('workspace_publication_candidate_exists');
        }
      }
      final temp = File(temporary);
      await _writeNativeCandidate(
        _publicationOwners[locator]!,
        temp,
        bytes,
        source: source,
      );
      await temp.rename(target);
      final fingerprint = await sha256.bind(File(target).openRead()).first;
      if (fingerprint.toString() != record.expectedHash) {
        throw const FormatException('workspace_publication_hash_mismatch');
      }
      await (db.update(
        db.workspacePublicationStages,
      )..where((t) => t.stageUuid.equals(stageUuid))).write(
        const WorkspacePublicationStagesCompanion(phase: Value('written')),
      );
      return locator;
    } catch (error, stack) {
      AppLogger.instance.event(
        LogEvents.storageFileJournalDegraded,
        fields: {
          'operationId': LogValue.token(stageUuid),
          'phase': LogValue.token('prepare'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
      if (planned) {
        await rejectPublication(locator, preservePrimaryFailure: true);
      } else {
        try {
          await _closePublicationLock(lock);
          admission?.release();
        } on OwnedFileLockSettlementUnknown {
          _unsettledPublicationLocks.add(lock);
          AppLogger.instance.event(
            LogEvents.syncLocalOrphanCleanupFailed,
            fields: {
              'cleanupFailureType': LogValue.token(
                'ownership_settlement_unknown',
              ),
            },
          );
        }
      }
      Error.throwWithStackTrace(error, stack);
    }
  });

  Future<void> _writeNativeCandidate(
    _WorkspacePublicationOwner owner,
    File temporary,
    List<int> bytes, {
    File? source,
  }) async {
    final handle = await temporary.open(mode: FileMode.writeOnly);
    owner.byteHandle = handle;
    Object? writeError;
    StackTrace? writeStack;
    try {
      if (source == null) {
        await handle.writeFrom(bytes);
      } else {
        await for (final chunk in source.openRead()) {
          checkReadCurrent();
          await handle.writeFrom(chunk);
        }
      }
      await handle.flush();
    } catch (error, stack) {
      writeError = error;
      writeStack = stack;
    }
    try {
      // Retain the exposed descriptor through the real close Future. A close
      // failure is never treated as a settled failed write or retried handle.
      await handle.close();
      owner.byteHandle = null;
    } catch (error, stack) {
      final unknown = WorkspacePublicationByteSettlementUnknown(
        error is FileSystemException ? error.osError?.errorCode ?? -1 : -1,
      );
      owner.byteSettlementUnknown = unknown;
      if (writeError != null) {
        Error.throwWithStackTrace(writeError, writeStack!);
      }
      Error.throwWithStackTrace(unknown, stack);
    }
    if (writeError != null) Error.throwWithStackTrace(writeError, writeStack!);
  }

  /// Consumes a candidate only with its installed reference, in the owning
  /// metadata transaction. Native lifetime remains held until SQL settles.
  Future<void> consumePublication(String locator) async {
    final db = _publicationDatabase!;
    final owner = _publicationOwners[locator];
    if (owner == null) throw const LocalDataWorkAdmissionException();
    _validateStage(db, owner.record);
    final persisted =
        await (db.select(db.workspacePublicationStages)
              ..where((t) => t.stageUuid.equals(owner.record.stageUuid)))
            .getSingleOrNull();
    final expected = owner.record;
    if (persisted == null ||
        persisted.partitionKey != expected.partitionKey ||
        persisted.capturedGeneration != expected.capturedGeneration ||
        persisted.storageKind != expected.storageKind ||
        persisted.rootId != expected.rootId ||
        persisted.fileUuid != expected.fileUuid ||
        persisted.locator != expected.locator ||
        persisted.temporaryLocator != expected.temporaryLocator ||
        persisted.phase != 'written' ||
        persisted.sourceLocator != expected.sourceLocator ||
        persisted.expectedRevision != expected.expectedRevision ||
        persisted.expectedHash != expected.expectedHash ||
        persisted.runId != expected.runId ||
        persisted.workspaceFileId != expected.workspaceFileId) {
      throw const FormatException('workspace_publication_owner_changed');
    }
    if (!await _stageReferenced(db, locator, record: owner.record)) {
      throw const FormatException('workspace_publication_reference_missing');
    }
    await (db.delete(
      db.workspacePublicationStages,
    )..where((t) => t.stageUuid.equals(owner.record.stageUuid))).go();
  }

  /// Joins native lifetime after successful SQL commit. A failed descriptor
  /// close stays visible and the owner is retained; no close credit is guessed.
  Future<void> finishPublication(String locator) async {
    final owner = _publicationOwners[locator];
    if (owner == null) throw const LocalDataWorkAdmissionException();
    if (owner.byteSettlementUnknown case final unknown?) throw unknown;
    if (owner.byteHandle != null) throw const WorkspacePublicationBusy();
    await _closePublicationLock(owner.lock);
    owner.admission?.release();
    _publicationOwners.remove(locator);
  }

  Future<void> _deleteStage(
    AppDatabase db,
    WorkspacePublicationStage record,
  ) async {
    await db.transaction(() async {
      // Keep the write lock through reference proof and native unlink.
      await db.customStatement(
        'UPDATE workspace_publication_stages SET phase=phase WHERE stage_uuid=?',
        [record.stageUuid],
      );
      _validateStage(db, record);
      if (await _stageReferenced(db, record.locator, record: record)) {
        throw const FormatException('workspace_publication_still_referenced');
      }
      for (final locator in [record.temporaryLocator, record.locator]) {
        final candidate = await _candidateAbsolute(db, record, locator);
        await _requireUnlinked(candidate, allowMissing: true);
        final type = await FileSystemEntity.type(candidate, followLinks: false);
        if (type == FileSystemEntityType.notFound) continue;
        if (type != FileSystemEntityType.file) {
          throw const FormatException('workspace_publication_path_invalid');
        }
        await File(candidate).delete();
      }
    });
  }

  Future<void> _forgetStage(AppDatabase db, String stageUuid) => (db.delete(
    db.workspacePublicationStages,
  )..where((t) => t.stageUuid.equals(stageUuid))).go();

  /// Preserves the caller's original typed CAS/guard error. Failed cleanup is
  /// separately observable and retains exact durable retry ownership.
  Future<void> rejectPublication(
    String locator, {
    bool preservePrimaryFailure = false,
  }) async {
    final db = _publicationDatabase!;
    final owner = _publicationOwners[locator];
    if (owner == null) throw const LocalDataWorkAdmissionException();
    var cleanupComplete = false;
    try {
      await (db.update(
        db.workspacePublicationStages,
      )..where((t) => t.stageUuid.equals(owner.record.stageUuid))).write(
        const WorkspacePublicationStagesCompanion(
          phase: Value('cleanupPending'),
        ),
      );
      if (owner.byteSettlementUnknown case final unknown?) throw unknown;
      if (owner.byteHandle != null) throw const WorkspacePublicationBusy();
      await _deleteStage(db, owner.record);
      cleanupComplete = true;
    } catch (error, stack) {
      AppLogger.instance.event(
        LogEvents.syncLocalOrphanCleanupDegraded,
        fields: {'cleanupFailureType': LogValue.errorType(error)},
        error: error,
        stackTrace: stack,
      );
      // The persistent row is still the cleanup owner. Settled failed delete
      // is not successful cleanup, nor native I/O that remains in flight.
    }
    try {
      await finishPublication(locator);
      if (cleanupComplete) await _forgetStage(db, owner.record.stageUuid);
    } on OwnedFileLockSettlementUnknown catch (error, stack) {
      AppLogger.instance.event(
        LogEvents.syncLocalOrphanCleanupFailed,
        fields: {'cleanupFailureType': LogValue.errorType(error)},
        error: error,
        stackTrace: stack,
      );
      if (!preservePrimaryFailure) rethrow;
      // The owner and its real admission credit remain retained. The caller
      // can preserve its typed error without claiming descriptor settlement.
    } catch (error, stack) {
      AppLogger.instance.event(
        LogEvents.syncLocalOrphanCleanupDegraded,
        fields: {'cleanupFailureType': LogValue.errorType(error)},
        error: error,
        stackTrace: stack,
      );
      if (!preservePrimaryFailure) rethrow;
    }
  }

  Future<T> withProjectCandidate<T>(
    WorkspaceProjectCandidate candidate,
    Future<T> Function() action,
  ) async {
    try {
      return await action();
    } catch (error, stack) {
      if (_publicationOwners.containsKey(candidate.locator)) {
        await rejectPublication(
          candidate.locator,
          preservePrimaryFailure: true,
        );
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Closed-partition recovery owns a bounded batch, then checks the next one.
  /// It never cleans by journal age, numeric revision, or whole file UUID.
  /// A cooperating live engine's stripe is busy and blocks readiness; an
  /// interrupted process has released its descriptor so its exact stage can
  /// be retried. These portable path checks do not claim native O_NOFOLLOW.
  Future<void> recoverPublicationStages({required AppDatabase database}) async {
    void requireOwner() {
      if ((_identity != null && _identity != database.localDataIdentity) ||
          !isQuiescentMaintenanceOwned(database.localDataIdentity)) {
        throw const LocalDataWorkAdmissionException();
      }
    }

    requireOwner();
    while (true) {
      final rows =
          await (database.select(database.workspacePublicationStages)
                ..orderBy([(t) => OrderingTerm.asc(t.createdAt)])
                ..limit(128))
              .get();
      requireOwner();
      if (rows.isEmpty) return;
      for (final record in rows) {
        requireOwner();
        AppLogger.instance.event(
          LogEvents.storageFileJournalStarted,
          fields: {
            'phase': LogValue.token(record.phase),
            'operationId': LogValue.token(record.stageUuid),
            'count': LogValue.count(1),
          },
        );
        _validateStage(database, record);
        final lock = await _stageLock(database, record.stageUuid);
        var cleanupComplete = false;
        try {
          requireOwner();
          final current =
              await (database.select(database.workspacePublicationStages)
                    ..where((t) => t.stageUuid.equals(record.stageUuid)))
                  .getSingleOrNull();
          requireOwner();
          if (current == null) continue;
          if (current != record) {
            throw const FormatException('workspace_publication_owner_changed');
          }
          await (database.update(
            database.workspacePublicationStages,
          )..where((t) => t.stageUuid.equals(record.stageUuid))).write(
            const WorkspacePublicationStagesCompanion(
              phase: Value('cleanupPending'),
            ),
          );
          requireOwner();
          await _deleteStage(database, record);
          requireOwner();
          cleanupComplete = true;
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.storageFileJournalDegraded,
            fields: {
              'operationId': LogValue.token(record.stageUuid),
              'phase': LogValue.token(record.phase),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
            },
          );
          rethrow;
        } finally {
          try {
            await _closePublicationLock(lock);
          } on OwnedFileLockSettlementUnknown {
            _unsettledPublicationLocks.add(lock);
            rethrow;
          }
        }
        requireOwner();
        if (cleanupComplete) {
          await _forgetStage(database, record.stageUuid);
          AppLogger.instance.event(
            LogEvents.storageFileJournalOk,
            fields: {
              'phase': LogValue.token('recovered'),
              'count': LogValue.count(1),
            },
          );
        }
      }
    }
  }
}
