// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value, BooleanExpressionOperators;
import 'package:path/path.dart' as p;

import '../../../core/database/database.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/storage/private_file_store.dart';
import '../domain/workspace_path.dart';
import '../domain/workspace_file_store.dart';
import 'workspace_storage_paths.dart';

/// Whether the Home file at [relativePath] keeps no version history.
///
/// `/home/memory-archive.md` holds memories saved by the previous version of
/// the agent, and the user can delete them from the Assistant hub. A deleted
/// memory must not survive in an older version of that file: on this device,
/// on another device that pulls the edit, or as an older blob in the cloud.
/// [scope] is the stored mount name (`home`, `project`, `chat`).
bool workspaceKeepsNoHistory(String scope, String relativePath) =>
    scope == WorkspaceMount.home.name && relativePath == 'memory-archive.md';

/// Forgets the older versions of a workspace file.
abstract interface class WorkspaceRevisionHistory {
  /// Deletes every revision of [path] except the live file's current one,
  /// with its bytes on this device. Returns how many revisions went.
  Future<int> forgetOlderRevisions(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  );
}

/// Deletes the revisions of file row [fileId] other than [keepRevision], or
/// every revision when it is null: first their rows, then their blobs.
///
/// A blob another remaining revision (or the live file row) still points at
/// is kept, and so is a pointer into a pre-v58 store, whose bytes this store
/// does not own. Returns how many revisions went.
Future<int> forgetWorkspaceRevisions(
  AppDatabase db,
  WorkspaceStoragePaths storage,
  int fileId, {
  int? keepRevision,
}) async {
  // A rehydrated store may forget history before its first write. Bind its
  // exact database so cleanup checks every live and immutable alias.
  storage.bindPublicationDatabase(db);
  final removed = await db.transaction(() async {
    final file = await (db.select(
      db.workspaceFiles,
    )..where((t) => t.id.equals(fileId))).getSingleOrNull();
    final all = await (db.select(
      db.workspaceFileRevisions,
    )..where((t) => t.fileId.equals(fileId))).get();
    // The physical compatibility branch owns no private-reference authority.
    // Refuse before any old feature/history mutation or native fallback.
    for (final locator in [
      if (file != null) file.storagePath,
      for (final row in all) row.storagePath,
    ]) {
      if (PrivateFileLocator.parseIfPrivate(locator) != null) {
        throw const WorkspaceException(AppErrorCode.workspaceMountUnavailable);
      }
    }
    final removed = [
      for (final row in all)
        if (row.revisionNumber != keepRevision) row,
    ];
    if (keepRevision == null && file != null && file.isDeleted) {
      // A tombstone retains identity for sync, but forgetting its content must
      // retire the current byte alias in the same transaction as its history.
      // Reuse the portable unavailable-locator representation; the publication
      // guard continues protecting every remaining live or immutable alias.
      await (db.update(db.workspaceFiles)..where(
            (t) =>
                t.id.equals(file.id) &
                t.isDeleted.equals(true) &
                t.currentRevision.equals(file.currentRevision) &
                t.storagePath.equals(file.storagePath),
          ))
          .write(
            WorkspaceFilesCompanion(
              storagePath: Value('unavailable/file-${file.id}'),
              extractedText: const Value(null),
            ),
          );
    }
    for (final row in removed) {
      if (p.isAbsolute(row.storagePath) ||
          row.legacyProjectFileRevisionId != null ||
          row.legacyArtifactRevisionId != null) {
        continue;
      }
      // Capture exact cleanup debt before the only history locator disappears.
      await db
          .into(db.localFileCleanupIntents)
          .insertOnConflictUpdate(
            LocalFileCleanupIntentsCompanion.insert(
              ownerNamespace: db.localDataIdentity.namespace ?? 'guest',
              rootKind: 'workspace',
              relativePath: row.storagePath,
            ),
          );
    }
    if (removed.isNotEmpty) {
      await (db.delete(
        db.workspaceFileRevisions,
      )..where((t) => t.id.isIn([for (final row in removed) row.id]))).go();
    }
    return removed;
  });
  await storage.reclaimForgottenRevisions();
  return removed.length;
}
