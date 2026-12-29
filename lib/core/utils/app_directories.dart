// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;

import '../local_data/local_data_identity.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';

/// Centralized utility for app directory paths.
///
/// On Windows: Uses `%APPDATA%\UnboundChat` for app data (roaming)
/// On Android/iOS: Uses standard app-specific directories
/// On macOS/Linux: Uses Application Support directory
///
/// This ensures data is stored in the correct location for each platform,
/// not in the user's Documents folder.
class AppDirectories {
  AppDirectories._();

  static Future<Directory>? _appDataDir;
  static Directory? _cacheDir;
  static bool _windowsRootObserved = false;

  /// Get the main app data directory.
  ///
  /// This is where persistent data like the database and logs should be stored.
  /// - Windows: `%APPDATA%\UnboundChat`
  /// - macOS: `~/Library/Application Support/UnboundChat`
  /// - Linux: `~/.local/share/UnboundChat`
  /// - Android/iOS: App-specific internal storage
  static Future<Directory> getAppDataDirectory() =>
      _appDataDir ??= _resolveAppDataDirectory();

  static Future<Directory> _resolveAppDataDirectory() async {
    try {
      final platformDir =
          Platform.isWindows || Platform.isMacOS || Platform.isLinux
          ? await getApplicationSupportDirectory()
          : await getApplicationDocumentsDirectory();
      if (!await platformDir.exists()) {
        await platformDir.create(recursive: true);
      }
      // Stored absolute paths must keep the platform spelling used by older
      // releases. Only permanent locks need a resolved, non-persisted path.
      if (Platform.isWindows && !_windowsRootObserved) {
        // Diagnostics only: a filesystem that cannot resolve its final path
        // must never block the database and logs that depend on this root.
        _windowsRootObserved = true;
        try {
          final resolved = await platformDir.resolveSymbolicLinks();
          AppLogger.instance.event(
            LogEvents.storageAppDataRootObserved,
            fields: {
              'aliased': LogValue.flag(!p.equals(platformDir.path, resolved)),
            },
          );
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.storageAppDataRootObserved,
            fields: {
              'aliased': LogValue.token('unknown'),
              'failureType': LogValue.errorType(error),
            },
          );
        }
      }
      return platformDir;
    } catch (error) {
      _appDataDir = null;
      rethrow;
    }
  }

  /// Get the active local-data partition's temporary cache directory.
  static Future<Directory> getCacheDirectory({
    required LocalDataIdentity identity,
  }) async {
    _cacheDir ??= await getTemporaryDirectory();
    final partition = identity.isGuest
        ? Directory(p.join(_cacheDir!.path, 'local_data', 'guest'))
        : Directory(
            p.join(
              _cacheDir!.path,
              'local_data',
              'accounts',
              identity.namespace,
            ),
          );
    if (!await partition.exists()) {
      await partition.create(recursive: true);
    }
    return partition;
  }

  /// Get the database directory.
  static Future<Directory> getDatabaseDirectory() async {
    final appDir = await getAppDataDirectory();
    final dbDir = Directory(p.join(appDir.path, 'data'));

    if (!await dbDir.exists()) {
      await dbDir.create(recursive: true);
    }

    return dbDir;
  }

  /// Get the logs directory.
  static Future<Directory> getLogsDirectory() async {
    final appDir = await getAppDataDirectory();
    final logsDir = Directory(p.join(appDir.path, 'logs'));

    if (!await logsDir.exists()) {
      await logsDir.create(recursive: true);
    }

    return logsDir;
  }

  /// Get the active local-data partition's backups directory.
  ///
  /// Backups are stored in the app data directory, not Documents,
  /// to keep the user's Documents folder clean.
  static Future<Directory> getBackupsDirectory({
    required LocalDataIdentity identity,
  }) async {
    final appDir = await getAppDataDirectory();
    final backupsDir = identity.isGuest
        ? Directory(p.join(appDir.path, 'backups'))
        : Directory(
            p.join(appDir.path, 'backups', 'accounts', identity.namespace),
          );

    if (!await backupsDir.exists()) {
      await backupsDir.create(recursive: true);
    }

    return backupsDir;
  }

  /// Resolves the media root without touching it before lifetime-lock ownership.
  static Future<Directory> getHermesMediaDirectory({
    required LocalDataIdentity identity,
  }) async {
    if (!identity.isAuthenticated) {
      throw StateError('Private media requires an authenticated partition');
    }
    final appDir = await getAppDataDirectory();
    return Directory(
      p.join(appDir.path, 'hermes_media', 'accounts', identity.namespace),
    );
  }

  /// Permanent lock inode outside every erasable account/media root.
  static Future<File> getHermesMediaLockFile({
    required LocalDataIdentity identity,
  }) async {
    if (!identity.isAuthenticated) {
      throw StateError('Private media requires an authenticated partition');
    }
    final appDir = await getAppDataDirectory();
    return File(
      p.join(
        await appDir.resolveSymbolicLinks(),
        'hermes_media_locks',
        '${identity.namespace}.lock',
      ),
    );
  }

  /// Permanent descriptor-owned publication lock inodes, outside every
  /// erasable partition root. Collisions defer work; no caller unlinks them.
  static Future<File> getWorkspacePublicationLockFile({
    required LocalDataIdentity identity,
    required int stripe,
  }) async {
    if (stripe < 0 || stripe >= 4096) {
      throw const FormatException('workspace_publication_stripe_invalid');
    }
    final appDir = await getAppDataDirectory();
    return File(
      p.join(
        await appDir.resolveSymbolicLinks(),
        'workspace_publication_locks',
        identity.isGuest ? 'guest' : identity.namespace!,
        '$stripe.lock',
      ),
    );
  }

  /// Get the attachments directory for synced files.
  static Future<Directory> getAttachmentsDirectory({
    required LocalDataIdentity identity,
  }) async {
    final appDir = await getAppDataDirectory();
    final attachmentsDir = identity.isGuest
        ? Directory(p.join(appDir.path, 'attachments'))
        : Directory(
            p.join(appDir.path, 'attachments', 'accounts', identity.namespace),
          );

    if (!await attachmentsDir.exists()) {
      await attachmentsDir.create(recursive: true);
    }

    return attachmentsDir;
  }

  /// Get the base directory for local agent workspaces.
  ///
  /// V1 agent runs are local-only and each run stores uploaded files and
  /// generated artifacts under `agent_workspaces/<runSyncId>/`.
  static Future<Directory> getAgentWorkspacesDirectory({
    required LocalDataIdentity identity,
  }) async {
    final appDir = await getAppDataDirectory();
    final workspacesDir = identity.isGuest
        ? Directory(p.join(appDir.path, 'agent_workspaces'))
        : Directory(
            p.join(
              appDir.path,
              'agent_workspaces',
              'accounts',
              identity.namespace,
            ),
          );

    if (!await workspacesDir.exists()) {
      await workspacesDir.create(recursive: true);
    }

    return workspacesDir;
  }

  /// Get a single run-scoped agent workspace directory.
  static Future<Directory> getAgentWorkspaceDirectory(
    String runSyncId, {
    required LocalDataIdentity identity,
  }) async {
    final baseDir = await getAgentWorkspacesDirectory(identity: identity);
    final workspaceDir = Directory(p.join(baseDir.path, runSyncId));

    if (!await workspaceDir.exists()) {
      await workspaceDir.create(recursive: true);
    }

    return workspaceDir;
  }

  /// Get the base directory for local project file vaults.
  ///
  /// V1 project files are local + backup only and each project stores files
  /// under `project_vaults/<projectSyncId>/`.
  /// Publication uses [create] false to validate links before making folders.
  static Future<Directory> getProjectVaultsDirectory({
    required LocalDataIdentity identity,
    bool create = true,
  }) async {
    final appDir = await getAppDataDirectory();
    final vaultsDir = identity.isGuest
        ? Directory(p.join(appDir.path, 'project_vaults'))
        : Directory(
            p.join(
              appDir.path,
              'project_vaults',
              'accounts',
              identity.namespace,
            ),
          );

    if (create && !await vaultsDir.exists()) {
      await vaultsDir.create(recursive: true);
    }

    return vaultsDir;
  }

  /// Get a single project vault directory.
  static Future<Directory> getProjectVaultDirectory(
    String projectSyncId, {
    required LocalDataIdentity identity,
  }) async {
    final baseDir = await getProjectVaultsDirectory(identity: identity);
    final vaultDir = Directory(p.join(baseDir.path, projectSyncId));

    if (!await vaultDir.exists()) {
      await vaultDir.create(recursive: true);
    }

    return vaultDir;
  }

  /// Get the full path to the app data directory as a string.
  static Future<String> getAppDataPath() async {
    final dir = await getAppDataDirectory();
    return dir.path;
  }

  /// Clear cached directory references (useful for testing).
  static void clearCache() {
    _appDataDir = null;
    _cacheDir = null;
  }
}
