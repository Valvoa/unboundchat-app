// SPDX-License-Identifier: MIT
part of 'backup_service.dart';

extension _BackupSourceStaging on BackupService {
  bool _isRestoreRelativePath(String path) =>
      !p.posix.isAbsolute(path) &&
      !path.contains('\\') &&
      !path.contains(':') &&
      !path
          .split('/')
          .any((part) => part.isEmpty || part == '.' || part == '..');

  Future<void> _requireUnlinkedRestoreSource(String target) async {
    final temporary = await getTemporaryDirectory();
    final canonical = await temporary.resolveSymbolicLinks();
    final identity = _secureStorage.localDataIdentity;
    final root = p.join(
      canonical,
      'unboundchat_backup',
      identity.isGuest ? 'guest' : identity.namespace!,
    );
    final normalized = p.normalize(p.absolute(target));
    if (!p.isWithin(root, normalized)) {
      throw const BackupException(
        'Restore source escaped temporary partition',
        BackupErrorType.fileAccessDenied,
      );
    }
    var current = canonical;
    for (final segment in p.split(p.relative(normalized, from: canonical))) {
      current = p.join(current, segment);
      if (await FileSystemEntity.type(current, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const BackupException(
          'Restore source path contains a link',
          BackupErrorType.fileAccessDenied,
        );
      }
    }
  }

  Future<void> _writePromisedSource(
    Directory source,
    String relative,
    BackupBlob bytes,
    Map<String, BackupWorkspaceEntry> promises,
    void Function() check,
  ) async {
    await _writeStagedFile(source, relative, bytes, check);
    promises[relative.replaceAll('\\', '/')] = BackupWorkspaceEntry(
      digest: bytes.digest,
      size: bytes.length,
    );
  }

  Future<Directory> _restoreSourceRoot(
    LocalDataIdentity identity,
    _RestoreAsset asset,
  ) async {
    final temporary = await getTemporaryDirectory();
    final canonicalTemporary = await temporary.resolveSymbolicLinks();
    final partition = Directory(
      p.join(
        canonicalTemporary,
        'unboundchat_backup',
        identity.isGuest ? 'guest' : identity.namespace!,
      ),
    );
    final source = asset.sourceStage!;
    await _requireUnlinkedRestoreSource(source.path);
    final relative = p.relative(source.path, from: partition.path);
    final parts = p.split(relative);
    if (!p.isWithin(p.normalize(partition.path), p.normalize(source.path)) ||
        (parts.length != 2 && parts.length != 3) ||
        !RegExp(r'^preflight-[0-9]+-[0-9]+-[0-9]+$').hasMatch(parts.first) ||
        !{
          'attachments',
          'project_vaults',
          'agent_workspaces',
          'workspace_v2',
        }.contains(parts[1]) ||
        (parts[1] == 'workspace_v2') != (parts.length == 3) ||
        parts.length == 3 &&
            !RegExp(r'^[0-9a-fA-F-]{36}$').hasMatch(parts[2])) {
      throw const BackupException(
        'Restore source staging ownership is invalid',
        BackupErrorType.fileAccessDenied,
      );
    }
    return Directory(p.join(partition.path, parts.first));
  }

  Future<void> _copyRestoreAssetSource(_RestoreAsset asset) async {
    final source = asset.sourceStage!;
    if (!await source.exists()) {
      if (asset.files.isNotEmpty && !await asset.stage.exists()) {
        throw const BackupException(
          'Restore source bytes are unavailable',
          BackupErrorType.checksumMismatch,
        );
      }
      return;
    }
    await _verifyRestoreAsset(asset, source);
    await for (final entity in source.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is Directory) continue;
      if (entity is! File) {
        throw const BackupException(
          'Restore source staging contains links',
          BackupErrorType.fileAccessDenied,
        );
      }
      await _requireUnlinkedRestoreSource(entity.path);
      final relative = p.relative(entity.path, from: source.path);
      if (!asset.files.containsKey(relative.replaceAll('\\', '/'))) {
        throw const BackupException(
          'Restore source has unpromised bytes',
          BackupErrorType.checksumMismatch,
        );
      }
      final target = File(p.join(asset.stage.path, relative));
      await BackupOwnedPaths.requireUnlinked(target.path);
      await target.parent.create(recursive: true);
      await entity.copy(target.path);
      await BackupOwnedPaths.requireUnlinked(target.path);
      if (await target.length() != await entity.length() ||
          (await sha256.bind(target.openRead()).first).toString() !=
              (await sha256.bind(entity.openRead()).first).toString()) {
        throw const BackupException(
          'Restore source copy failed verification',
          BackupErrorType.checksumMismatch,
        );
      }
    }
    await _verifyRestoreAsset(asset, asset.stage);
  }

  Future<void> _cleanupRestoreAssetSources(List<_RestoreAsset> assets) async {
    final roots = <String, Directory>{};
    for (final asset in assets) {
      if (asset.sourceStage == null) continue;
      final root = await _restoreSourceRoot(
        _secureStorage.localDataIdentity,
        asset,
      );
      roots[root.path] = root;
    }
    for (final root in roots.values) {
      if (!await root.exists()) continue;
      try {
        await _deleteTemporaryDirectory(root);
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.backupRestoreCleanupDegraded,
          fields: {'phase': LogValue.token('restore_source_staging')},
          error: error,
        );
        throw BackupException(
          'Temporary restore database could not be removed securely',
          BackupErrorType.fileAccessDenied,
          error,
        );
      }
    }
  }
}
