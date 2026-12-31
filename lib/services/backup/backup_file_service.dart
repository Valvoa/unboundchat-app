// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:io' as io;
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../core/local_data/local_data_identity.dart';
import '../../core/utils/app_directories.dart';
import '../../l10n/app_localizations.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'backup_models.dart';
import 'backup_retention.dart';
import 'backup_blob.dart';
import 'backup_storage_capacity.dart';
import 'backup_workspace_inventory.dart';

part 'backup_agent_file_inventory.dart';
part 'backup_archive_output.dart';
part 'backup_file_ownership.dart';
part 'backup_disk_archive.dart';

/// Service for creating and extracting backup ZIP archives
class BackupFileService {
  final Stream<FileSystemEntity> Function(Directory) _directoryLister;
  static Stream<FileSystemEntity> _listDirectory(Directory directory) =>
      directory.list();

  BackupFileService({
    LocalDataIdentity identity = const LocalDataIdentity.guest(),
    @visibleForTesting int archiveSizeLimitBytes = maximumBackupSizeBytes,
    @visibleForTesting int expandedSizeLimitBytes = maximumBackupSizeBytes,
    @visibleForTesting String Function()? backupFileTokenGenerator,
    @visibleForTesting
    Stream<FileSystemEntity> Function(Directory)? directoryLister,
  }) : _directoryLister = directoryLister ?? _listDirectory,
       _identity = identity,
       _backupFileTokenGenerator =
           backupFileTokenGenerator ?? _defaultBackupFileToken,
       _archiveSizeLimitBytes = _requireValidSizeLimit(
         archiveSizeLimitBytes,
         'archiveSizeLimitBytes',
       ),
       _expandedSizeLimitBytes = _requireValidSizeLimit(
         expandedSizeLimitBytes,
         'expandedSizeLimitBytes',
       );

  final LocalDataIdentity _identity;
  final String Function() _backupFileTokenGenerator;
  final int _archiveSizeLimitBytes;
  final int _expandedSizeLimitBytes;

  static const String backupExtension = '.unboundbackup';
  static const String manifestFileName = 'manifest.json';
  static const String databaseFileName = 'database.sqlite';
  static const String apiKeysFileName = 'api_keys.json.enc';
  static const String preferencesFileName = 'preferences.json';
  static const String attachmentsFolder = 'attachments';
  static const String projectVaultsFolder = 'project_vaults';
  static const String hermesMediaFolder = 'hermes_media';
  static const String agentFilesFolder = 'project_vaults/__agent_files';
  static const String workspaceFilesFolder = 'workspace_v2';
  static const String _ownershipMarkerKey = 'backup_installation_marker_v1';
  static Future<String>? _ownershipMarkerCreation;

  /// RAM ceiling for compatibility APIs explicitly returning whole byte arrays.
  /// Production capture and restore use the disk pipeline's ZIP32 ceiling.
  static const int maximumBackupSizeBytes = 256 * 1024 * 1024;

  /// ZIP32 envelope ceiling. Streaming operations do not use the RAM ceiling.
  static const int maximumDiskBackupSizeBytes = 0xfffffffe;
  static const int _maxArchiveEntries = 8192;
  static const int _maxEntryBytes = maximumBackupSizeBytes;
  static const int _compressionRatioFloorBytes = 1024 * 1024;
  static const int _maxCompressionRatio = 200;
  static const int _maxEntryNameBytes = 1024;
  static const int _endOfCentralDirectorySignature = 0x06054b50;
  static const int _centralDirectoryEntrySignature = 0x02014b50;
  static const int _minimumEndOfCentralDirectorySize = 22;
  static const int _maximumZipCommentSize = 0xffff;
  static const int _centralDirectoryEntrySize = 46;
  static const int _zip64Uint16Sentinel = 0xffff;
  static const int _zip64Uint32Sentinel = 0xffffffff;
  static const int _unixSymlinkFileType = 0xa000;
  static const int _unixDirectoryFileType = 0x4000;
  static const int _unixFileTypeMask = 0xf000;
  static const int _zipHostUnix = 3;
  static const int _zipFlagEncrypted = 0x1;
  static const int _zipFlagUtf8 = 0x800;
  static const Set<int> _supportedCompressionMethods = {0, 8};
  static final RegExp _unsafeArchivePathCharacters = RegExp(r'[\x00-\x1f:]');
  static final RegExp _windowsDrivePath = RegExp(r'^[A-Za-z]:');
  static final RegExp _backupFileTokenPattern = RegExp(r'^[0-9a-f]{8}$');

  static int _requireValidSizeLimit(int value, String name) {
    if (value <= 0 || value > maximumBackupSizeBytes) {
      throw ArgumentError.value(value, name, 'must be between 1 and 256 MiB');
    }
    return value;
  }

  static String _defaultBackupFileToken() =>
      const Uuid().v4().replaceAll('-', '').substring(0, 8);

  /// Get the backup storage directory
  /// On Windows: %APPDATA%\UnboundChat\backups (or custom path if specified)
  /// On mobile: App-specific internal storage
  ///
  /// [customPath] allows specifying a custom backup directory (desktop only).
  /// If provided, creates the directory if it doesn't exist.
  Future<Directory> getBackupDirectory({String? customPath}) async {
    if (customPath != null && customPath.isNotEmpty) {
      final dir = _partitionedCustomDirectory(customPath);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir;
    }
    return AppDirectories.getBackupsDirectory(identity: _identity);
  }

  /// Get temporary directory for backup operations
  Future<Directory> getTempBackupDirectory() async {
    final tempDir = await getTemporaryDirectory();
    final backupTempDir = Directory(
      p.join(
        tempDir.path,
        'unboundchat_backup',
        _identity.isGuest ? 'guest' : _identity.namespace!,
      ),
    );
    if (await backupTempDir.exists()) {
      await backupTempDir.delete(recursive: true);
    }
    await backupTempDir.create(recursive: true);
    return backupTempDir;
  }

  /// Returns versioned retention authority for one installation and account.
  /// The installation seed never travels in portable settings. Legacy names
  /// cannot prove account ownership and are deliberately protected.
  static Future<String> getOrCreateOwnershipMarker({
    LocalDataIdentity identity = const LocalDataIdentity.guest(),
  }) async {
    final preferences = await SharedPreferences.getInstance();
    final existing = preferences.getString(_ownershipMarkerKey);
    if (_isValidOwnershipMarker(existing)) {
      return _accountOwnershipMarker(existing!, identity);
    }

    final inProgress = _ownershipMarkerCreation;
    if (inProgress != null) {
      return _accountOwnershipMarker(await inProgress, identity);
    }

    final creation = () async {
      final currentPreferences = await SharedPreferences.getInstance();
      final current = currentPreferences.getString(_ownershipMarkerKey);
      if (_isValidOwnershipMarker(current)) return current!;

      final marker = const Uuid().v4().replaceAll('-', '');
      final persisted = await currentPreferences.setString(
        _ownershipMarkerKey,
        marker,
      );
      if (!persisted ||
          currentPreferences.getString(_ownershipMarkerKey) != marker) {
        throw const BackupException(
          'Backup ownership marker could not be persisted',
          BackupErrorType.fileAccessDenied,
        );
      }
      return marker;
    }();
    _ownershipMarkerCreation = creation;
    try {
      return _accountOwnershipMarker(await creation, identity);
    } finally {
      if (identical(_ownershipMarkerCreation, creation)) {
        _ownershipMarkerCreation = null;
      }
    }
  }

  static bool _isValidOwnershipMarker(String? marker) =>
      marker != null && RegExp(r'^[0-9a-f]{32}$').hasMatch(marker);

  /// Whether [fileName] carries the exact versioned retention authority.
  static bool isOwnedBackupFileName(String fileName, String marker) =>
      _isOwnedBackupFileName(fileName, marker);

  /// Keeps only backups owned by this installation and captured account.
  ///
  /// All legacy names are protected: installation-only markers cannot identify
  /// the account that created them.
  static Future<List<CloudBackupInfo>> ownedCloudBackups(
    Iterable<CloudBackupInfo> backups, {
    required LocalDataIdentity identity,
  }) => _ownedCloudBackups(backups, identity: identity);

  /// Collects a remote backup while enforcing the ingress bound per chunk.
  ///
  /// The check happens before a chunk is retained, so a lying or absent
  /// content-length cannot force unbounded allocation.
  static Future<Uint8List> collectBoundedIngress(
    Stream<List<int>> stream, {
    int? declaredSize,
    int maximumSizeBytes = maximumBackupSizeBytes,
    void Function(int downloaded, int total)? onProgress,
  }) async {
    if (maximumSizeBytes <= 0 ||
        maximumSizeBytes > maximumBackupSizeBytes ||
        declaredSize != null &&
            (declaredSize <= 0 || declaredSize > maximumSizeBytes)) {
      throw const BackupException(
        'Remote backup has unsupported size metadata',
        BackupErrorType.cloudDownloadFailed,
      );
    }

    final chunks = BytesBuilder(copy: false);
    var downloaded = 0;
    await for (final chunk in stream) {
      if (chunk.length > maximumSizeBytes - downloaded ||
          declaredSize != null && chunk.length > declaredSize - downloaded) {
        throw const BackupException(
          'Remote backup exceeded the supported ingress size',
          BackupErrorType.cloudDownloadFailed,
        );
      }
      chunks.add(chunk);
      downloaded += chunk.length;
      onProgress?.call(downloaded, declaredSize ?? 0);
    }
    if (declaredSize != null && downloaded != declaredSize) {
      throw const BackupException(
        'Remote backup size did not match its metadata',
        BackupErrorType.cloudDownloadFailed,
      );
    }
    return chunks.takeBytes();
  }

  /// Generate a filename bound to this installation and captured account.
  Future<String> generateBackupFileName() async {
    final now = DateTime.now();
    final timestamp =
        '${now.year}${_pad(now.month)}${_pad(now.day)}_${_pad(now.hour)}${_pad(now.minute)}${_pad(now.second)}';
    final marker = await getOrCreateOwnershipMarker(identity: _identity);
    final token = _backupFileTokenGenerator();
    if (!_backupFileTokenPattern.hasMatch(token)) {
      throw StateError('Backup filename token must be 8 lowercase hex digits');
    }
    return 'unboundchat_backup_${marker}_${timestamp}_$token$backupExtension';
  }

  String _pad(int value) => value.toString().padLeft(2, '0');

  /// Calculate SHA-256 checksum of data
  ///
  /// Uses background isolate for data > 64KB to prevent ANR on Android.
  Future<String> calculateChecksum(Uint8List data) async {
    if (data.length < 65536) {
      final digest = crypto.sha256.convert(data);
      return 'sha256:${digest.toString()}';
    }
    final hash = await Isolate.run(() {
      final digest = crypto.sha256.convert(data);
      return digest.toString();
    });
    return 'sha256:$hash';
  }

  /// Calculate SHA-256 checksum of a file
  Future<String> calculateFileChecksum(File file) async {
    final bytes = await file.readAsBytes();
    return await calculateChecksum(bytes);
  }

  /// Reads backup source files only after their complete metadata set fits
  /// within the expanded-payload budget.
  ///
  /// The returned keys match [files]. A source that changes size between
  /// preflight and streaming is rejected rather than trusting stale metadata.
  Future<Map<String, Uint8List>> readSourceFiles(
    Map<String, File> files, {
    BackupProgressCallback? onProgress,
    int reservedBytes = 0,
  }) async {
    final metadata = <String, ({File file, int size})>{};
    if (reservedBytes < 0 || reservedBytes > _expandedSizeLimitBytes) {
      throw const BackupException(
        'Backup capture exceeded the size budget',
        BackupErrorType.sizeLimitExceeded,
      );
    }
    var remainingBytes = _expandedSizeLimitBytes - reservedBytes;
    for (final entry in files.entries) {
      late final FileStat stat;
      try {
        stat = await entry.value.stat();
      } on FileSystemException catch (error) {
        throw BackupException(
          'A backup source file could not be inspected',
          BackupErrorType.fileAccessDenied,
          error,
        );
      }
      if (stat.type != FileSystemEntityType.file || stat.size < 0) {
        throw const BackupException(
          'A backup source has unsupported file metadata',
          BackupErrorType.fileAccessDenied,
        );
      }
      if (stat.size > remainingBytes) {
        throw BackupException(
          'Backup sources exceed the supported size limit of '
          '$_expandedSizeLimitBytes bytes',
          BackupErrorType.sizeLimitExceeded,
        );
      }
      remainingBytes -= stat.size;
      metadata[entry.key] = (file: entry.value, size: stat.size);
    }

    final result = <String, Uint8List>{};
    var processed = 0;
    for (final entry in metadata.entries) {
      result[entry.key] = await _readFileExactly(
        entry.value.file,
        expectedSize: entry.value.size,
        maximumSize: _expandedSizeLimitBytes,
        changedMessage: 'A backup source changed size while it was being read',
      );
      processed++;
      onProgress?.call(
        BackupProgress(
          stage: BackupStage.packingAttachments,
          progress: metadata.isEmpty ? 1 : processed / metadata.length,
          currentItem: entry.key,
          processedItems: processed,
          totalItems: metadata.length,
        ),
      );
    }
    return result;
  }

  /// Collects a picker-provided backup stream under its declared metadata
  /// size and the authoritative envelope limit.
  Future<Uint8List> readBackupStream(
    Stream<List<int>> stream, {
    required int declaredSize,
  }) {
    return _readStreamExactly(
      stream,
      expectedSize: declaredSize,
      maximumSize: _archiveSizeLimitBytes,
      changedMessage: 'Backup envelope changed size while it was being read',
    );
  }

  static Future<Uint8List> _readFileExactly(
    File file, {
    required int expectedSize,
    required int maximumSize,
    required String changedMessage,
  }) async {
    try {
      return await _readStreamExactly(
        file.openRead(),
        expectedSize: expectedSize,
        maximumSize: maximumSize,
        changedMessage: changedMessage,
      );
    } on BackupException {
      rethrow;
    } on FileSystemException catch (error) {
      throw BackupException(
        'A backup file could not be read',
        BackupErrorType.fileAccessDenied,
        error,
      );
    }
  }

  static Future<Uint8List> _readStreamExactly(
    Stream<List<int>> stream, {
    required int expectedSize,
    required int maximumSize,
    required String changedMessage,
  }) async {
    if (expectedSize < 0 || expectedSize > maximumSize) {
      throw BackupException(changedMessage, BackupErrorType.corruptedBackup);
    }
    final bytes = BytesBuilder(copy: false);
    var readBytes = 0;
    await for (final chunk in stream) {
      if (chunk.length > expectedSize - readBytes ||
          chunk.length > maximumSize - readBytes) {
        throw BackupException(changedMessage, BackupErrorType.corruptedBackup);
      }
      bytes.add(chunk);
      readBytes += chunk.length;
    }
    if (readBytes != expectedSize) {
      throw BackupException(changedMessage, BackupErrorType.corruptedBackup);
    }
    return bytes.takeBytes();
  }

  /// Create a ZIP archive from backup data
  Future<Uint8List> createArchive({
    required BackupManifest manifest,
    required Uint8List databaseData,
    required String encryptedApiKeys,
    required Map<String, dynamic> preferences,
    required Map<String, Uint8List> attachments,
    Map<String, Uint8List> projectVaultFiles = const {},
    Map<String, Uint8List> hermesMedia = const {},
    Map<String, Uint8List> agentFiles = const {},
    Map<String, Uint8List> workspaceFiles = const {},
    BackupProgressCallback? onProgress,
  }) async {
    final manifestJson = jsonEncode(manifest.toJson());
    final manifestBytes = utf8.encode(manifestJson);
    final apiKeysBytes = utf8.encode(encryptedApiKeys);
    final prefsJson = jsonEncode(preferences);
    final prefsBytes = utf8.encode(prefsJson);
    final canonicalNames = <String>{
      manifestFileName,
      databaseFileName,
      apiKeysFileName,
      preferencesFileName,
    };
    final canonicalAttachments = _canonicalizeCreationFiles(
      attachmentsFolder,
      attachments,
      canonicalNames,
    );
    final canonicalProjectVaultFiles = _canonicalizeCreationFiles(
      projectVaultsFolder,
      projectVaultFiles,
      canonicalNames,
    );
    _validateMediaInventory(manifest, hermesMedia);
    final canonicalHermesMedia = _canonicalizeCreationFiles(
      hermesMediaFolder,
      hermesMedia,
      canonicalNames,
    );
    final canonicalAgentFiles = _canonicalizeCreationFiles(
      agentFilesFolder,
      agentFiles,
      canonicalNames,
    );
    _validateAgentInventory(manifest, agentFiles);
    BackupWorkspaceEntry.validate(
      manifest.version,
      manifest.workspaceFiles,
      workspaceFiles,
    );
    final canonicalWorkspaceFiles = _canonicalizeCreationFiles(
      workspaceFilesFolder,
      workspaceFiles,
      canonicalNames,
    );
    _validateCreationPayloadSize(
      manifestSize: manifestBytes.length,
      databaseSize: databaseData.length,
      apiKeysSize: apiKeysBytes.length,
      preferencesSize: prefsBytes.length,
      attachmentData: canonicalAttachments.values,
      projectVaultData: canonicalProjectVaultFiles.values,
      hermesMediaData: canonicalHermesMedia.values,
      agentFilesData: canonicalAgentFiles.values,
      workspaceFilesData: canonicalWorkspaceFiles.values,
    );

    onProgress?.call(
      const BackupProgress(
        stage: BackupStage.creatingArchive,
        progress: 0.1,
        currentItem: 'manifest.json',
      ),
    );

    onProgress?.call(
      const BackupProgress(
        stage: BackupStage.creatingArchive,
        progress: 0.3,
        currentItem: 'database.sqlite',
      ),
    );

    onProgress?.call(
      const BackupProgress(
        stage: BackupStage.creatingArchive,
        progress: 0.4,
        currentItem: 'api_keys.json.enc',
      ),
    );

    onProgress?.call(
      const BackupProgress(
        stage: BackupStage.creatingArchive,
        progress: 0.5,
        currentItem: 'preferences.json',
      ),
    );

    int processedAttachments = 0;
    final totalAttachments = attachments.length + projectVaultFiles.length;

    for (final entry in attachments.entries) {
      processedAttachments++;
      final attachmentProgress = totalAttachments > 0
          ? 0.5 + (0.5 * processedAttachments / totalAttachments)
          : 1.0;

      onProgress?.call(
        BackupProgress(
          stage: BackupStage.creatingArchive,
          progress: attachmentProgress,
          currentItem: entry.key,
          processedItems: processedAttachments,
          totalItems: totalAttachments,
        ),
      );
    }
    for (final entry in projectVaultFiles.entries) {
      processedAttachments++;
      final attachmentProgress = totalAttachments > 0
          ? 0.5 + (0.5 * processedAttachments / totalAttachments)
          : 1.0;

      onProgress?.call(
        BackupProgress(
          stage: BackupStage.creatingArchive,
          progress: attachmentProgress,
          currentItem: entry.key,
          processedItems: processedAttachments,
          totalItems: totalAttachments,
        ),
      );
    }

    final zipData = await Isolate.run(() {
      final archive = Archive()
        ..addFile(_storedFile(manifestFileName, manifestBytes))
        ..addFile(_storedFile(databaseFileName, databaseData))
        ..addFile(_storedFile(apiKeysFileName, apiKeysBytes))
        ..addFile(_storedFile(preferencesFileName, prefsBytes));

      for (final entry in canonicalAttachments.entries) {
        archive.addFile(_storedFile(entry.key, entry.value));
      }
      for (final entry in canonicalProjectVaultFiles.entries) {
        archive.addFile(_storedFile(entry.key, entry.value));
      }

      for (final entry in canonicalHermesMedia.entries) {
        archive.addFile(_storedFile(entry.key, entry.value));
      }
      for (final entry in canonicalAgentFiles.entries) {
        archive.addFile(_storedFile(entry.key, entry.value));
      }
      for (final entry in canonicalWorkspaceFiles.entries) {
        archive.addFile(_storedFile(entry.key, entry.value));
      }
      return Uint8List.fromList(ZipEncoder().encode(archive));
    });
    if (zipData.length > _archiveSizeLimitBytes) {
      throw BackupException(
        'Created backup archive exceeds the supported size limit of '
        '$_archiveSizeLimitBytes bytes',
        BackupErrorType.sizeLimitExceeded,
      );
    }

    AppLogger.instance.event(
      LogEvents.backupArchiveTrace,
      fields: {
        'phase': LogValue.token('create_complete'),
        'fileCount': LogValue.count(
          attachments.length +
              projectVaultFiles.length +
              hermesMedia.length +
              agentFiles.length +
              workspaceFiles.length +
              4,
        ),
        'byteCount': LogValue.count(zipData.length),
      },
    );

    return zipData;
  }

  static ArchiveFile _storedFile(String name, List<int> data) {
    return ArchiveFile.noCompress(name, data.length, data);
  }

  static Map<String, Uint8List> _canonicalizeCreationFiles(
    String folder,
    Map<String, Uint8List> files,
    Set<String> canonicalNames,
  ) {
    final canonicalFiles = <String, Uint8List>{};
    for (final entry in files.entries) {
      final canonicalName = _canonicalArchivePath('$folder/${entry.key}');
      _requireSupportedArchivePath(canonicalName);
      if (utf8.encode(canonicalName).length > _maxEntryNameBytes) {
        throw const BackupException(
          'Cannot create backup: an entry path is too long',
          BackupErrorType.corruptedBackup,
        );
      }
      if (!canonicalNames.add(canonicalName)) {
        throw const BackupException(
          'Cannot create backup: duplicate entry paths',
          BackupErrorType.corruptedBackup,
        );
      }
      if (canonicalNames.length > _maxArchiveEntries) {
        throw const BackupException(
          'Cannot create backup: too many archive entries',
          BackupErrorType.corruptedBackup,
        );
      }
      canonicalFiles[canonicalName] = entry.value;
    }
    return canonicalFiles;
  }

  void _validateCreationPayloadSize({
    required int manifestSize,
    required int databaseSize,
    required int apiKeysSize,
    required int preferencesSize,
    required Iterable<Uint8List> attachmentData,
    required Iterable<Uint8List> projectVaultData,
    required Iterable<Uint8List> hermesMediaData,
    required Iterable<Uint8List> agentFilesData,
    required Iterable<Uint8List> workspaceFilesData,
  }) {
    var remainingBytes = _expandedSizeLimitBytes;

    void include(int entrySize) {
      if (entrySize > remainingBytes) {
        throw BackupException(
          'Backup contents exceed the supported size limit of '
          '$_expandedSizeLimitBytes bytes',
          BackupErrorType.sizeLimitExceeded,
        );
      }
      remainingBytes -= entrySize;
    }

    include(manifestSize);
    include(databaseSize);
    include(apiKeysSize);
    include(preferencesSize);
    for (final data in attachmentData) {
      include(data.length);
    }
    for (final data in projectVaultData) {
      include(data.length);
    }
    for (final data in hermesMediaData) {
      include(data.length);
    }
    for (final data in agentFilesData) {
      include(data.length);
    }
    for (final data in workspaceFilesData) {
      include(data.length);
    }
  }

  List<_ZipEntryMetadata> _preflightArchive(Uint8List data) => _preflightZip(
    _ZipView(InputMemoryStream(data)),
    archiveLimit: _archiveSizeLimitBytes,
    expandedLimit: _expandedSizeLimitBytes,
    entryLimit: _maxEntryBytes,
  );

  List<_ZipEntryMetadata> _preflightZip(
    _ZipView data, {
    required int archiveLimit,
    required int expandedLimit,
    required int entryLimit,
  }) {
    if (data.length > archiveLimit) {
      throw const BackupException(
        'Backup archive exceeds the supported size limit',
        BackupErrorType.corruptedBackup,
      );
    }
    if (data.length < _minimumEndOfCentralDirectorySize) {
      throw const BackupException(
        'Backup archive is not a valid ZIP file',
        BackupErrorType.corruptedBackup,
      );
    }

    final bytes = data;
    final tailStart = data.length > 65557 ? data.length - 65557 : 0;
    final tail = data.sublist(tailStart, data.length);
    final tailOffset = _findEndOfCentralDirectory(ByteData.sublistView(tail));
    final eocdOffset = tailOffset == null ? null : tailStart + tailOffset;
    if (eocdOffset == null) {
      throw const BackupException(
        'Backup archive is missing its ZIP directory',
        BackupErrorType.corruptedBackup,
      );
    }

    final diskNumber = bytes.getUint16(eocdOffset + 4, Endian.little);
    final directoryDisk = bytes.getUint16(eocdOffset + 6, Endian.little);
    final entriesOnDisk = bytes.getUint16(eocdOffset + 8, Endian.little);
    final entryCount = bytes.getUint16(eocdOffset + 10, Endian.little);
    final directorySize = bytes.getUint32(eocdOffset + 12, Endian.little);
    final directoryOffset = bytes.getUint32(eocdOffset + 16, Endian.little);

    if (diskNumber != 0 || directoryDisk != 0 || entriesOnDisk != entryCount) {
      throw const BackupException(
        'Multi-volume backup archives are not supported',
        BackupErrorType.corruptedBackup,
      );
    }
    if (entryCount == _zip64Uint16Sentinel ||
        directorySize == _zip64Uint32Sentinel ||
        directoryOffset == _zip64Uint32Sentinel) {
      throw const BackupException(
        'ZIP64 backup archives are not supported',
        BackupErrorType.corruptedBackup,
      );
    }
    if (entryCount > _maxArchiveEntries) {
      throw const BackupException(
        'Backup archive contains too many entries',
        BackupErrorType.corruptedBackup,
      );
    }

    final directoryEnd = directoryOffset + directorySize;
    if (directoryEnd < directoryOffset || directoryEnd != eocdOffset) {
      throw const BackupException(
        'Backup archive has an invalid ZIP directory',
        BackupErrorType.corruptedBackup,
      );
    }

    final entries = <_ZipEntryMetadata>[];
    final canonicalNames = <String>{};
    var remainingExpandedBytes = expandedLimit;
    var offset = directoryOffset;

    for (var index = 0; index < entryCount; index++) {
      if (offset + _centralDirectoryEntrySize > directoryEnd ||
          bytes.getUint32(offset, Endian.little) !=
              _centralDirectoryEntrySignature) {
        throw const BackupException(
          'Backup archive has a malformed ZIP directory',
          BackupErrorType.corruptedBackup,
        );
      }

      final versionMadeBy = bytes.getUint16(offset + 4, Endian.little);
      final flags = bytes.getUint16(offset + 8, Endian.little);
      final compressionMethod = bytes.getUint16(offset + 10, Endian.little);
      final compressedSize = bytes.getUint32(offset + 20, Endian.little);
      final uncompressedSize = bytes.getUint32(offset + 24, Endian.little);
      final nameLength = bytes.getUint16(offset + 28, Endian.little);
      final extraLength = bytes.getUint16(offset + 30, Endian.little);
      final commentLength = bytes.getUint16(offset + 32, Endian.little);
      final startDisk = bytes.getUint16(offset + 34, Endian.little);
      final externalAttributes = bytes.getUint32(offset + 38, Endian.little);
      final entryEnd =
          offset +
          _centralDirectoryEntrySize +
          nameLength +
          extraLength +
          commentLength;

      if (entryEnd > directoryEnd ||
          nameLength == 0 ||
          nameLength > _maxEntryNameBytes ||
          startDisk != 0) {
        throw const BackupException(
          'Backup archive contains invalid entry metadata',
          BackupErrorType.corruptedBackup,
        );
      }
      if ((flags & _zipFlagEncrypted) != 0) {
        throw const BackupException(
          'Nested encrypted ZIP entries are not supported',
          BackupErrorType.corruptedBackup,
        );
      }
      if (!_supportedCompressionMethods.contains(compressionMethod)) {
        throw const BackupException(
          'Backup archive uses an unsupported compression method',
          BackupErrorType.corruptedBackup,
        );
      }

      final nameStart = offset + _centralDirectoryEntrySize;
      final nameBytes = data.sublist(nameStart, nameStart + nameLength);
      final rawName = (flags & _zipFlagUtf8) != 0
          ? utf8.decode(nameBytes)
          : latin1.decode(nameBytes);
      final canonicalName = _canonicalArchivePath(rawName);
      if (canonicalName.startsWith('$hermesMediaFolder/') &&
          rawName != canonicalName) {
        throw const BackupException(
          'Noncanonical media archive path',
          BackupErrorType.corruptedBackup,
        );
      }
      _requireSupportedArchivePath(canonicalName);

      if (!canonicalNames.add(canonicalName)) {
        throw const BackupException(
          'Backup archive contains duplicate entry paths',
          BackupErrorType.corruptedBackup,
        );
      }

      final hostSystem = versionMadeBy >> 8;
      final unixFileType = (externalAttributes >> 16) & _unixFileTypeMask;
      if ((hostSystem == _zipHostUnix &&
              unixFileType == _unixSymlinkFileType) ||
          unixFileType == _unixDirectoryFileType ||
          rawName.endsWith('/') ||
          rawName.endsWith(r'\')) {
        throw const BackupException(
          'Backup archive contains unsupported link or directory entries',
          BackupErrorType.corruptedBackup,
        );
      }
      if (uncompressedSize > entryLimit) {
        throw const BackupException(
          'Backup archive entry exceeds the supported size limit',
          BackupErrorType.corruptedBackup,
        );
      }

      if (uncompressedSize > remainingExpandedBytes) {
        throw const BackupException(
          'Backup archive expands beyond the supported size limit',
          BackupErrorType.corruptedBackup,
        );
      }
      remainingExpandedBytes -= uncompressedSize;
      if (uncompressedSize >= _compressionRatioFloorBytes &&
          (compressedSize == 0 ||
              uncompressedSize > compressedSize * _maxCompressionRatio)) {
        throw const BackupException(
          'Backup archive entry has an unsafe compression ratio',
          BackupErrorType.corruptedBackup,
        );
      }

      entries.add(
        _ZipEntryMetadata(
          name: canonicalName,
          compressedSize: compressedSize,
          uncompressedSize: uncompressedSize,
          localOffset: bytes.getUint32(offset + 42, Endian.little),
          crc32: bytes.getUint32(offset + 16, Endian.little),
          method: compressionMethod,
          flags: flags,
          directoryOffset: directoryOffset,
        ),
      );
      offset = entryEnd;
    }

    if (offset != directoryEnd) {
      throw const BackupException(
        'Backup archive has trailing ZIP directory data',
        BackupErrorType.corruptedBackup,
      );
    }
    return entries;
  }

  static int? _findEndOfCentralDirectory(ByteData bytes) {
    final firstCandidate =
        bytes.lengthInBytes - _minimumEndOfCentralDirectorySize;
    final lastCandidate = firstCandidate - _maximumZipCommentSize;
    for (
      var offset = firstCandidate;
      offset >= lastCandidate && offset >= 0;
      offset--
    ) {
      if (bytes.getUint32(offset, Endian.little) !=
          _endOfCentralDirectorySignature) {
        continue;
      }
      final commentLength = bytes.getUint16(offset + 20, Endian.little);
      if (offset + _minimumEndOfCentralDirectorySize + commentLength ==
          bytes.lengthInBytes) {
        return offset;
      }
    }
    return null;
  }

  static String _canonicalArchivePath(String rawPath) {
    final slashPath = rawPath.replaceAll(r'\', '/');
    if (slashPath.isEmpty ||
        slashPath.startsWith('/') ||
        _windowsDrivePath.hasMatch(slashPath) ||
        _unsafeArchivePathCharacters.hasMatch(slashPath)) {
      throw const BackupException(
        'Backup archive contains an unsafe entry path',
        BackupErrorType.corruptedBackup,
      );
    }
    final segments = slashPath.split('/');
    if (segments.any(
      (segment) => segment.isEmpty || segment == '.' || segment == '..',
    )) {
      throw const BackupException(
        'Backup archive contains an unsafe entry path',
        BackupErrorType.corruptedBackup,
      );
    }
    return segments.join('/');
  }

  static void _requireSupportedArchivePath(String path) {
    if (RegExp(r'^workspace_v2/[0-9a-f]{64}$').hasMatch(path)) return;
    if (path == manifestFileName ||
        path == databaseFileName ||
        path == apiKeysFileName ||
        path == preferencesFileName) {
      return;
    }
    if (RegExp(
      r'^hermes_media/[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\.uhb$',
    ).hasMatch(path)) {
      return;
    }
    if (path.startsWith('$attachmentsFolder/')) {
      final relative = path.substring(attachmentsFolder.length + 1);
      if (relative.isNotEmpty && !relative.contains('/')) return;
    }
    if (path.startsWith('$projectVaultsFolder/')) {
      final relative = path.substring(projectVaultsFolder.length + 1);
      if (relative.isNotEmpty) return;
    }
    throw const BackupException(
      'Backup archive contains an unexpected entry path',
      BackupErrorType.corruptedBackup,
    );
  }

  static BackupException _corruptedArchive(Object error) {
    return BackupException(
      'Backup archive is malformed or corrupted',
      BackupErrorType.corruptedBackup,
      error,
    );
  }

  /// Extract a ZIP archive after validating its complete central directory.
  Future<ExtractedBackup> extractArchive(
    Uint8List archiveData, {
    BackupProgressCallback? onProgress,
  }) async {
    AppLogger.instance.event(
      LogEvents.backupArchiveTrace,
      fields: {
        'phase': LogValue.token('extract_start'),
        'byteCount': LogValue.count(archiveData.length),
      },
    );

    onProgress?.call(
      const BackupProgress(stage: BackupStage.extractingArchive, progress: 0.0),
    );

    late final List<_ZipEntryMetadata> preflightEntries;
    late final Archive archive;
    try {
      preflightEntries = _preflightArchive(archiveData);
      archive = ZipDecoder().decodeBytes(archiveData);
    } on BackupException {
      rethrow;
    } catch (error) {
      throw _corruptedArchive(error);
    }

    if (archive.files.length != preflightEntries.length) {
      throw const BackupException(
        'Backup archive entries do not match its ZIP directory',
        BackupErrorType.corruptedBackup,
      );
    }
    final metadataByName = {
      for (final entry in preflightEntries) entry.name: entry,
    };

    AppLogger.instance.event(
      LogEvents.backupArchiveTrace,
      fields: {
        'phase': LogValue.token('extract_inventory'),
        'fileCount': LogValue.count(archive.files.length),
      },
    );

    BackupManifest? manifest;
    Uint8List? databaseData;
    String? encryptedApiKeys;
    Map<String, dynamic>? preferences;
    final attachments = <String, Uint8List>{};
    final projectVaultFiles = <String, Uint8List>{};
    final hermesMedia = <String, Uint8List>{};
    final agentFiles = <String, Uint8List>{};
    final workspaceFiles = <String, Uint8List>{};

    final totalFiles = archive.files.length;
    var processedFiles = 0;

    try {
      for (final file in archive.files) {
        final canonicalName = _canonicalArchivePath(file.name);
        final metadata = metadataByName[canonicalName];
        final compressedLength = file.rawContent?.length;
        if (metadata == null ||
            metadata.name != canonicalName ||
            metadata.uncompressedSize != file.size ||
            metadata.compressedSize != compressedLength ||
            !file.isFile ||
            file.isSymbolicLink) {
          throw const BackupException(
            'Backup archive entry metadata changed during decoding',
            BackupErrorType.corruptedBackup,
          );
        }

        final output = _BoundedArchiveOutput(metadata.uncompressedSize);
        file.writeContent(output);
        final content = output.getBytes();
        if (content.length != metadata.uncompressedSize ||
            (file.crc32 != null && getCrc32(content) != file.crc32)) {
          throw const BackupException(
            'Backup archive entry failed integrity validation',
            BackupErrorType.corruptedBackup,
          );
        }

        if (canonicalName == manifestFileName) {
          final decoded = jsonDecode(utf8.decode(content));
          if (decoded is! Map<String, dynamic>) {
            throw const BackupException(
              'Backup archive contains an invalid manifest',
              BackupErrorType.corruptedBackup,
            );
          }
          manifest = BackupManifest.fromJson(decoded);
        } else if (canonicalName == databaseFileName) {
          databaseData = content;
        } else if (canonicalName == apiKeysFileName) {
          encryptedApiKeys = utf8.decode(content);
        } else if (canonicalName == preferencesFileName) {
          final decoded = jsonDecode(utf8.decode(content));
          if (decoded is! Map<String, dynamic>) {
            throw const BackupException(
              'Backup archive contains invalid preferences',
              BackupErrorType.corruptedBackup,
            );
          }
          preferences = decoded;
        } else if (canonicalName.startsWith('$hermesMediaFolder/')) {
          hermesMedia[canonicalName.substring(hermesMediaFolder.length + 1)] =
              content;
        } else if (canonicalName.startsWith('$attachmentsFolder/')) {
          final relativePath = canonicalName.substring(
            attachmentsFolder.length + 1,
          );
          attachments[relativePath] = content;
        } else if (canonicalName.startsWith('$agentFilesFolder/')) {
          agentFiles[canonicalName.substring(agentFilesFolder.length + 1)] =
              content;
        } else if (canonicalName.startsWith('$workspaceFilesFolder/')) {
          workspaceFiles[canonicalName.substring(
                workspaceFilesFolder.length + 1,
              )] =
              content;
        } else {
          final relativePath = canonicalName.substring(
            projectVaultsFolder.length + 1,
          );
          projectVaultFiles[relativePath] = content;
        }

        processedFiles++;
        onProgress?.call(
          BackupProgress(
            stage: BackupStage.extractingArchive,
            progress: processedFiles / totalFiles,
            currentItem: canonicalName,
            processedItems: processedFiles,
            totalItems: totalFiles,
          ),
        );
      }
    } on BackupException {
      rethrow;
    } catch (error) {
      throw _corruptedArchive(error);
    }

    if (manifest == null) {
      throw const BackupException(
        'Backup archive is missing manifest',
        BackupErrorType.corruptedBackup,
      );
    }
    _requireSupportedManifestVersion(manifest);
    if (databaseData == null) {
      throw const BackupException(
        'Backup archive is missing database',
        BackupErrorType.corruptedBackup,
      );
    }

    _validateMediaInventory(manifest, hermesMedia);
    _validateAgentInventory(manifest, agentFiles);
    BackupWorkspaceEntry.validate(
      manifest.version,
      manifest.workspaceFiles,
      workspaceFiles,
    );
    return ExtractedBackup(
      manifest: manifest,
      databaseData: databaseData,
      encryptedApiKeys: encryptedApiKeys,
      preferences: preferences ?? {},
      attachments: attachments,
      projectVaultFiles: projectVaultFiles,
      hermesMedia: hermesMedia,
      agentFiles: agentFiles,
      workspaceFiles: workspaceFiles,
    );
  }

  static void _validateMediaInventory(
    BackupManifest manifest,
    Map<String, Uint8List> files,
  ) {
    try {
      final entries = HermesMediaBackupEntry.parseManifest(manifest.toJson());
      if (entries.length != files.length) {
        throw const FormatException('Media archive inventory mismatch');
      }
      for (final entry in entries) {
        final bytes = files['${entry.assetId}.uhb'];
        if (bytes == null ||
            bytes.length != entry.encryptedSize ||
            crypto.sha256.convert(bytes).toString() != entry.encryptedSha256) {
          throw const FormatException('Media archive promise mismatch');
        }
      }
    } catch (error) {
      throw _corruptedArchive(error);
    }
  }

  /// Verify checksums of extracted backup data
  Future<void> verifyChecksums(
    ExtractedBackup backup, {
    BackupProgressCallback? onProgress,
  }) async {
    final checksums = backup.manifest.checksums;
    _requireChecksumFiles(backup.manifest, {
      'database',
      for (final key in backup.attachments.keys) 'attachments/$key',
      for (final key in backup.projectVaultFiles.keys) 'project_vaults/$key',
    });

    // Verify database checksum
    if (checksums.containsKey('database')) {
      final expected = checksums['database']!;
      final actual = await calculateChecksum(backup.databaseData);
      if (expected != actual) {
        throw const BackupException(
          'Database checksum mismatch - backup may be corrupted',
          BackupErrorType.checksumMismatch,
        );
      }
    }

    onProgress?.call(
      const BackupProgress(
        stage: BackupStage.extractingArchive,
        progress: 0.5,
        currentItem: 'Verifying database checksum',
      ),
    );

    // Verify attachment checksums
    int verified = 0;
    final totalToVerify =
        backup.attachments.length + backup.projectVaultFiles.length;

    for (final entry in backup.attachments.entries) {
      final checksumKey = 'attachments/${entry.key}';
      if (checksums.containsKey(checksumKey)) {
        final expected = checksums[checksumKey]!;
        final actual = await calculateChecksum(entry.value);
        if (expected != actual) {
          throw BackupException(
            'Attachment checksum mismatch: ${entry.key}',
            BackupErrorType.checksumMismatch,
          );
        }
      }

      verified++;
      onProgress?.call(
        BackupProgress(
          stage: BackupStage.extractingArchive,
          progress: 0.5 + (0.5 * verified / totalToVerify),
          currentItem: 'Verifying ${entry.key}',
          processedItems: verified,
          totalItems: totalToVerify,
        ),
      );
    }
    for (final entry in backup.projectVaultFiles.entries) {
      final checksumKey = 'project_vaults/${entry.key}';
      if (checksums.containsKey(checksumKey)) {
        final expected = checksums[checksumKey]!;
        final actual = await calculateChecksum(entry.value);
        if (expected != actual) {
          throw BackupException(
            'Project vault file checksum mismatch: ${entry.key}',
            BackupErrorType.checksumMismatch,
          );
        }
      }

      verified++;
      onProgress?.call(
        BackupProgress(
          stage: BackupStage.extractingArchive,
          progress: totalToVerify > 0
              ? 0.5 + (0.5 * verified / totalToVerify)
              : 1.0,
          currentItem: 'Verifying ${entry.key}',
          processedItems: verified,
          totalItems: totalToVerify,
        ),
      );
    }
  }

  /// Save backup file to disk
  ///
  /// [customPath] allows specifying a custom backup directory (desktop only).
  Future<File> saveBackupFile(
    Uint8List data,
    String fileName, {
    String? customPath,
  }) async {
    if (data.length > _archiveSizeLimitBytes) {
      throw const BackupException(
        'Backup envelope exceeds the supported size limit',
        BackupErrorType.corruptedBackup,
      );
    }
    final backupDir = await getBackupDirectory(customPath: customPath);
    final file = File(p.join(backupDir.path, fileName));
    await file.writeAsBytes(data);
    return file;
  }

  /// Load backup file from disk
  Future<Uint8List> loadBackupFile(String filePath) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw BackupException(
        'Backup file not found: $filePath',
        BackupErrorType.fileAccessDenied,
      );
    }
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file ||
        stat.size < 0 ||
        stat.size > _archiveSizeLimitBytes) {
      throw const BackupException(
        'Backup envelope exceeds the supported size limit',
        BackupErrorType.corruptedBackup,
      );
    }
    return _readFileExactly(
      file,
      expectedSize: stat.size,
      maximumSize: _archiveSizeLimitBytes,
      changedMessage: 'Backup envelope changed size while it was being read',
    );
  }

  /// List all local backup files
  ///
  /// [customPath] allows specifying a custom backup directory to scan.
  /// When provided, scans both the custom path AND the default path,
  /// so backups created before changing the path remain visible.
  Future<List<LocalBackupInfo>> listLocalBackups({
    String? customPath,
    BackupCancellationToken? cancellationToken,
  }) async {
    _checkScanCancellation(cancellationToken);
    final backups = <LocalBackupInfo>[];
    final scannedPaths = <String>{};

    // Scan the active partition inside a custom root if provided.
    if (customPath != null && customPath.isNotEmpty) {
      final customDirectory = _partitionedCustomDirectory(customPath);
      await _scanDirectoryForBackups(
        customDirectory.path,
        backups,
        scannedPaths,
        cancellationToken,
      );
    }

    _checkScanCancellation(cancellationToken);
    // Also scan this partition's default path so backups created before a
    // custom-path change remain visible without exposing another account.
    final defaultDir = await AppDirectories.getBackupsDirectory(
      identity: _identity,
    );
    _checkScanCancellation(cancellationToken);
    await _scanDirectoryForBackups(
      defaultDir.path,
      backups,
      scannedPaths,
      cancellationToken,
    );

    // Sort by creation date, newest first
    backups.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return backups;
  }

  void _checkScanCancellation(BackupCancellationToken? token) {
    if (token?.isCancellationRequested ?? false) {
      throw const BackupException(
        'Backup list cancelled',
        BackupErrorType.cancelled,
      );
    }
  }

  /// Reads one directory while retaining ownership of its stream subscription.
  Future<void> _scanDirectoryForBackups(
    String dirPath,
    List<LocalBackupInfo> backups,
    Set<String> scannedPaths,
    BackupCancellationToken? cancellationToken,
  ) async {
    _checkScanCancellation(cancellationToken);
    final dir = Directory(dirPath);
    if (!await dir.exists()) return;
    _checkScanCancellation(cancellationToken);
    final input = StreamIterator(_directoryLister(dir));
    Future<void> scan() async {
      while (await input.moveNext()) {
        _checkScanCancellation(cancellationToken);
        final entity = input.current;
        if (entity is File && entity.path.endsWith(backupExtension)) {
          final normalizedPath = p.normalize(entity.path);
          if (scannedPaths.contains(normalizedPath)) continue;
          scannedPaths.add(normalizedPath);
          final stat = await entity.stat();
          _checkScanCancellation(cancellationToken);
          backups.add(
            LocalBackupInfo(
              filePath: entity.path,
              fileName: p.basename(entity.path),
              createdAt: stat.modified,
              fileSize: stat.size,
            ),
          );
        }
      }
      _checkScanCancellation(cancellationToken);
    }

    try {
      final operation = scan();
      if (cancellationToken == null) {
        await operation;
      } else {
        await Future.any<void>([
          operation,
          cancellationToken.whenCancellationRequested.then<void>((_) {
            throw const BackupException(
              'Backup list cancelled',
              BackupErrorType.cancelled,
            );
          }),
        ]);
      }
    } finally {
      // Cancellation stops enumeration even when a native stat is still pending.
      // Its late completion stays observed and cannot publish another result.
      await input.cancel();
    }
  }

  /// Delete a local backup file
  Future<void> deleteLocalBackup(String filePath) async {
    final file = File(filePath);
    if (await file.exists()) {
      await file.delete();
    }
  }

  Directory _partitionedCustomDirectory(String customPath) {
    if (_identity.isGuest) return Directory(customPath);
    return Directory(
      p.join(customPath, 'UnboundChat', 'accounts', _identity.namespace),
    );
  }

  /// Keep the newest eligible copies for this installation and partition
  /// across the default and configured or supplied custom backup roots.
  Future<void> cleanupOldBackups(int keepCount, {String? customPath}) async {
    final configuredPath = customPath ?? await _configuredCustomBackupPath();
    final backups = await listLocalBackups(customPath: configuredPath);
    if (backups.length <= keepCount) return;

    final marker = await getOrCreateOwnershipMarker(identity: _identity);
    backups.retainWhere((b) => isOwnedBackupFileName(b.fileName, marker));
    final policy = await BackupRetention.read(_identity);
    if (policy == null) return;
    final ranked = policy.rank(backups, (b) => b.fileName, (b) => b.createdAt);
    for (final backup in ranked.skip(keepCount)) {
      await deleteLocalBackup(backup.filePath);
    }
  }

  Future<String?> _configuredCustomBackupPath() async {
    final preferences = await SharedPreferences.getInstance();
    return preferences.getString(
      localDataPreferenceKey(_identity, 'custom_backup_path'),
    );
  }

  /// Clean up temporary backup directory
  Future<void> cleanupTempDirectory({bool strict = false}) async {
    try {
      final tempDir = await getTemporaryDirectory();
      final backupTempDir = Directory(
        p.join(
          tempDir.path,
          'unboundchat_backup',
          _identity.isGuest ? 'guest' : _identity.namespace!,
        ),
      );
      if (await backupTempDir.exists()) {
        await backupTempDir.delete(recursive: true);
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupLocalCleanupDegraded,
        error: error,
        stackTrace: stackTrace,
      );
      if (strict) {
        throw const BackupException(
          'Temporary restore plaintext cleanup must retry',
          BackupErrorType.fileAccessDenied,
        );
      }
      // Optional legacy callers retain best-effort temp-dir cleanup.
    }
  }
}
