// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:uuid/uuid.dart';

import 'attachment_sync_operation.dart';

/// Owns the lifecycle contract for plaintext attachment download part files.
final class AttachmentPartFileManager {
  AttachmentPartFileManager({DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final DateTime Function() _now;

  /// Keeps a live writer in another app process safe from a concurrent purge.
  ///
  /// The active-path registry handles writers in this process. The age window
  /// handles writers in other app processes, whose memory is not shared.
  static const staleThreshold = Duration(minutes: 30);

  static final Set<String> _activePaths = <String>{};

  static final RegExp _ownedNamePattern = RegExp(
    r'^\.([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})-'
    r'([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})'
    r'\.part$',
  );

  static void registerActive(String filePath) {
    _activePaths.add(_normalize(filePath));
  }

  static void unregisterActive(String filePath) {
    _activePaths.remove(_normalize(filePath));
  }

  Future<int> purgeStaleFiles(Directory attachmentsDirectory) async {
    final directoryPath = _normalize(attachmentsDirectory.path);
    var deletedCount = 0;

    await for (final entity in attachmentsDirectory.list(followLinks: false)) {
      final entityPath = _normalize(entity.path);
      if (_normalize(path.dirname(entityPath)) != directoryPath ||
          _activePaths.contains(entityPath) ||
          !_isOwnedName(path.basename(entityPath))) {
        continue;
      }

      if (await FileSystemEntity.type(entityPath, followLinks: false) !=
          FileSystemEntityType.file) {
        continue;
      }

      final modified = await File(entityPath).lastModified();
      if (_now().difference(modified) < staleThreshold) {
        continue;
      }

      // Recheck after the asynchronous stat so a path changed into a link or
      // directory while scanning is never selected for deletion.
      if (await FileSystemEntity.type(entityPath, followLinks: false) !=
              FileSystemEntityType.file ||
          _activePaths.contains(entityPath)) {
        continue;
      }

      AttachmentSyncOperation.requireCurrent();
      await File(entityPath).delete();
      deletedCount++;
    }

    return deletedCount;
  }

  static bool _isOwnedName(String basename) {
    final match = _ownedNamePattern.firstMatch(basename);
    if (match == null) return false;

    return Uuid.isValidUUID(fromString: match.group(1)!) &&
        Uuid.isValidUUID(fromString: match.group(2)!);
  }

  static String _normalize(String filePath) {
    return path.normalize(path.absolute(filePath));
  }
}
