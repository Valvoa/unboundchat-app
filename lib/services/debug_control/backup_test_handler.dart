// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../backup/backup_models.dart';
import '../backup/backup_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Drives backup/restore from the agent harness.
///
/// Wraps the same [BackupService] the in-app backup/restore UI hits, but
/// targets a local file path the harness controls so the round-trip is
/// fully verifiable. Cloud destinations (Google Drive) are deferred —
/// they need OAuth that's hard to automate.
class BackupTestHandler {
  BackupTestHandler({required this.container});
  final ProviderContainer container;

  /// Create a backup at [destination]. The destination's parent directory
  /// is auto-created. Returns the actual file path written, plus the
  /// archive size for sanity checks (truncated/empty backups fail this).
  ///
  /// `destination` may be:
  ///   - a directory — `BackupService` generates a timestamped filename
  ///     inside it (matches the in-app behavior).
  ///   - a file path with `.zip` extension — used as the parent dir +
  ///     forced filename (we move the generated file to this exact path).
  Future<Map<String, dynamic>> createBackup({
    required String destination,
    bool includeApiKeys = false,
    bool includeAttachments = true,
    bool includeSettings = true,
    bool includeSystemPrompts = true,
    bool includeConversations = true,
    String? securityKey,
  }) async {
    if (destination.isEmpty) throw 'createBackup.destination required';
    final svc = container.read(backupServiceProvider);

    String customPath;
    String? forcedFinalPath;
    if (destination.toLowerCase().endsWith('.zip')) {
      customPath = p.dirname(destination);
      forcedFinalPath = destination;
    } else {
      customPath = destination;
    }
    await Directory(customPath).create(recursive: true);

    final result = await svc.createBackup(
      securityKey: securityKey,
      options: BackupOptions(
        includeApiKeys: includeApiKeys,
        includeAttachments: includeAttachments,
        includeSettings: includeSettings,
        includeSystemPrompts: includeSystemPrompts,
        includeConversations: includeConversations,
      ),
      customPath: customPath,
    );

    if (!result.success) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessDegraded,
        fields: {
          'operation': LogValue.token('backup_create'),
          if (result.errorType != null)
            'phase': LogValue.name(result.errorType!),
        },
      );
      return {
        'ok': false,
        'error': result.error,
        'errorType': result.errorType?.name,
      };
    }

    var finalPath = result.filePath;
    if (finalPath != null &&
        forcedFinalPath != null &&
        finalPath != forcedFinalPath) {
      try {
        await File(finalPath).rename(forcedFinalPath);
        finalPath = forcedFinalPath;
      } catch (e) {
        AppLogger.instance.event(
          LogEvents.toolsHarnessDegraded,
          fields: {
            'operation': LogValue.token('backup_create'),
            'phase': LogValue.token('rename'),
          },
          error: e,
          localErrorDetail: true,
        );
      }
    }

    int sizeBytes = 0;
    try {
      sizeBytes = finalPath == null ? 0 : await File(finalPath).length();
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessDegraded,
        fields: {
          'operation': LogValue.token('backup_create'),
          'phase': LogValue.token('stat'),
        },
        error: error,
        stackTrace: stackTrace,
      );
      // File stat is informational for agent-test only.
    }

    AppLogger.instance.event(
      LogEvents.toolsHarnessOk,
      fields: {
        'operation': LogValue.token('backup_create'),
        'sizeBytes': LogValue.count(sizeBytes),
        'encrypted': LogValue.flag(
          securityKey != null && securityKey.isNotEmpty,
        ),
      },
    );
    return {
      'ok': true,
      'path': finalPath,
      'sizeBytes': sizeBytes,
      'encrypted': securityKey != null && securityKey.isNotEmpty,
      'manifest': _manifestToMap(result.manifest),
    };
  }

  /// Restore from a backup file written to [sourcePath]. Returns the
  /// restored statistics (counts of conversations/messages/etc.) so the
  /// agent can assert pre/post counts match.
  Future<Map<String, dynamic>> restoreBackup({
    required String sourcePath,
    String? securityKey,
  }) async {
    if (sourcePath.isEmpty) throw 'restoreBackup.sourcePath required';
    final file = File(sourcePath);
    if (!await file.exists()) {
      throw 'restoreBackup.sourcePath does not exist: $sourcePath';
    }
    final svc = container.read(backupServiceProvider);
    final result = await svc.restoreFromFile(
      filePath: sourcePath,
      securityKey: securityKey,
    );
    if (!result.success) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessDegraded,
        fields: {
          'operation': LogValue.token('backup_restore'),
          if (result.errorType != null)
            'phase': LogValue.name(result.errorType!),
        },
      );
      return {
        'ok': false,
        'error': result.error,
        'errorType': result.errorType?.name,
      };
    }
    final stats = result.restoredStats;
    AppLogger.instance.event(
      LogEvents.toolsHarnessOk,
      fields: {
        'operation': LogValue.token('backup_restore'),
        'conversationCount': LogValue.count(stats?.conversationsCount ?? 0),
        'messageCount': LogValue.count(stats?.messagesCount ?? 0),
        'attachmentCount': LogValue.count(stats?.attachmentsCount ?? 0),
      },
    );
    return {
      'ok': true,
      'restoredStats': {
        'conversationsCount': stats?.conversationsCount,
        'messagesCount': stats?.messagesCount,
        'attachmentsCount': stats?.attachmentsCount,
        'systemPromptsCount': stats?.systemPromptsCount,
        'foldersCount': stats?.foldersCount,
      },
    };
  }

  Map<String, dynamic>? _manifestToMap(BackupManifest? m) {
    if (m == null) return null;
    return {
      'version': m.version,
      'appVersion': m.appVersion,
      'createdAt': m.createdAt.toIso8601String(),
      'platform': m.platform,
      'schemaVersion': m.schemaVersion,
      'encrypted': m.encryption != null,
      'statistics': {
        'conversationsCount': m.statistics.conversationsCount,
        'messagesCount': m.statistics.messagesCount,
        'attachmentsCount': m.statistics.attachmentsCount,
        'foldersCount': m.statistics.foldersCount,
        'systemPromptsCount': m.statistics.systemPromptsCount,
      },
    };
  }
}
