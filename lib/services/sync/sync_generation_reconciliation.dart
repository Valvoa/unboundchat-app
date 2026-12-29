// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../core/database/database.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../core/utils/app_directories.dart';
import '../../features/workspace/data/workspace_storage_paths.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'sync_auth_service.dart';

/// Prepare independent local copies before the reset transaction removes parents.
/// A crash before commit leaves journal-owned candidates for normal startup
/// recovery; commit consumes those exact stages with identities and locators.
Future<void> preserveRuntimeV2LocalFilesForReset(
  AppDatabase db, {
  required Future<void> Function() discard,
}) async {
  final storage = await WorkspaceStoragePaths.forMaintenance(db);
  void requireOwner() => storage.checkReadCurrent();
  final timer = Stopwatch()..start();
  final candidates = <String>[];
  final copies =
      <({WorkspaceFile file, String uuid, Map<String, String> paths})>[];
  var committed = false;
  AppLogger.instance.event(
    LogEvents.syncPullStarted,
    fields: {'entityType': LogValue.token('workspace_reset_preservation')},
  );
  try {
    final files =
        await (db.select(db.workspaceFiles)..where(
              (t) =>
                  t.syncDisposition.isIn(['detached', 'localOnly']) &
                  t.isDeleted.equals(false),
            ))
            .get();
    for (final file in files) {
      requireOwner();
      final uuid = const Uuid().v4();
      final revisions = await (db.select(
        db.workspaceFileRevisions,
      )..where((t) => t.fileId.equals(file.id))).get();
      final locators = {
        file.storagePath,
        ...revisions.map((r) => r.storagePath),
      };
      final paths = <String, String>{};
      for (final locator in locators) {
        String source;
        if (p.isAbsolute(locator)) {
          if (file.legacyProjectFileId == null &&
              file.legacyAgentWorkspaceFileId == null) {
            throw const FormatException('workspace_publication_source_invalid');
          }
          source = await storage.validatedLegacyPath(
            source: locator,
            allowedRoot: file.legacyProjectFileId != null
                ? await AppDirectories.getProjectVaultsDirectory(
                    identity: db.localDataIdentity,
                    create: false,
                  )
                : await AppDirectories.getAgentWorkspacesDirectory(
                    identity: db.localDataIdentity,
                  ),
            identity: db.localDataIdentity,
          );
        } else {
          source = storage.absolute(locator);
        }
        final candidate = await storage.copyOwned(uuid, source);
        candidates.add(candidate);
        paths[locator] = candidate;
      }
      copies.add((file: file, uuid: uuid, paths: paths));
    }
    await db.transaction(() async {
      requireOwner();
      for (final copy in copies) {
        final file = copy.file;
        // Move Home singletons too: cloud path conflict resolution must never
        // retire or rewrite the preserved local copy.
        await (db.update(
          db.workspaceFiles,
        )..where((t) => t.id.equals(file.id))).write(
          WorkspaceFilesCompanion(
            fileUuid: Value(copy.uuid),
            scope: const Value('home'),
            projectId: const Value(null),
            conversationId: const Value(null),
            attachmentId: const Value(null),
            path: Value('recovered/${copy.uuid}/${file.name}'),
            storagePath: Value(copy.paths[file.storagePath]!),
            syncId: const Value(null),
            pendingSync: const Value(false),
            localRevision: const Value(0),
            legacyProjectFileId: const Value(null),
            legacyAgentWorkspaceFileId: const Value(null),
          ),
        );
        for (final entry in copy.paths.entries) {
          await (db.update(db.workspaceFileRevisions)..where(
                (t) =>
                    t.fileId.equals(file.id) & t.storagePath.equals(entry.key),
              ))
              .write(
                WorkspaceFileRevisionsCompanion(
                  storagePath: Value(entry.value),
                  legacyProjectFileRevisionId: const Value(null),
                  legacyArtifactRevisionId: const Value(null),
                ),
              );
        }
        await db
            .into(db.runtimeV2FileCleanupIntents)
            .insert(
              RuntimeV2FileCleanupIntentsCompanion.insert(
                fileUuid: file.fileUuid,
              ),
              mode: InsertMode.insertOrIgnore,
            );
      }
      await discard();
      for (final locator in candidates) {
        await storage.consumePublication(locator);
      }
      requireOwner();
    });
    committed = true;
    for (final locator in candidates) {
      await storage.finishPublication(locator);
    }
    AppLogger.instance.event(
      LogEvents.syncPullOk,
      fields: {
        'entityType': LogValue.token('workspace_reset_preservation'),
        'fileCount': LogValue.count(copies.length),
        'duration': LogValue.elapsed(timer.elapsed),
      },
    );
  } catch (error, stack) {
    AppLogger.instance.event(
      LogEvents.syncLocalOrphanCleanupDegraded,
      fields: {
        'entityType': LogValue.token('workspace_reset_preservation'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
      },
    );
    if (!committed) {
      for (final locator in candidates) {
        await storage.rejectPublication(locator, preservePrimaryFailure: true);
      }
    }
    Error.throwWithStackTrace(error, stack);
  }
}

/// Strict cleanup of durable per-file ownership. Never consumes row locators,
/// follows links, sweeps unrecorded directories, or clears a failed intent.
Future<void> deleteRuntimeV2CleanupIntents(
  AppDatabase db, {
  required void Function() requireCurrent,
  WorkspaceStoragePaths? storage,
}) => _reportCleanupFailure(() async {
  requireCurrent();
  final paths =
      storage ?? await WorkspaceStoragePaths.forIdentity(db.localDataIdentity);
  requireCurrent();
  final app = await AppDirectories.getAppDataDirectory();
  requireCurrent();
  final root = p.normalize(app.absolute.path);
  await _consumeWorkspaceCleanupIntents(db, paths, root, requireCurrent);
});

/// Consumes retired file lifetimes under an already captured, admitted store.
/// Explicit isolated stores have the same root/link checks as production;
/// paths are derived only from the durable UUID, never from a row locator.
Future<void> deleteRetiredWorkspaceCleanupIntents(
  AppDatabase db, {
  required WorkspaceStoragePaths storage,
  required void Function() requireCurrent,
}) => _reportCleanupFailure(() async {
  final consumed = await storage.runCleanupIfIdle(() async {
    requireCurrent();
    final root = p.normalize(storage.root.absolute.path);
    final boundary = p.normalize(storage.trustedAppDataRoot.absolute.path);
    if (!p.isWithin(boundary, root)) {
      throw const FormatException('workspace_cleanup_path_invalid');
    }
    // Platform ancestors may be aliases; only app-owned children are checked.
    var ancestor = boundary;
    for (final segment in p.split(p.relative(root, from: ancestor))) {
      ancestor = p.join(ancestor, segment);
      await _requireNoLink(ancestor);
      requireCurrent();
    }
    await _consumeWorkspaceCleanupIntents(db, storage, root, requireCurrent);
  });
  if (!consumed) {
    AppLogger.instance.event(
      LogEvents.syncPullObserved,
      fields: {
        'entityType': LogValue.token('workspace_cleanup'),
        'reason': LogValue.token('active_workspace_lease'),
      },
    );
  }
});

Future<void> _reportCleanupFailure(Future<void> Function() action) async {
  try {
    await action();
  } catch (error) {
    AppLogger.instance.event(
      LogEvents.syncLocalOrphanCleanupDegraded,
      fields: {
        'entityType': LogValue.token('workspace_cleanup'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
      },
    );
    rethrow;
  }
}

Future<void> _consumeWorkspaceCleanupIntents(
  AppDatabase db,
  WorkspaceStoragePaths paths,
  String confinementRoot,
  void Function() requireCurrent,
) async {
  paths.requireCleanupIdentity(db);
  final records = await db.select(db.runtimeV2FileCleanupIntents).get();
  if (records.isEmpty) return;
  final timer = Stopwatch()..start();
  AppLogger.instance.event(
    LogEvents.syncPullStarted,
    fields: {
      'entityType': LogValue.token('workspace_cleanup'),
      'fileCount': LogValue.count(records.length),
    },
  );
  var deferred = 0;
  for (final record in records) {
    await db.transaction(() async {
      requireCurrent();
      final target = Directory(p.dirname(paths.pathFor(record.fileUuid, 1)));
      final normalized = p.normalize(target.absolute.path);
      if (!p.isWithin(confinementRoot, normalized)) {
        throw const FormatException('workspace_cleanup_path_invalid');
      }
      if (await _hasRetainedOwner(db, record.fileUuid, normalized)) {
        deferred++;
        return;
      }
      var current = confinementRoot;
      await _requireNoLink(current);
      for (final segment in p.split(
        p.relative(normalized, from: confinementRoot),
      )) {
        current = p.join(current, segment);
        await _requireNoLink(current);
        requireCurrent();
      }
      // The DB transaction excludes a writer reviving the same UUID until
      // its whole owned directory and durable intent are consumed together.
      await _deleteUnlinkedTree(target, requireCurrent);
      requireCurrent();
      await (db.delete(
        db.runtimeV2FileCleanupIntents,
      )..where((row) => row.fileUuid.equals(record.fileUuid))).go();
    });
  }
  AppLogger.instance.event(
    LogEvents.syncPullOk,
    fields: {
      'entityType': LogValue.token('workspace_cleanup'),
      'fileCount': LogValue.count(records.length - deferred),
      'deferredCount': LogValue.count(deferred),
      'duration': LogValue.elapsed(timer.elapsed),
    },
  );
}

Future<bool> _hasRetainedOwner(
  AppDatabase db,
  String uuid,
  String directory,
) async {
  final prefixes = {
    '$uuid/',
    '$uuid${p.separator}',
    '$directory${p.separator}',
  };
  final collation = Platform.isWindows ? ' COLLATE NOCASE' : '';
  String pointsInto(String column) =>
      '(${List.filled(prefixes.length, 'substr($column, 1, length(?)) = ?$collation').join(' OR ')})';
  final paths = <String>[];
  final checks = <String>[
    'EXISTS(SELECT 1 FROM workspace_files WHERE is_deleted = 0 AND '
        '(file_uuid = ? OR ${pointsInto('storage_path')}))',
    'EXISTS(SELECT 1 FROM workspace_file_revisions WHERE ${pointsInto('storage_path')})',
    'EXISTS(SELECT 1 FROM project_files WHERE ${pointsInto('file_path')})',
    'EXISTS(SELECT 1 FROM project_file_revisions WHERE ${pointsInto('file_path')})',
    'EXISTS(SELECT 1 FROM attachments WHERE ${pointsInto('file_path')} OR ${pointsInto('thumbnail_path')})',
    'EXISTS(SELECT 1 FROM workspace_publication_stages WHERE file_uuid = ?$collation)',
  ];
  // Prefix comparison uses substr, not LIKE: locator characters are literal.
  for (var i = 0; i < 6; i++) {
    paths.addAll(prefixes);
  }
  final result = await db
      .customSelect(
        'SELECT ${checks.join(' OR ')} AS retained',
        variables: [
          Variable(uuid),
          for (final prefix in paths) ...[Variable(prefix), Variable(prefix)],
          Variable(uuid),
        ],
      )
      .getSingle();
  return result.read<bool>('retained');
}

Future<void> _requireNoLink(String path) async {
  if (await FileSystemEntity.type(path, followLinks: false) ==
      FileSystemEntityType.link) {
    throw const FormatException('workspace_cleanup_link_refused');
  }
}

Future<void> _deleteUnlinkedTree(
  Directory directory,
  void Function() requireCurrent,
) async {
  final type = await FileSystemEntity.type(directory.path, followLinks: false);
  requireCurrent();
  if (type == FileSystemEntityType.notFound) return;
  if (type != FileSystemEntityType.directory) {
    throw const FormatException('workspace_cleanup_path_invalid');
  }
  await for (final entity in directory.list(followLinks: false)) {
    requireCurrent();
    final childType = await FileSystemEntity.type(
      entity.path,
      followLinks: false,
    );
    requireCurrent();
    if (childType == FileSystemEntityType.link) {
      throw const FormatException('workspace_cleanup_link_refused');
    }
    if (childType == FileSystemEntityType.directory) {
      await _deleteUnlinkedTree(Directory(entity.path), requireCurrent);
    } else if (childType == FileSystemEntityType.file) {
      await File(entity.path).delete();
    } else if (childType != FileSystemEntityType.notFound) {
      throw const FormatException('workspace_cleanup_type_invalid');
    }
  }
  requireCurrent();
  await directory.delete();
}

/// Completes the durable user selection within the controller's closed graph.
/// Adoption is revalidated even after a previous secure write completed; marker
/// removal is the final step after every native cleanup intent is gone.
Future<void> completePendingSyncGenerationReconciliation({
  required AppDatabase db,
  required SyncAuthService auth,
}) async {
  void requireCurrent() {
    if (!isQuiescentMaintenanceOwned(db.localDataIdentity)) {
      throw const LocalDataWorkAdmissionException();
    }
  }

  requireCurrent();
  final marker = await db
      .select(db.syncGenerationReconciliations)
      .getSingleOrNull();
  requireCurrent();
  await deleteRuntimeV2CleanupIntents(db, requireCurrent: requireCurrent);
  if (marker == null) return;
  if ((await (db.select(
    db.runtimeV2FileCleanupIntents,
  )..limit(1)).get()).isNotEmpty) {
    throw StateError('workspace_cleanup_retained_owner');
  }
  await auth.resumeGenerationReconciliationIdentity(
    SyncGenerationReauthenticationIdentity(
      salt: base64Decode(marker.saltBase64),
      fromGeneration: marker.fromGeneration,
      toGeneration: marker.toGeneration,
    ),
  );
  requireCurrent();
  await (db.update(
    db.syncGenerationReconciliations,
  )..where((row) => row.id.equals(marker.id))).write(
    const SyncGenerationReconciliationsCompanion(phase: Value('adopted')),
  );
  requireCurrent();
  await (db.delete(db.syncGenerationReconciliations)..where(
        (row) =>
            row.id.equals(marker.id) &
            row.toGeneration.equals(marker.toGeneration) &
            row.saltBase64.equals(marker.saltBase64),
      ))
      .go();
}
