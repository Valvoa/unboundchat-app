// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Destination siblings only. Restore stages retain their journal ownership.
abstract final class BackupPartialFiles {
  /// A generous idle age avoids sweeping another device's recent upload.
  static const staleAge = Duration(hours: 1);
  static final _pattern = RegExp(r'^[^/\\\x00]+\.partial-[0-9a-f]{32}$');

  static String nameFor(String target) =>
      '$target.partial-${const Uuid().v4().replaceAll('-', '')}';

  static bool isOwned(String name) => _pattern.hasMatch(name);

  static bool isStale(DateTime modified, DateTime now) =>
      modified.isBefore(now.subtract(staleAge));

  static void logRemoved(int count, {required String provider}) {
    AppLogger.instance.event(
      LogEvents.backupProviderRetentionOk,
      fields: {
        'provider': LogValue.token(provider),
        'reason': LogValue.token('stale_partial'),
        'deletedCount': LogValue.count(count),
      },
    );
  }

  static Future<void> cleanupLocal(Directory directory) async {
    var removed = 0;
    final now = DateTime.now();
    try {
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is! File || !isOwned(p.basename(entity.path))) continue;
        try {
          // A link with an owned-looking name must never grant cleanup rights.
          if (await FileSystemEntity.type(entity.path, followLinks: false) !=
              FileSystemEntityType.file) {
            continue;
          }
          if (!isStale((await entity.stat()).modified, now)) continue;
          await entity.delete();
          removed++;
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.backupLocalCleanupDegraded,
            fields: {'reason': LogValue.token('stale_partial')},
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupLocalCleanupDegraded,
        fields: {'reason': LogValue.token('stale_partial')},
        error: error,
        stackTrace: stackTrace,
      );
    }
    logRemoved(removed, provider: 'local');
  }
}
