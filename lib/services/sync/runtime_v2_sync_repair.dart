// SPDX-License-Identifier: MIT
part of 'runtime_v2_sync_service.dart';

/// A confirmed missing current locator is user repair work, not upload retry
/// uncertainty or permission to discard intentionally device-only content.
final class _RuntimeV2MissingCurrentBytes implements Exception {
  const _RuntimeV2MissingCurrentBytes();
}

extension _RuntimeV2SyncRepair on RuntimeV2SyncService {
  Future<void> _markRepairRequired(_RuntimeV2Pending captured) =>
      _db.transaction(() async {
        _owner();
        final current = await _currentRow(captured.type, captured.id);
        if (!_sameLocalState(current, captured) ||
            current?.file?.storagePath != captured.file?.storagePath ||
            current?.file?.currentRevision != captured.file?.currentRevision) {
          return;
        }
        await (_db.update(
          _db.workspaceFiles,
        )..where((row) => row.id.equals(captured.id))).write(
          const WorkspaceFilesCompanion(
            syncDisposition: Value('repairRequired'),
          ),
        );
      });

  Future<Uint8List> _readCurrentWorkspaceBytes(String absolute) async {
    try {
      return await File(absolute).readAsBytes();
    } on FileSystemException catch (error) {
      final errno = error.osError?.errorCode;
      if (errno == 2 || Platform.isWindows && errno == 3) {
        throw const _RuntimeV2MissingCurrentBytes();
      }
      rethrow;
    }
  }
}
