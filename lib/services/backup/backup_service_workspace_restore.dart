// SPDX-License-Identifier: MIT
part of 'backup_service.dart';

extension _BackupWorkspaceRestore on BackupService {
  Future<List<_RestoreAsset>> _prepareWorkspaceFiles({
    required AppDatabase database,
    required _BackupOperationContext operation,
    required int version,
    required Map<String, BackupWorkspaceEntry> entries,
    required Map<String, BackupBlob> blobs,
    required Map<String, BackupBlob> projectFiles,
    required Map<String, BackupBlob> agentFiles,
    required Directory stage,
    required Directory active,
    required WorkspaceStoragePaths storage,
    required Directory source,
    required void Function() check,
  }) async {
    // The disk archive reader verified the complete blob inventory first.
    final rows = await BackupWorkspaceRow.read(database);
    final hasRepairDisposition = await database.columnExists(
      'workspace_files',
      'sync_disposition',
    );
    if (version >= 5 &&
        (rows.length != entries.length ||
            rows.any((row) => !entries.containsKey(row.key)))) {
      throw const BackupException(
        'Workspace backup promises do not match retained rows',
        BackupErrorType.checksumMismatch,
      );
    }
    final assets = <int, _RestoreAsset>{};
    for (final row in rows) {
      if (!RegExp(r'^[0-9a-fA-F-]{36}$').hasMatch(row.fileUuid)) {
        throw const FormatException(
          'Workspace restore file identity is invalid',
        );
      }
      assets.putIfAbsent(
        row.fileId,
        () => _RestoreAsset(
          stage: Directory(
            p.join(storage.root.path, row.fileUuid, p.basename(stage.path)),
          ),
          active: Directory(
            p.join(
              storage.root.path,
              row.fileUuid,
              'restored',
              p.basename(active.path),
            ),
          ),
          sourceStage: Directory(p.join(source.path, row.fileUuid)),
          files: <String, BackupWorkspaceEntry>{},
        ),
      );
    }
    var unavailableCount = 0;
    try {
      for (final row in rows) {
        final asset = assets[row.fileId]!;
        final published = asset.files;
        check();
        BackupBlob? bytes;
        if (version >= 5) {
          final entry = entries[row.key]!;
          if (entry.size != row.size) {
            throw const BackupException(
              'Workspace backup row size does not match its promise',
              BackupErrorType.checksumMismatch,
            );
          }
          if (entry.digest != null) bytes = blobs[entry.digest];
        } else if (!row.deleted && (row.oldProject || row.oldAgent)) {
          // Old archives have no native bytes. Adopt only an included legacy
          // blob vouched for by the row's mapping, never read source paths.
          if (row.oldProject) {
            bytes = _projectArchiveData(projectFiles, row.locator);
          }
          if (row.oldAgent) {
            final kind = row.table == 'workspace_files'
                ? 'workspace'
                : 'revision';
            bytes = agentFiles['$kind-${row.legacyAgentId}'];
          }
        }
        String locator;
        if (bytes == null) {
          unavailableCount++;
          locator = p.relative(
            p.join(asset.active.path, 'unavailable', row.key),
            from: storage.root.path,
          );
        } else {
          if (row.size != bytes.length ||
              row.hash != null && row.hash != bytes.digest) {
            throw const BackupException(
              'Workspace file does not match its retained revision',
              BackupErrorType.checksumMismatch,
            );
          }
          final digest = bytes.digest;
          // Archive blobs are deduplicated globally. Local copies are shared
          // only within a file: revision forgetting owns that file's bytes.
          final relative = digest;
          if (!published.containsKey(relative)) {
            await _writeStagedFile(asset.sourceStage!, relative, bytes, check);
            check();
            published[relative] = BackupWorkspaceEntry(
              digest: digest,
              size: bytes.length,
            );
          }
          locator = p.relative(
            p.join(asset.active.path, relative),
            from: storage.root.path,
          );
        }
        await database.customStatement(
          'UPDATE ${row.table} SET storage_path=?'
          '${bytes == null && row.table == 'workspace_files' ? ',extracted_text=NULL' : ''}'
          '${bytes == null && row.table == 'workspace_files' && hasRepairDisposition ? ",sync_disposition='repairRequired'" : ''} WHERE id=?',
          [locator, row.id],
        );
      }
      AppLogger.instance.event(
        LogEvents.backupRestoreProgress,
        fields: {
          'phase': LogValue.token('workspace_prepared'),
          'count': LogValue.count(rows.length),
          'excludedCount': LogValue.count(unavailableCount),
        },
      );
      return assets.values.toList(growable: false);
    } catch (error) {
      await _deleteRestoreDirectories([
        for (final asset in assets.values) asset.sourceStage!,
      ]);
      rethrow;
    }
  }

  Future<void> _verifyRestoreAsset(
    _RestoreAsset asset,
    Directory directory,
  ) async {
    if (asset.files.isEmpty) return;
    if (!await directory.exists()) {
      throw const BackupException(
        'Staged workspace bytes are missing',
        BackupErrorType.checksumMismatch,
      );
    }
    for (final entry in asset.files.entries) {
      if (!_isRestoreRelativePath(entry.key) ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(entry.value.digest ?? '')) {
        throw const FormatException(
          'Invalid workspace restore journal promise',
        );
      }
      final file = File(p.join(directory.path, entry.key));
      if (asset.sourceStage != null &&
          p.equals(directory.path, asset.sourceStage!.path)) {
        await _requireUnlinkedRestoreSource(file.path);
      } else {
        await BackupOwnedPaths.requireUnlinked(file.path);
      }
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await file.length() != entry.value.size ||
          (await sha256.bind(file.openRead()).first).toString() !=
              entry.value.digest) {
        throw const BackupException(
          'Published workspace bytes failed validation',
          BackupErrorType.checksumMismatch,
        );
      }
    }
  }

  Future<void> _verifyActiveRestoreAssets(List<_RestoreAsset> assets) async {
    await _validateRestoreAssetPaths(_secureStorage.localDataIdentity, assets);
    for (final asset in assets) {
      await _verifyRestoreAsset(asset, asset.active);
    }
  }
}
