// SPDX-License-Identifier: MIT
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Makes a directory-entry change durable before the next recovery step.
/// Windows publishes renames with MOVEFILE_WRITE_THROUGH instead.
void syncSetAsideDirectory(Directory directory) {
  if (Platform.isWindows) return;
  final library = DynamicLibrary.process();
  final open = library
      .lookupFunction<
        Int Function(Pointer<Utf8>, Int),
        int Function(Pointer<Utf8>, int)
      >('open');
  final sync = library.lookupFunction<Int Function(Int), int Function(int)>(
    'fsync',
  );
  final close = library.lookupFunction<Int Function(Int), int Function(int)>(
    'close',
  );
  final path = directory.path.toNativeUtf8();
  try {
    final fd = open(path, 0);
    if (fd < 0) {
      throw const FileSystemException('Set-aside directory open failed');
    }
    try {
      if (sync(fd) != 0) {
        throw const FileSystemException('Set-aside directory sync failed');
      }
    } finally {
      if (close(fd) != 0) {
        throw const FileSystemException('Set-aside directory close failed');
      }
    }
  } finally {
    calloc.free(path);
  }
}

/// A rename only; no cross-volume copy fallback or destination replacement.
Future<void> renameSetAsideFile(
  File source,
  File destination, {
  void Function()? checkAuthority,
}) async {
  if (await destination.exists()) {
    throw StateError('Set-aside destination already exists');
  }
  checkAuthority?.call();
  if (!Platform.isWindows) {
    await source.rename(destination.path);
    return;
  }
  final move = DynamicLibrary.open('kernel32.dll')
      .lookupFunction<
        Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32),
        int Function(Pointer<Utf16>, Pointer<Utf16>, int)
      >('MoveFileExW');
  final from = source.path.toNativeUtf16();
  final to = destination.path.toNativeUtf16();
  try {
    // No COPY_ALLOWED or REPLACE_EXISTING: preserve every old generation.
    if (move(from, to, 0x8) == 0) {
      throw const FileSystemException('Set-aside durable rename failed');
    }
  } finally {
    calloc.free(from);
    calloc.free(to);
  }
}
