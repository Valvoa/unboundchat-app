// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart'
    show
        OrderingTerm,
        Value,
        Variable,
        BooleanExpressionOperators,
        ComparableExpr;
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../../core/database/database.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../core/local_data/local_data_partition_controller.dart';
import '../../../core/storage/owned_file_lock.dart';
import '../../../core/utils/app_directories.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../domain/workspace_file_store.dart';

part 'workspace_publication_stages.dart';

/// Keeps opaque revision blobs inside the active local-data partition.
class WorkspaceStoragePaths {
  WorkspaceStoragePaths(
    Directory root, {
    LocalDataIdentity? identity,
    LocalDataWorkAdmissionBarrier? admission,
    int? admissionGeneration,
    bool readOnly = false,
    bool isolatedRoot = true,
    Directory? trustedAppDataRoot,
    Future<void> Function(OwnedFileLock)? publicationCloser,
    String Function()? publicationStageUuid,
  }) : root = root.absolute,
       _identity = identity,
       _admission = admission,
       _admissionGeneration = admissionGeneration ?? admission?.graphGeneration,
       _readOnly = readOnly,
       _isolatedRoot = isolatedRoot,
       trustedAppDataRoot =
           trustedAppDataRoot?.absolute ??
           (isolatedRoot
               ? root.absolute.parent
               : throw ArgumentError(
                   'Production storage requires the trusted app-data root',
                 )),
       _publicationCloser = publicationCloser,
       _publicationStageUuid = publicationStageUuid {
    if (!isolatedRoot &&
        (publicationCloser != null || publicationStageUuid != null)) {
      throw ArgumentError('Production publication cannot replace native close');
    }
  }

  final LocalDataIdentity? _identity;
  final LocalDataWorkAdmissionBarrier? _admission;
  final int? _admissionGeneration;
  final bool _readOnly;
  bool _maintenanceOnly = false;
  final bool _isolatedRoot;

  /// Trusted platform boundary; system-owned ancestors are never inspected.
  final Directory trustedAppDataRoot;
  // Explicit synthetic roots alone may model held/unknown close in fixtures.
  final Future<void> Function(OwnedFileLock)? _publicationCloser;
  final String Function()? _publicationStageUuid;
  Future<void> _closePublicationLock(_WorkspacePublicationLease lease) =>
      lease.close();
  final Map<String, Future<_WorkspacePublicationStripe>> _publicationStripes =
      {};
  AppDatabase? _publicationDatabase;
  final Map<String, _WorkspacePublicationOwner> _publicationOwners = {};
  final List<_WorkspacePublicationLease> _unsettledPublicationLocks = [];
  final Set<_WorkspaceReadCleanupDebt> _readCleanupDebts = {};
  static final Object _admissionZoneKey = Object();
  static final Map<String, _WorkspaceCleanupFence> _cleanupFences = {};

  _WorkspaceCleanupFence get _cleanupFence => _cleanupFences.putIfAbsent(
    p.normalize(root.absolute.path),
    _WorkspaceCleanupFence.new,
  );

  /// Cleanup authority belongs to the captured account, never a row locator.
  void requireCleanupIdentity(AppDatabase database) {
    if (_identity != null && _identity != database.localDataIdentity) {
      throw const LocalDataWorkAdmissionException();
    }
  }

  /// A reader or publisher already using this root keeps its bytes. Debt is
  /// retried later rather than upgrading that operation's shared ownership.
  Future<bool> runCleanupIfIdle(Future<void> Function() action) async {
    final fence = _cleanupFence;
    if (fence.readers != 0 || fence.cleanup != null) return false;
    final done = Completer<void>();
    fence.cleanup = done;
    try {
      await _runAdmitted(action, retiring: true);
      return true;
    } finally {
      fence.cleanup = null;
      done.complete();
    }
  }

  /// Retains cleanup in this exact active invocation, without admitting I/O.
  /// A failed or absent native join preserves the original lease and owner.
  void retainReadCleanupDebt({
    required Object owner,
    required Future<void> actualRetirement,
  }) {
    final scope = Zone.current[_admissionZoneKey] as _WorkspaceAdmissionScope?;
    if (scope == null || !scope.active || !identical(scope.storage, this)) {
      throw const LocalDataWorkAdmissionException();
    }
    final debt = _WorkspaceReadCleanupDebt(
      owner,
      actualRetirement,
      scope.owners,
    );
    scope.owners.retain();
    _readCleanupDebts.add(debt);
    unawaited(
      actualRetirement.then<void>(
        (_) {
          if (_readCleanupDebts.remove(debt)) {
            debt.owners.release();
          }
        },
        onError: (Object error) {
          AppLogger.instance.event(
            LogEvents.uiAsyncDependencyDegraded,
            fields: {
              'entityKind': LogValue.token('workspace_storage_paths'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
            },
            error: error,
          );

          // The owning extraction reports cleanup debt. A failed join cannot
          // release this original graph lease or admit a new generation.
        },
      ),
    );
  }

  /// Retains the existing partition work lease through bytes and row commit.
  /// Nested calls from the same operation share its lease; none waits on the
  /// partition controller or reacquires authority after admission closes.
  Future<T> runAdmitted<T>(Future<T> Function() action) => _runAdmitted(action);

  Future<T> _runAdmitted<T>(
    Future<T> Function() action, {
    bool retiring = false,
  }) async {
    if (OwnedFileLock.isEngineDetached) throw const WorkspacePublicationBusy();
    if (_readOnly) throw const LocalDataWorkAdmissionException();
    if (_maintenanceOnly) checkReadCurrent();
    final admission = _admission;
    final fence = _cleanupFence;
    final inherited =
        Zone.current[_admissionZoneKey] as _WorkspaceAdmissionScope?;
    if (inherited != null && !inherited.active) {
      throw const LocalDataWorkAdmissionException();
    }
    _WorkspaceAdmissionOwners owners;
    if (inherited != null &&
        identical(inherited.owners.fence, fence) &&
        identical(inherited.storage._admission, admission) &&
        inherited.storage._identity == _identity &&
        inherited.storage._admissionGeneration == _admissionGeneration) {
      owners = inherited.owners;
    } else {
      if (!retiring) {
        while (fence.cleanup != null) {
          await fence.cleanup!.future;
        }
      }
      admission?.requireGeneration(_identity!, _admissionGeneration!);
      final lease = admission?.acquire(_identity!);
      fence.readers++;
      owners = _WorkspaceAdmissionOwners(lease, fence);
    }
    final scope = _WorkspaceAdmissionScope(this, owners);
    owners.retain();
    try {
      return await runZoned(action, zoneValues: {_admissionZoneKey: scope});
    } finally {
      scope.active = false;
      owners.release();
    }
  }

  final Directory root;
  static const _uuid = Uuid();

  /// Rechecks a captured graph between bounded read/extraction steps.
  void checkReadCurrent() {
    if (_maintenanceOnly && !isQuiescentMaintenanceOwned(_identity!)) {
      throw const LocalDataWorkAdmissionException();
    }
    if (_readCleanupDebts.isNotEmpty) {
      throw const LocalDataWorkAdmissionCloseException();
    }
    final admission = _admission;
    if (admission != null) {
      admission.requireGeneration(_identity!, _admissionGeneration!);
    }
  }

  static Future<WorkspaceStoragePaths> forIdentity(
    LocalDataIdentity identity, {
    LocalDataWorkAdmissionBarrier? admission,
    int? admissionGeneration,
  }) async {
    final generation = admissionGeneration ?? admission?.graphGeneration;
    final app = await AppDirectories.getAppDataDirectory();
    return WorkspaceStoragePaths(
      Directory(
        identity.isGuest
            ? p.join(app.path, 'workspace_v2', 'guest')
            : p.join(app.path, 'workspace_v2', 'accounts', identity.namespace!),
      ),
      identity: identity,
      admission: admission,
      admissionGeneration: generation,
      readOnly: admission == null,
      isolatedRoot: false,
      trustedAppDataRoot: app,
    );
  }

  /// A closed controller owns reset copies; this cannot open ordinary admission.
  static Future<WorkspaceStoragePaths> forMaintenance(AppDatabase db) async {
    if (!isQuiescentMaintenanceOwned(db.localDataIdentity)) {
      throw const LocalDataWorkAdmissionException();
    }
    final paths = await forIdentity(db.localDataIdentity);
    final result = WorkspaceStoragePaths(
      paths.root,
      identity: db.localDataIdentity,
      isolatedRoot: false,
      trustedAppDataRoot: paths.trustedAppDataRoot,
    ).._maintenanceOnly = true;
    result.checkReadCurrent();
    result.bindPublicationDatabase(db);
    return result;
  }

  /// Stream a validated source so intentionally local oversized files need no
  /// whole-file allocation. The existing journal owns every destination.
  Future<String> copyOwned(String fileUuid, String source) =>
      runAdmitted(() async {
        checkReadCurrent();
        await _requireUnlinked(source);
        if (await FileSystemEntity.type(source, followLinks: false) !=
            FileSystemEntityType.file) {
          throw const FormatException('workspace_publication_source_invalid');
        }
        final hash = await sha256.bind(File(source).openRead()).first;
        checkReadCurrent();
        return _writeOwnedCandidate(
          fileUuid,
          const [],
          source: File(source),
          sourceHash: hash.toString(),
        );
      });

  String pathFor(String fileUuid, int revision) {
    // UUIDs and revision numbers, never model-supplied paths, reach the OS.
    if (!RegExp(r'^[0-9a-fA-F-]{36}$').hasMatch(fileUuid) || revision < 1) {
      throw const FormatException('workspace_path_invalid');
    }
    return p.join(root.path, fileUuid, '$revision.blob');
  }

  Future<String> writeAtomic(String fileUuid, int revision, Uint8List bytes) =>
      _writeAtomicTo(pathFor(fileUuid, revision), bytes);

  /// Writes [bytes] for [fileUuid] at a locator no revision number maps to.
  ///
  /// For bytes written ahead of the transaction that records them, such as a
  /// sync pull or a legacy project write: another writer may be creating the
  /// same revision number's blob at the same moment, and these bytes must
  /// never replace it. The caller records the returned locator, or
  /// [discard]s it.
  Future<String> writeUnique(String fileUuid, Uint8List bytes) =>
      _publicationDatabase == null
      ? _writeAtomicTo(
          p.join(p.dirname(pathFor(fileUuid, 1)), 'pulled-${_uuid.v4()}.blob'),
          bytes,
        )
      : writeOwnedUnique(fileUuid, bytes);

  /// Deletes the blob at [locator], which no row references.
  Future<void> discard(String locator) => _discard(locator);

  /// Retention cleanup preserves bytes still owned by another alias or stage.
  /// The strict publication discard contract remains unchanged.
  Future<void> discardUnreferenced(String locator) =>
      _discard(locator, preserveReferences: true);

  /// Retry exact forgotten revisions, including debt from a prior process.
  Future<void> reclaimForgottenRevisions({
    DateTime Function()? now,
  }) => runAdmitted(() async {
    final db = _publicationDatabase!;
    if (db.isInsideTransaction) return;
    final clock = now ?? DateTime.now;
    final rows =
        await (db.select(db.localFileCleanupIntents)
              ..where(
                (r) =>
                    r.ownerNamespace.equals(
                      db.localDataIdentity.namespace ?? 'guest',
                    ) &
                    r.rootKind.equals('workspace') &
                    r.nextAttemptAt.isSmallerOrEqualValue(clock()),
              )
              ..limit(256))
            .get();
    for (final row in rows) {
      try {
        await db.transaction(() async {
          await db.customStatement(
            'UPDATE local_file_cleanup_intents SET attempt_count=attempt_count WHERE owner_namespace=? AND root_kind=? AND relative_path=?',
            [row.ownerNamespace, row.rootKind, row.relativePath],
          );
          await discardUnreferenced(row.relativePath);
          await (db.delete(db.localFileCleanupIntents)..where(
                (r) =>
                    r.ownerNamespace.equals(row.ownerNamespace) &
                    r.rootKind.equals(row.rootKind) &
                    r.relativePath.equals(row.relativePath),
              ))
              .go();
        });
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.syncLocalOrphanCleanupDegraded,
          fields: {
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
        );
        await (db.update(db.localFileCleanupIntents)..where(
              (r) =>
                  r.ownerNamespace.equals(row.ownerNamespace) &
                  r.rootKind.equals(row.rootKind) &
                  r.relativePath.equals(row.relativePath),
            ))
            .write(
              LocalFileCleanupIntentsCompanion(
                attemptCount: Value(row.attemptCount + 1),
                nextAttemptAt: Value(
                  clock().add(
                    Duration(minutes: 1 << row.attemptCount.clamp(0, 8)),
                  ),
                ),
                lastErrorCode: const Value(AppErrorCode.asyncReadFailed),
              ),
            );
      }
    }
  });

  Future<void> _discard(String locator, {bool preserveReferences = false}) =>
      runAdmitted(() async {
        if (_publicationOwners.containsKey(locator)) {
          if (preserveReferences) return;
          return rejectPublication(locator);
        }
        final database = _publicationDatabase;
        if (database != null) {
          final pending = await (database.select(
            database.workspacePublicationStages,
          )..where((t) => t.locator.equals(locator))).getSingleOrNull();
          if (pending != null || await _stageReferenced(database, locator)) {
            if (preserveReferences) return;
            throw const LocalDataWorkAdmissionException();
          }
        }
        final target = absolute(locator);
        await _requireUnlinked(target, allowMissing: true);
        final type = await FileSystemEntity.type(target, followLinks: false);
        if (type == FileSystemEntityType.file) {
          await File(target).delete();
        } else if (type != FileSystemEntityType.notFound) {
          throw const FormatException('workspace_cleanup_type_invalid');
        }
      });

  Future<String> _writeAtomicTo(String target, Uint8List bytes) =>
      runAdmitted(() async {
        final parent = Directory(p.dirname(target));
        await parent.create(recursive: true);
        final temporary = File('$target.${_uuid.v4()}.tmp');
        try {
          await temporary.writeAsBytes(bytes, flush: true);
          await temporary.rename(target);
          return p.relative(target, from: root.path);
        } finally {
          if (await temporary.exists()) await temporary.delete();
        }
      });

  /// Copies the bytes behind a v58 pointer row into this store.
  ///
  /// Sync uploads only locators relative to [root], so a pointer row must own
  /// a copy before it can be marked for sync. [source] must resolve inside
  /// [allowedRoot], the old storage root its legacy id vouches for. Without a
  /// [revision] the copy takes a locator of its own (see [writeUnique]).
  Future<AdoptedWorkspaceBlob> adoptLegacyBytes({
    required String fileUuid,
    int? revision,
    required String source,
    required Directory allowedRoot,
    int maxBytes = 25 * 1024 * 1024,
  }) => runAdmitted(() async {
    final identity = _identity ?? _publicationDatabase?.localDataIdentity;
    final canonicalSource = await validatedLegacyPath(
      source: source,
      allowedRoot: allowedRoot,
      identity: identity ?? const LocalDataIdentity.guest(),
    );
    final builder = BytesBuilder(copy: false);
    checkReadCurrent();
    await for (final chunk in File(canonicalSource).openRead()) {
      checkReadCurrent();
      if (builder.length + chunk.length > maxBytes) {
        throw const FileSystemException(
          'Workspace adoption exceeds size limit',
        );
      }
      builder.add(chunk);
    }
    checkReadCurrent();
    final bytes = builder.takeBytes();
    return AdoptedWorkspaceBlob(
      locator: revision == null || _publicationDatabase != null
          ? await writeUnique(fileUuid, bytes)
          : await writeAtomic(fileUuid, revision, bytes),
      sizeBytes: bytes.length,
      contentHash: sha256.convert(bytes).toString(),
    );
  });

  /// Validates a legacy pointer beneath its partition's selected old root.
  /// Linked components and Guest's nested account roots are never admitted.
  /// Portable path checks precede I/O; they are not native O_NOFOLLOW opens.
  Future<String> validatedLegacyPath({
    required String source,
    required Directory allowedRoot,
    required LocalDataIdentity identity,
  }) async {
    checkReadCurrent();
    final boundIdentity = _identity ?? _publicationDatabase?.localDataIdentity;
    if (boundIdentity != null && boundIdentity != identity) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    final rootPath = p.normalize(allowedRoot.absolute.path);
    final filePath = p.normalize(source);
    if (!p.isAbsolute(filePath) || filePath != source) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    if (!p.isWithin(rootPath, filePath)) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    final relative = p.relative(filePath, from: rootPath);
    final first = p.split(relative).first;
    if (identity.isGuest &&
        (Platform.isWindows ? first.toLowerCase() : first) == 'accounts') {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    if (await FileSystemEntity.type(filePath, followLinks: false) ==
        FileSystemEntityType.notFound) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    try {
      // Synthetic roots can select a separate old vault. Production always
      // uses the captured platform app root for storage, locks and old reads.
      final boundary = _isolatedRoot ? Directory(p.dirname(rootPath)) : null;
      await _requireUnlinked(rootPath, trustedRoot: boundary);
      await _requireUnlinked(filePath, trustedRoot: boundary);
    } on FormatException {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    if (await FileSystemEntity.type(rootPath, followLinks: false) !=
            FileSystemEntityType.directory ||
        await FileSystemEntity.type(filePath, followLinks: false) !=
            FileSystemEntityType.file) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    final canonicalRoot = await Directory(rootPath).resolveSymbolicLinks();
    final canonicalFile = await File(filePath).resolveSymbolicLinks();
    if (p.relative(canonicalFile, from: canonicalRoot) !=
            p.relative(filePath, from: rootPath) ||
        !p.isWithin(canonicalRoot, canonicalFile)) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    checkReadCurrent();
    return filePath;
  }

  /// Reads a previously validated candidate through the captured graph lease.
  /// Counts actual bytes before retaining each chunk, including old pointers.
  Future<Uint8List> readValidatedBytes(String path, {required int maxBytes}) =>
      runAdmitted(() async {
        if (maxBytes < 0) {
          throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
        }
        final bytes = BytesBuilder(copy: false);
        checkReadCurrent();
        await for (final chunk in File(path).openRead()) {
          checkReadCurrent();
          if (bytes.length + chunk.length > maxBytes) {
            throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
          }
          bytes.add(chunk);
        }
        checkReadCurrent();
        return bytes.takeBytes();
      });

  /// Copies the current bytes of [file], a v58 pointer row, into this store.
  ///
  /// Only a row carrying a legacy id may resolve an absolute pointer, and only
  /// beneath the old storage root of [identity]'s partition that id vouches
  /// for. Throws [WorkspaceException] when the row is not an adoptable pointer
  /// or its old file is gone; both are permanent for this revision.
  Future<AdoptedWorkspaceBlob> adoptPointer(
    WorkspaceFile file, {
    required LocalDataIdentity identity,
  }) => runAdmitted(() async {
    final oldProject = file.legacyProjectFileId != null;
    if (!p.isAbsolute(file.storagePath) ||
        (!oldProject && file.legacyAgentWorkspaceFileId == null)) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    if (!await File(file.storagePath).exists()) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    return adoptLegacyBytes(
      fileUuid: file.fileUuid,
      revision: file.currentRevision,
      source: file.storagePath,
      allowedRoot: oldProject
          ? await AppDirectories.getProjectVaultsDirectory(identity: identity)
          : await AppDirectories.getAgentWorkspacesDirectory(
              identity: identity,
            ),
    );
  });

  String absolute(String locator) {
    final normalized = p.normalize(locator);
    if (p.isAbsolute(normalized) ||
        normalized == '..' ||
        normalized.startsWith('..${p.separator}')) {
      throw const FormatException('workspace_path_invalid');
    }
    return p.join(root.path, normalized);
  }

  Future<void> deleteChatBlobs(Iterable<String> fileUuids) =>
      runAdmitted(() async {
        for (final id in fileUuids) {
          final dir = Directory(p.dirname(pathFor(id, 1)));
          if (await dir.exists()) await dir.delete(recursive: true);
        }
      });
}

/// Strong original native ownership, retained until its actual join succeeds.
final class _WorkspaceReadCleanupDebt {
  const _WorkspaceReadCleanupDebt(this.owner, this.retirement, this.owners);
  final Object owner;
  final Future<void> retirement;
  final _WorkspaceAdmissionOwners owners;
}

/// Bytes [WorkspaceStoragePaths.adoptLegacyBytes] copied, as they were read.
class AdoptedWorkspaceBlob {
  const AdoptedWorkspaceBlob({
    required this.locator,
    required this.sizeBytes,
    required this.contentHash,
  });

  /// Locator relative to the store root.
  final String locator;
  final int sizeBytes;
  final String contentHash;
}

final class _WorkspaceAdmissionScope {
  _WorkspaceAdmissionScope(this.storage, this.owners);
  final WorkspaceStoragePaths storage;
  final _WorkspaceAdmissionOwners owners;
  bool active = true;
}

final class _WorkspaceAdmissionOwners {
  _WorkspaceAdmissionOwners(this.lease, this.fence);
  final LocalDataWorkAdmissionLease? lease;
  final _WorkspaceCleanupFence fence;
  int _activeOwners = 0;

  void retain() => _activeOwners++;

  void release() {
    _activeOwners--;
    if (_activeOwners == 0) {
      fence.readers--;
      lease?.release();
    }
  }
}

final class _WorkspaceCleanupFence {
  int readers = 0;
  Completer<void>? cleanup;
}
