// SPDX-License-Identifier: MIT
part of 'message_repository_impl.dart';

/// Removes orphaned attachment files while preserving workspace revisions.
Future<void> _deleteRepositoryAttachmentFiles(
  MessageRepositoryImpl repository,
  Set<String> attachmentPaths,
) async {
  if (attachmentPaths.isEmpty) return;

  final retainedAttachments = await repository._db
      .select(repository._db.attachments)
      .get();
  final retainedPaths = <String>{};
  for (final attachment in retainedAttachments) {
    retainedPaths.add(attachment.filePath);
    final thumbnailPath = attachment.thumbnailPath;
    if (thumbnailPath != null) retainedPaths.add(thumbnailPath);
  }
  attachmentPaths.removeAll(retainedPaths);
  // Existing installations have no workspace rows. Keep their attachment
  // cleanup independent of path-provider startup and legacy UI bindings.
  final hasWorkspaceRows =
      repository._workspaceStorage != null ||
      (await (repository._db.select(
        repository._db.workspaceFiles,
      )..limit(1)).get()).isNotEmpty;
  final workspace = hasWorkspaceRows
      ? await (repository._workspaceStorage?.call() ??
            WorkspaceStoragePaths.forIdentity(repository._db.localDataIdentity))
      : null;
  final canonicalWorkspaceRoot =
      workspace != null && await workspace.root.exists()
      ? await workspace.root.resolveSymbolicLinks()
      : null;
  for (final filePath in attachmentPaths) {
    // The workspace store owns these blobs and their revision history.
    final file = File(filePath);
    if (await file.exists()) {
      if (canonicalWorkspaceRoot != null &&
          p.isWithin(
            canonicalWorkspaceRoot,
            await file.resolveSymbolicLinks(),
          )) {
        continue;
      }
      await file.delete();
    }
  }
}
