// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

import 'backup_models.dart';
import 'backup_storage_capacity.dart';

/// Counts live chunk capacity, including crypto input and output overlap.
/// Disk bytes and file metadata are not payload buffers.
final class BackupBuffers {
  static const chunkBytes = 64 * 1024;
  @visibleForTesting
  static int bufferedBytes = 0;
  @visibleForTesting
  static int peakBufferedBytes = 0;

  static void acquire(int bytes) {
    bufferedBytes += bytes;
    if (bufferedBytes > peakBufferedBytes) peakBufferedBytes = bufferedBytes;
  }

  @visibleForTesting
  static int? lastCryptoWorkerIsolate;

  static int get workerPeakBytes => peakBufferedBytes;

  static void recordWorker(int peak, int isolate) {
    lastCryptoWorkerIsolate = isolate;
    final combined = bufferedBytes + peak;
    if (combined > peakBufferedBytes) peakBufferedBytes = combined;
  }

  static void release(int bytes) => bufferedBytes -= bytes;

  @visibleForTesting
  static void reset() {
    if (bufferedBytes != 0) throw StateError('Backup buffers are still owned');
    peakBufferedBytes = 0;
  }

  static Stream<List<int>> track(Stream<List<int>> source) async* {
    await for (final bytes in source) {
      acquire(bytes.length);
      try {
        yield bytes;
      } finally {
        release(bytes.length);
      }
    }
  }
}

/// Identifies cleanup debt without exposing file paths or content.
enum BackupCleanupReason { publicationStage, decodedPayload, cloudDownload }

/// Immutable promise for a file owned by an operation's temporary directory.
/// Payloads stay on disk from snapshot capture through journaled installation.
final class BackupBlob {
  const BackupBlob(this.file, this.length, this.digest);

  /// Cleanup after settlement must preserve the confirmed operation result.
  static Future<void> cleanupDirectory(
    Directory directory, {
    required BackupCleanupReason reason,
    Future<void> Function(Directory)? delete,
  }) async {
    try {
      if (await directory.exists()) {
        if (delete != null) {
          await delete(directory);
        } else {
          await directory.delete(recursive: true);
        }
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupLocalCleanupDegraded,
        fields: {'reason': LogValue.token(reason.name)},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  static const maximumMetadataBytes = 8 * 1024 * 1024;

  final File file;
  final int length;
  final String digest;
  bool get isEmpty => length == 0;

  static Future<BackupBlob> inspect(File file, {void Function()? check}) async {
    Stream<List<int>> checked() async* {
      await for (final chunk in file.openRead()) {
        check?.call();
        yield chunk;
      }
    }

    return BackupBlob(
      file,
      await file.length(),
      (await sha256.bind(BackupBuffers.track(checked())).first).toString(),
    );
  }

  /// Copies one source, checking its complete length before returning ownership.
  static Future<BackupBlob> capture(
    File source,
    File target, {
    void Function()? check,
    int maximumBytes = 0xfffffffe,
    bool removePartial = true,
    bool prepareParent = true,
  }) async {
    final size = await source.length();
    if (size > maximumBytes) {
      throw BackupException(
        'Backup contents exceed the supported size limit of '
        '$maximumBytes bytes',
        BackupErrorType.sizeLimitExceeded,
      );
    }
    if (prepareParent) {
      await BackupStorageCapacity.require(target.parent, size);
    }
    await writeStream(
      source.openRead(),
      target,
      expectedBytes: size,
      maximumBytes: maximumBytes,
      check: check,
      removePartial: removePartial,
      prepareParent: prepareParent,
    );
    return inspect(target, check: check);
  }

  /// Joins writes and close before removing a failed stage.
  static Future<void> writeStream(
    Stream<List<int>> stream,
    File target, {
    int? expectedBytes,
    int maximumBytes = 0xfffffffe,
    void Function()? check,
    bool removePartial = true,
    bool prepareParent = true,
  }) async {
    if (prepareParent) await target.parent.create(recursive: true);
    final output = await target.open(mode: FileMode.write);
    var complete = false;
    var size = 0;
    try {
      await for (final chunk in BackupBuffers.track(stream)) {
        check?.call();
        if (expectedBytes == null && chunk.length > maximumBytes - size) {
          throw BackupException(
            'Backup contents exceed the supported size limit of '
            '$maximumBytes bytes',
            BackupErrorType.sizeLimitExceeded,
          );
        }
        if (chunk.length > maximumBytes - size ||
            expectedBytes != null && chunk.length > expectedBytes - size) {
          throw const BackupException(
            'Backup envelope changed size while it was being read',
            BackupErrorType.corruptedBackup,
          );
        }
        await output.writeFrom(chunk);
        size += chunk.length;
        check?.call();
      }
      if (expectedBytes != null && size != expectedBytes) {
        throw const BackupException(
          'Backup envelope changed size while it was being read',
          BackupErrorType.corruptedBackup,
        );
      }
      await output.flush();
      check?.call();
      complete = true;
    } finally {
      try {
        await output.close();
      } finally {
        if (!complete && removePartial && await target.exists()) {
          await target.delete();
        }
      }
    }
  }

  Future<void> copyTo(File target, {void Function()? check}) async {
    // Restore stages belong to the durable journal. Its cleanup, including
    // cleanup debt after an OS failure, must retain ownership of partial files.
    final copy = await capture(
      file,
      target,
      check: check,
      removePartial: false,
    );
    if (copy.length != length || copy.digest != digest) {
      throw const BackupException(
        'Backup source copy failed verification',
        BackupErrorType.checksumMismatch,
      );
    }
  }

  /// Only small JSON records use an in-memory view.
  Future<T> readMetadata<T>(T Function(Uint8List) decode) async {
    if (length > maximumMetadataBytes) {
      throw const BackupException(
        'Backup metadata exceeds the supported size limit of 8388608 bytes',
        BackupErrorType.corruptedBackup,
      );
    }
    final bytes = await file.readAsBytes();
    BackupBuffers.acquire(bytes.length);
    try {
      return decode(bytes);
    } finally {
      BackupBuffers.release(bytes.length);
    }
  }
}
