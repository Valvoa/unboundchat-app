// SPDX-License-Identifier: MIT
part of 'backup_job_engine.dart';

extension _BackupWorkspaceCapture on BackupJobEngine {
  Future<
    ({Map<String, BackupBlob> blobs, Map<String, BackupWorkspaceEntry> entries})
  >
  _captureWorkspaceFiles(
    AppDatabase snapshot,
    BackupJobOperation operation,
    BackupOptions options, {
    required int reservedBytes,
    required Directory directory,
    required void Function() check,
  }) async {
    final storage = await WorkspaceStoragePaths.forIdentity(operation.identity);
    final entries = <String, BackupWorkspaceEntry>{};
    final sources = <String, File>{};
    final rows = await BackupWorkspaceRow.read(snapshot);
    for (final row in rows) {
      _requireCurrentOperation(operation);
      if (!options.includeAttachments ||
          row.deleted ||
          row.intentionallyUnavailable) {
        entries[row.key] = BackupWorkspaceEntry(digest: null, size: row.size);
        // Never leave source-device paths or cached text posing as restored bytes.
        await snapshot.customStatement(
          'UPDATE ${row.table} SET storage_path=?'
          '${row.table == 'workspace_files' ? ',extracted_text=NULL' : ''} WHERE id=?',
          ['unavailable/${row.key}', row.id],
        );
        continue;
      }
      Directory allowedRoot;
      String source;
      if (p.isAbsolute(row.locator)) {
        if (!row.oldProject && !row.oldAgent) {
          throw const BackupException(
            'Workspace source locator is not owned by this partition',
            BackupErrorType.fileAccessDenied,
          );
        }
        allowedRoot = row.oldProject
            ? await AppDirectories.getProjectVaultsDirectory(
                identity: operation.identity,
              )
            : await AppDirectories.getAgentWorkspacesDirectory(
                identity: operation.identity,
              );
        source = row.locator;
      } else {
        allowedRoot = storage.root;
        source = storage.absolute(row.locator);
      }
      source = await BackupOwnedPaths.platformPath(source);
      await BackupOwnedPaths.requireUnlinked(source);
      final canonicalRoot = await allowedRoot.resolveSymbolicLinks();
      final normalizedSource = p.normalize(p.absolute(source));
      final literalRoot = p.normalize(allowedRoot.absolute.path);
      final foreignAccounts = p.join(literalRoot, 'accounts');
      if (!p.isWithin(literalRoot, normalizedSource) ||
          operation.identity.isGuest &&
              (p.equals(foreignAccounts, normalizedSource) ||
                  p.isWithin(foreignAccounts, normalizedSource))) {
        throw const BackupException(
          'Workspace source bytes escape their partition',
          BackupErrorType.fileAccessDenied,
        );
      }
      final String canonicalSource;
      try {
        canonicalSource = await File(source).resolveSymbolicLinks();
      } on FileSystemException catch (error) {
        // Only a recorded repair and an explicit missing-file errno qualify
        // exclusion. Permission failures and corrupt bytes still fail capture.
        if (!row.repairRequired ||
            !(error.osError?.errorCode == 2 ||
                Platform.isWindows && error.osError?.errorCode == 3)) {
          rethrow;
        }
        entries[row.key] = BackupWorkspaceEntry(digest: null, size: row.size);
        await snapshot.customStatement(
          'UPDATE ${row.table} SET storage_path=?'
          '${row.table == 'workspace_files' ? ',extracted_text=NULL' : ''} WHERE id=?',
          ['unavailable/${row.key}', row.id],
        );
        continue;
      }
      if (!p.isWithin(canonicalRoot, canonicalSource)) {
        throw const BackupException(
          'Workspace source bytes escape their partition',
          BackupErrorType.fileAccessDenied,
        );
      }
      // Deduplicate locators before reading; content addressing below also
      // coalesces identical bytes stored at different revision locators.
      sources.putIfAbsent(canonicalSource, () => File(canonicalSource));
    }
    final sourceBytes = await _fileService.stageSourceFiles(
      sources,
      directory,
      check: check,
    );
    final blobs = <String, BackupBlob>{};
    for (final row in rows) {
      if (entries.containsKey(row.key)) continue;
      _requireCurrentOperation(operation);
      final source = p.isAbsolute(row.locator)
          ? row.locator
          : storage.absolute(row.locator);
      final canonicalSource = await File(
        await BackupOwnedPaths.platformPath(source),
      ).resolveSymbolicLinks();
      final bytes = sourceBytes[canonicalSource];
      if (bytes == null) {
        throw const BackupException(
          'Workspace backup source changed',
          BackupErrorType.fileAccessDenied,
        );
      }
      if (row.size != bytes.length ||
          row.hash != null && row.hash != bytes.digest) {
        throw const BackupException(
          'Workspace file does not match its retained revision',
          BackupErrorType.checksumMismatch,
        );
      }
      final digest = bytes.digest;
      blobs.putIfAbsent(digest, () => bytes);
      entries[row.key] = BackupWorkspaceEntry(
        digest: digest,
        size: bytes.length,
      );
    }
    _requireCurrentOperation(operation);
    AppLogger.instance.event(
      LogEvents.backupCreateProgress,
      fields: {
        'phase': LogValue.token('workspace_inventory'),
        'count': LogValue.count(entries.length),
        'excludedCount': LogValue.count(
          entries.values.where((entry) => entry.digest == null).length,
        ),
      },
    );
    return (blobs: blobs, entries: entries);
  }
}
