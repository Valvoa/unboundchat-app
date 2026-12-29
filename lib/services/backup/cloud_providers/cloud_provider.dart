// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:typed_data';

import '../backup_models.dart';

/// Abstract interface for cloud storage providers
///
/// Implementations should handle authentication, file upload/download,
/// and backup management for their respective cloud services.
abstract class CloudProvider {
  /// Provider type identifier
  CloudProviderType get type;

  /// Human-readable display name
  String get displayName;

  /// Icon asset path or icon data for the provider
  String get iconAsset;

  /// Check if user is currently authenticated with this provider
  Future<bool> isAuthenticated();

  /// Sign in to the provider
  ///
  /// Returns [AuthResult.success] if sign-in was successful,
  /// [AuthResult.cancelled] if user cancelled, or
  /// [AuthResult.error] with error message if failed.
  Future<AuthResult> signIn();

  /// Sign out from the provider
  Future<void> signOut();

  /// Get information about the signed-in user
  ///
  /// Returns null if not authenticated.
  Future<CloudUserInfo?> getUserInfo();

  /// Upload a backup file to the cloud
  ///
  /// [fileName] - The name to use for the backup file
  /// [data] - The backup file data
  /// [onProgress] - Optional callback for upload progress
  ///
  /// Returns the file ID or path in cloud storage.
  Future<String> uploadBackup({
    required String fileName,
    required Uint8List data,
    void Function(int uploaded, int total)? onProgress,
  });

  /// Upload a backup file to the cloud from a stream
  ///
  /// Useful for large files to avoid loading entire file into memory.
  Future<String> uploadBackupStream({
    required String fileName,
    required Stream<List<int>> dataStream,
    required int fileSize,
    void Function(int uploaded, int total)? onProgress,
  });

  /// Upload a backup file from disk.
  ///
  /// Providers may override this when signing or transport constraints require
  /// access to the complete file. The default implementation streams from disk.
  Future<String> uploadBackupFile({
    required String fileName,
    required File file,
    void Function(int uploaded, int total)? onProgress,
  });

  /// List all backups available in cloud storage
  ///
  /// Returns list of backup info sorted by creation date (newest first).
  Future<List<CloudBackupInfo>> listBackups();

  /// Download a backup from cloud storage
  ///
  /// [fileId] - The file ID returned from [uploadBackup] or [listBackups]
  /// [onProgress] - Optional callback for download progress
  ///
  /// Returns the backup file data.
  Future<Uint8List> downloadBackup({
    required String fileId,
    void Function(int downloaded, int total)? onProgress,
  });

  /// Download a backup from cloud storage as a stream
  ///
  /// Useful for large files to avoid loading entire file into memory.
  Future<Stream<List<int>>> downloadBackupStream({
    required String fileId,
    void Function(int downloaded, int total)? onProgress,
  });

  /// Delete a backup from cloud storage
  ///
  /// [fileId] - The file ID to delete
  Future<void> deleteBackup(String fileId);

  /// Get storage quota information
  ///
  /// Returns information about used and total storage space.
  Future<StorageQuota?> getStorageQuota();

  /// Check if the cloud storage has enough space for a backup
  ///
  /// [requiredBytes] - The size of the backup file
  Future<bool> hasEnoughSpace(int requiredBytes) async {
    final quota = await getStorageQuota();
    if (quota == null) return true; // Assume enough space if quota unknown
    return (quota.totalBytes - quota.usedBytes) >= requiredBytes;
  }

  /// Get the backup folder name used in cloud storage
  String get backupFolderName => 'UnboundChat Backups';
}

/// Optional provider capability for aborting an in-flight backup upload.
///
/// [BackupService] still concludes a post-dispatch cancellation as outcome
/// unknown when a provider does not implement this capability.
abstract interface class CancellableBackupUploadProvider {
  Future<String> uploadBackupFileCancellable({
    required String fileName,
    required File file,
    required BackupCancellationToken cancellationToken,
    void Function(int uploaded, int total)? onProgress,
  });
}

/// Base class with common functionality for cloud providers
abstract class BaseCloudProvider implements CloudProvider {
  @override
  String get backupFolderName => 'UnboundChat Backups';

  @override
  Future<bool> hasEnoughSpace(int requiredBytes) async {
    final quota = await getStorageQuota();
    if (quota == null) return true; // Assume enough space if quota unknown
    return (quota.totalBytes - quota.usedBytes) >= requiredBytes;
  }

  @override
  Future<String> uploadBackupStream({
    required String fileName,
    required Stream<List<int>> dataStream,
    required int fileSize,
    void Function(int uploaded, int total)? onProgress,
  }) async {
    // Default implementation: collect stream into memory and use uploadBackup
    final chunks = <int>[];
    int received = 0;

    await for (final chunk in dataStream) {
      chunks.addAll(chunk);
      received += chunk.length;
      onProgress?.call(received, fileSize);
    }

    return uploadBackup(
      fileName: fileName,
      data: Uint8List.fromList(chunks),
      onProgress: onProgress,
    );
  }

  @override
  Future<String> uploadBackupFile({
    required String fileName,
    required File file,
    void Function(int uploaded, int total)? onProgress,
  }) async {
    final fileSize = await file.length();
    return uploadBackupStream(
      fileName: fileName,
      dataStream: file.openRead(),
      fileSize: fileSize,
      onProgress: onProgress,
    );
  }

  @override
  Future<Stream<List<int>>> downloadBackupStream({
    required String fileId,
    void Function(int downloaded, int total)? onProgress,
  }) async {
    // Default implementation: download entire file and stream it
    final data = await downloadBackup(fileId: fileId, onProgress: onProgress);
    return Stream.value(data);
  }
}
