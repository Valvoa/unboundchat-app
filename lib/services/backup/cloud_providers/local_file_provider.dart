// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/local_data/local_data_identity.dart';
import '../../../core/utils/native_dialog_scope.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../../security/app_lock_service.dart';
import '../backup_file_service.dart';
import '../backup_models.dart';
import '../backup_blob.dart';
import '../backup_partial_files.dart';
import '../backup_storage_capacity.dart';
import 'cloud_provider.dart';
import 'transport_stall.dart';

/// Provider for local file operations (export/import via file picker and share)
///
/// This is not a cloud provider but follows the same interface for consistency.
/// It handles local backup file management and sharing.
class LocalFileProvider extends BaseCloudProvider {
  final BackupFileService _fileService;
  final Map<String, Directory> _ownedImports = {};
  final Set<String> _claimedImports = {};
  final LocalDataIdentity _identity;
  final Duration _stallTimeout;
  final bool _pickerGrantsExactPath;
  final Future<SharedPreferences> Function() _listPreferencesLoader;

  /// Marks the window in which a system picker owns the screen so app lock
  /// does not read the resulting pause as the user backgrounding the app.
  /// Null in tests and in any caller that builds the provider
  /// directly; the picker then simply runs unguarded.
  final TrustedPlatformInteractionRunner? _platformInteractions;

  LocalFileProvider({
    BackupFileService? fileService,
    @visibleForTesting bool? pickerGrantsExactPath,
    @visibleForTesting Duration stallTimeout = localFileStallTimeout,
    @visibleForTesting
    Future<SharedPreferences> Function()? listPreferencesLoader,
    LocalDataIdentity identity = const LocalDataIdentity.guest(),
    TrustedPlatformInteractionRunner? platformInteractions,
  }) : _fileService = fileService ?? BackupFileService(identity: identity),
       _identity = identity,
       _pickerGrantsExactPath =
           pickerGrantsExactPath ?? !(Platform.isWindows || Platform.isLinux),
       _listPreferencesLoader =
           listPreferencesLoader ?? SharedPreferences.getInstance,
       _platformInteractions = platformInteractions,
       _stallTimeout = stallTimeout {
    if (stallTimeout <= Duration.zero) {
      throw ArgumentError.value(
        stallTimeout,
        'stallTimeout',
        'must be positive',
      );
    }
  }

  /// Runs [action] — which must be the platform picker call itself and
  /// nothing more — inside the trusted-interaction window.
  Future<T> _duringPlatformPicker<T>(Future<T> Function() action) {
    final runner = _platformInteractions;
    // The app's own native dialog takes focus; it is not the user leaving.
    return NativeDialogScope.run(
      () => runner == null
          ? action()
          : runner.runTrustedPlatformInteraction(action),
    );
  }

  Future<T> _step<T>(Future<T> operation, BackupErrorType outcome) =>
      classifiedTransportStep(
        operation,
        within: _stallTimeout,
        outcome: outcome,
      );

  @override
  CloudProviderType get type => throw UnsupportedError(
    'LocalFileProvider does not have a CloudProviderType',
  );

  @override
  String get displayName => 'Local File';

  @override
  String get iconAsset => 'assets/icons/file.png';

  @override
  Future<bool> isAuthenticated() async => true; // Always available

  @override
  Future<AuthResult> signIn() async => AuthResult.success(); // No sign-in needed

  @override
  Future<void> signOut() async {} // No sign-out needed

  @override
  Future<CloudUserInfo?> getUserInfo() async => null;

  @override
  Future<StorageQuota?> getStorageQuota() async => null;

  @override
  Future<String> uploadBackup({
    required String fileName,
    required Uint8List data,
    void Function(int uploaded, int total)? onProgress,
  }) async {
    // Save to local backup directory
    final file = await classifiedTransportStep(
      _fileService.saveBackupFile(data, fileName),
      within: backupBlockStallTimeout(data.length, _stallTimeout),
      outcome: BackupErrorType.cloudUploadOutcomeUnknown,
    );
    onProgress?.call(data.length, data.length);
    return file.path;
  }

  @override
  Future<List<CloudBackupInfo>> listBackups({
    BackupCancellationToken? cancellationToken,
  }) async {
    _checkListCancellation(cancellationToken);
    final operation = _listBackups(cancellationToken);
    // Race inside the deadline: disposing the owner settles Future.timeout
    // and releases its timer. Native reads remain observed, never detached.
    return _step(
      cancellationToken == null
          ? operation
          : Future.any([
              operation,
              cancellationToken.whenCancellationRequested
                  .then<List<CloudBackupInfo>>(
                    (_) => throw const BackupException(
                      'Backup list cancelled',
                      BackupErrorType.cancelled,
                    ),
                  ),
            ]),
      BackupErrorType.remoteListOutcomeUnknown,
    );
  }

  void _checkListCancellation(BackupCancellationToken? token) {
    if (token?.isCancellationRequested ?? false) {
      throw const BackupException(
        'Backup list cancelled',
        BackupErrorType.cancelled,
      );
    }
  }

  Future<List<CloudBackupInfo>> _listBackups(
    BackupCancellationToken? cancellationToken,
  ) async {
    // Read custom backup path from SharedPreferences
    final prefs = await _listPreferencesLoader();
    _checkListCancellation(cancellationToken);
    final customPath = prefs.getString(
      localDataPreferenceKey(_identity, 'custom_backup_path'),
    );

    final localBackups = await _fileService.listLocalBackups(
      customPath: customPath,
      cancellationToken: cancellationToken,
    );
    _checkListCancellation(cancellationToken);
    return localBackups
        .map(
          (b) => CloudBackupInfo(
            id: b.filePath,
            fileName: b.fileName,
            createdAt: b.createdAt,
            fileSize: b.fileSize,
          ),
        )
        .toList();
  }

  @override
  Future<Uint8List> downloadBackup({
    required String fileId,
    void Function(int downloaded, int total)? onProgress,
  }) async {
    final data = await _step(
      _fileService.loadBackupFile(fileId),
      BackupErrorType.cloudDownloadOutcomeUnknown,
    );
    onProgress?.call(data.length, data.length);
    return data;
  }

  @override
  Future<Stream<List<int>>> downloadBackupStream({
    required String fileId,
    void Function(int downloaded, int total)? onProgress,
  }) async {
    final file = File(fileId);
    final size = await file.length();
    Stream<List<int>> body() async* {
      var received = 0;
      await for (final chunk in file.openRead()) {
        received += chunk.length;
        onProgress?.call(received, size);
        yield chunk;
      }
    }

    return body();
  }

  @override
  Future<void> deleteBackup(String fileId) async {
    await _step(
      _fileService.deleteLocalBackup(fileId),
      BackupErrorType.remoteDeleteOutcomeUnknown,
    );
  }

  /// Share a backup file using the system share dialog
  Future<void> shareBackup({
    required Uint8List data,
    required String fileName,
  }) async {
    // Save to temp directory first
    final backupDir = await _fileService.getBackupDirectory();
    final tempFile = File(p.join(backupDir.path, fileName));
    await tempFile.writeAsBytes(data);

    try {
      await _duringPlatformPicker(
        () => SharePlus.instance.share(
          ShareParams(
            files: [XFile(tempFile.path)],
            subject: 'UnboundChat Backup',
            text: 'UnboundChat backup file',
          ),
        ),
      );
    } finally {
      // Clean up temp file after a delay to allow sharing to complete
      Future.delayed(const Duration(minutes: 1), () async {
        try {
          if (await tempFile.exists()) {
            await tempFile.delete();
          }
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.backupLocalCleanupDegraded,
            error: error,
            stackTrace: stackTrace,
          );
          // Best-effort temp-file cleanup.
        }
      });
    }
  }

  /// Share an existing backup file by its path
  Future<void> shareBackupFile(String filePath) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw const BackupException(
        'Backup file not found',
        BackupErrorType.fileAccessDenied,
      );
    }

    await _duringPlatformPicker(
      () => SharePlus.instance.share(
        ShareParams(
          files: [XFile(filePath)],
          subject: 'UnboundChat Backup',
          text: 'UnboundChat backup file',
        ),
      ),
    );
  }

  /// Import a backup file using the file picker
  ///
  /// Returns the header and readable path, or null if cancelled.
  Future<ImportedBackupFile?> importBackupFile() async {
    try {
      for (final path in _ownedImports.keys.toList()) {
        await releaseImportedBackup(path);
      }
      final result = await _duringPlatformPicker(
        () => FilePicker.pickFiles(
          type: FileType.any,
          allowMultiple: false,
          withData: false,
          withReadStream: true,
        ),
      );

      if (result == null || result.files.isEmpty) {
        return null; // User cancelled
      }

      final file = result.files.first;
      final fileName = file.name;
      _validateSelectedBackupMetadata(fileName, file.size);

      var importedPath = file.path;
      Directory? staging;
      try {
        if (importedPath == null) {
          final stream =
              file.readStream ??
              (file.bytes == null
                  ? null
                  : Stream<List<int>>.value(file.bytes!));
          if (stream == null) {
            throw const BackupException(
              'Failed to read backup file',
              BackupErrorType.fileAccessDenied,
            );
          }
          final temporary = await getTemporaryDirectory();
          var parent = await temporary.resolveSymbolicLinks();
          for (final segment in [
            'unboundchat_backup',
            _identity.isGuest ? 'guest' : _identity.namespace!,
          ]) {
            parent = p.join(parent, segment);
            if (await FileSystemEntity.type(parent, followLinks: false) ==
                FileSystemEntityType.link) {
              throw const BackupException(
                'Backup file path contains a link',
                BackupErrorType.fileAccessDenied,
              );
            }
          }
          final partition = await Directory(parent).create(recursive: true);
          staging = await partition.createTemp('import-');
          final target = File(p.join(staging.path, 'picked.unboundbackup'));
          await BackupBlob.writeStream(
            stream,
            target,
            expectedBytes: file.size,
          );
          importedPath = target.path;
        }
        final input = await File(importedPath).open();
        late Uint8List data;
        try {
          if (await input.length() != file.size) {
            throw const BackupException(
              'Backup envelope size did not match its metadata',
              BackupErrorType.corruptedBackup,
            );
          }
          data = await input.read(BackupFileHeader.headerSize);
        } finally {
          await input.close();
        }
        if (!BackupFileHeader.isValidBackupFile(data)) {
          throw const BackupException(
            'Invalid backup file format',
            BackupErrorType.corruptedBackup,
          );
        }
        if (staging != null) {
          _ownedImports[importedPath] = staging;
          staging = null;
        }

        return ImportedBackupFile(
          fileName: fileName,
          data: data,
          filePath: importedPath,
        );
      } finally {
        if (staging != null) await staging.delete(recursive: true);
      }
    } catch (e) {
      if (e is BackupException) rethrow;
      throw BackupException(
        'Failed to import backup file: $e',
        BackupErrorType.fileAccessDenied,
        e,
      );
    }
  }

  static void _validateSelectedBackupMetadata(
    String fileName,
    int declaredSize,
  ) {
    if (!fileName.endsWith(BackupFileService.backupExtension)) {
      throw const BackupException(
        'Invalid file type. Please select a .unboundbackup file.',
        BackupErrorType.corruptedBackup,
      );
    }
    if (declaredSize < 0) {
      throw const BackupException(
        'Invalid backup envelope size',
        BackupErrorType.corruptedBackup,
      );
    }
    if (declaredSize > BackupFileService.maximumDiskBackupSizeBytes) {
      throw const BackupException(
        'Backup envelope exceeds the supported size limit',
        BackupErrorType.sizeLimitExceeded,
      );
    }
  }

  /// Transfers staging cleanup from one-shot restore/picker calls to a caller.
  void claimImportedBackup(String path) {
    if (_ownedImports.containsKey(path)) _claimedImports.add(path);
  }

  /// Releases only picker files owned by this provider, never a user's source.
  Future<void> releaseImportedBackup(
    String path, {
    bool releaseClaim = false,
  }) async {
    if (_claimedImports.contains(path) && !releaseClaim) return;
    final directory = _ownedImports[path];
    if (directory == null) return;
    if (await directory.exists()) await directory.delete(recursive: true);
    _ownedImports.remove(path);
    _claimedImports.remove(path);
  }

  /// Save backup to a user-selected location
  Future<String?> saveBackupToSelectedLocation({
    required Uint8List data,
    required String suggestedFileName,
  }) async {
    try {
      final result = await _duringPlatformPicker(
        () => FilePicker.saveFile(
          dialogTitle: 'Save Backup',
          fileName: suggestedFileName,
          type: FileType.any,
          bytes: data,
        ),
      );

      return result;
    } catch (e) {
      throw BackupException(
        'Failed to save backup file: $e',
        BackupErrorType.fileAccessDenied,
        e,
      );
    }
  }

  /// File-only picker grants cannot create or inspect sibling paths.
  Future<String?> saveBackupFileToSelectedLocation({
    required File source,
    required String suggestedFileName,
  }) async {
    File? partial;
    try {
      final path = await _duringPlatformPicker(
        () => FilePicker.saveFile(
          dialogTitle: 'Save Backup',
          fileName: suggestedFileName,
          type: FileType.any,
          bytes: null,
        ),
      );
      if (path == null) return null;
      if (!_pickerGrantsExactPath) {
        await BackupPartialFiles.cleanupLocal(File(path).parent);
      }
      if (p.equals(source.absolute.path, File(path).absolute.path)) return path;
      final expected = await BackupBlob.inspect(source);
      // Recent partials may belong to another device. Each save takes a fresh
      // name and only old, exactly named siblings are eligible for sweeping.
      final candidate = _pickerGrantsExactPath
          ? File(path)
          : File(BackupPartialFiles.nameFor(path));
      if (!_pickerGrantsExactPath) await candidate.create(exclusive: true);
      partial = candidate;
      final copy = await BackupBlob.capture(
        source,
        candidate,
        prepareParent: !_pickerGrantsExactPath,
      );
      if (copy.length != expected.length || copy.digest != expected.digest) {
        throw const BackupException(
          'Backup source copy failed verification',
          BackupErrorType.checksumMismatch,
        );
      }
      if (!_pickerGrantsExactPath) await candidate.rename(path);
      partial = null;
      return path;
    } catch (error) {
      throw BackupException(
        'Backup copy could not be saved',
        BackupStorageCapacity.errorType(
          error,
          BackupErrorType.fileAccessDenied,
        ),
        error,
      );
    } finally {
      try {
        if (partial != null && await partial.exists()) await partial.delete();
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.backupLocalCleanupDegraded,
          fields: {'reason': LogValue.token('save_partial')},
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
  }

  /// Clean up old backups, keeping only the specified count
  Future<void> cleanupOldBackups(int keepCount) async {
    await _step(
      _fileService.cleanupOldBackups(keepCount),
      BackupErrorType.remoteDeleteOutcomeUnknown,
    );
  }
}

/// Imported backup file information
class ImportedBackupFile {
  final String fileName;

  /// Header bytes for format inspection; payloads are read from [filePath].
  final Uint8List data;
  final String? filePath;

  const ImportedBackupFile({
    required this.fileName,
    required this.data,
    this.filePath,
  });
}
