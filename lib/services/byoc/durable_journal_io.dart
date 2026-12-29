// SPDX-License-Identifier: MIT
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import '../../core/local_data/set_aside_file_io.dart';

/// Publishes an already flushed sibling file before a checkpoint is acknowledged.
/// Failures propagate to FileProvisioningStore, which logs and refuses the save.
class DurableJournalIo {
  const DurableJournalIo();

  Future<void> publish(File source, File destination) async {
    if (Platform.isWindows) {
      _renameWindows(source, destination);
    } else {
      await source.rename(destination.path);
    }
    await syncParent(destination.parent);
  }

  /// Windows commits the directory entry through its write-through rename.
  Future<void> syncParent(Directory parent) async {
    syncSetAsideDirectory(parent);
  }

  void _renameWindows(File source, File destination) {
    final move = DynamicLibrary.open('kernel32.dll')
        .lookupFunction<
          Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32),
          int Function(Pointer<Utf16>, Pointer<Utf16>, int)
        >('MoveFileExW');
    final from = source.path.toNativeUtf16();
    final to = destination.path.toNativeUtf16();
    try {
      // REPLACE_EXISTING | WRITE_THROUGH, with no cross-volume copy fallback.
      if (move(from, to, 0x1 | 0x8) == 0) {
        throw const FileSystemException('Journal durable rename failed');
      }
    } finally {
      calloc.free(from);
      calloc.free(to);
    }
  }
}
