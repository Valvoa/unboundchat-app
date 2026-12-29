// SPDX-License-Identifier: MIT
part of 'backup_file_service.dart';

final class _ZipEntryMetadata {
  const _ZipEntryMetadata({
    required this.name,
    required this.compressedSize,
    required this.uncompressedSize,
    this.localOffset = 0,
    this.crc32 = 0,
    this.method = 0,
    this.flags = 0,
    this.directoryOffset = 0,
  });

  final String name;
  final int compressedSize;
  final int uncompressedSize;
  final int localOffset;
  final int crc32;
  final int method;
  final int flags;
  final int directoryOffset;
}

void _requireSupportedManifestVersion(BackupManifest manifest) {
  if (manifest.version > BackupManifest.currentVersion ||
      manifest.schemaVersion > 8) {
    final locale = PlatformDispatcher.instance.locale;
    final supportedLocale = AppLocalizations.delegate.isSupported(locale)
        ? locale
        : const Locale('en');
    final strings = lookupAppLocalizations(supportedLocale);
    throw BackupException(
      '${strings.requiredUpdate}. ${strings.checkForUpdatesSubtitle}',
      BackupErrorType.incompatibleVersion,
    );
  }
}

// Pre-v5 checksums could name optional excluded files. Current writers
// promise only included bytes; absence must fail before restore is admitted.
void _requireChecksumFiles(BackupManifest manifest, Set<String> available) {
  if (manifest.version >= 5 &&
      !available.containsAll(manifest.checksums.keys)) {
    throw const BackupException(
      'Backup archive promise mismatch',
      BackupErrorType.checksumMismatch,
    );
  }
}

void _validateAgentInventory(
  BackupManifest manifest,
  Map<String, Uint8List> files,
) {
  if (manifest.version < 4) {
    if (files.isNotEmpty) {
      throw const BackupException(
        'Unexpected agent files in old backup',
        BackupErrorType.corruptedBackup,
      );
    }
    return;
  }
  if (files.length != manifest.agentFileHashes.length ||
      files.keys.any(
        (key) => !RegExp(r'^(workspace|revision)-[1-9][0-9]*$').hasMatch(key),
      )) {
    throw const BackupException(
      'Agent file inventory is incomplete',
      BackupErrorType.checksumMismatch,
    );
  }
  for (final entry in manifest.agentFileHashes.entries) {
    final bytes = files[entry.key];
    if (bytes == null ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(entry.value) ||
        crypto.sha256.convert(bytes).toString() != entry.value) {
      throw const BackupException(
        'Agent file is missing or damaged',
        BackupErrorType.checksumMismatch,
      );
    }
  }
}

/// Extracted backup data.
class ExtractedBackup {
  final BackupManifest manifest;
  final Uint8List databaseData;
  final String? encryptedApiKeys;
  final Map<String, dynamic> preferences;
  final Map<String, Uint8List> attachments;
  final Map<String, Uint8List> projectVaultFiles;
  final Map<String, Uint8List> hermesMedia;
  final Map<String, Uint8List> agentFiles;
  final Map<String, Uint8List> workspaceFiles;

  const ExtractedBackup({
    required this.manifest,
    required this.databaseData,
    this.encryptedApiKeys,
    required this.preferences,
    required this.attachments,
    this.projectVaultFiles = const {},
    this.hermesMedia = const {},
    this.agentFiles = const {},
    this.workspaceFiles = const {},
  });
}
