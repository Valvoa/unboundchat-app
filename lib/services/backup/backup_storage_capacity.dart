// SPDX-License-Identifier: MIT
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart' show GetDiskFreeSpaceEx;

import 'backup_models.dart';

/// Leaves room for live database writes; this is a preflight, not a reservation.
final class BackupStorageCapacity {
  static const reserveBytes = 128 * 1024 * 1024;

  static Future<void> require(
    Directory directory,
    int additionalBytes, {
    Future<int?> Function(Directory)? availableBytes,
  }) async {
    await directory.create(recursive: true);
    final free = await (availableBytes ?? readAvailableBytes)(directory);
    if (additionalBytes < 0 ||
        free != null && free < additionalBytes + reserveBytes) {
      throw const BackupException(
        'Not enough free storage for backup staging and live database writes',
        BackupErrorType.insufficientStorage,
      );
    }
  }

  /// Unknown capacity skips admission checks. POSIX struct layouts vary by ABI;
  /// the app has no portable native probe, including iOS purgeable capacity.
  static Future<int?> readAvailableBytes(Directory directory) async {
    if (!Platform.isWindows) return null;
    final nativePath = directory.absolute.path.toNativeUtf16();
    final available = calloc<Uint64>();
    try {
      if (GetDiskFreeSpaceEx(nativePath, available, nullptr, nullptr) == 0) {
        return null;
      }
      return available.value;
    } finally {
      calloc.free(available);
      calloc.free(nativePath);
    }
  }

  static bool isOutOfSpace(Object? error) {
    if (error is BackupException) {
      return error.type == BackupErrorType.insufficientStorage ||
          isOutOfSpace(error.originalError);
    }
    if (error is! FileSystemException) return false;
    final code = error.osError?.errorCode;
    // ENOSPC (POSIX), ERROR_HANDLE_DISK_FULL / ERROR_DISK_FULL (Windows).
    return code == 28 || Platform.isWindows && (code == 39 || code == 112);
  }

  static BackupErrorType errorType(Object error, BackupErrorType fallback) =>
      isOutOfSpace(error) ? BackupErrorType.insufficientStorage : fallback;
}
