// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:unboundchat/core/storage/owned_file_lock.dart';

/// Acquires [file] once for a probe fixture. A failure prints its
/// source-literal message and OS errno on stderr, never the path, then
/// propagates, so the fixture still exits 255. Nothing reads errno before the
/// acquisition: a cold first reading in a fresh process stays cold.
Future<OwnedFileLock?> acquireOrExplain(File file) async {
  try {
    return await OwnedFileLock.tryAcquire(file);
  } on FileSystemException catch (error) {
    stderr.writeln(
      'lock_probe_failed message=${error.message} '
      'errno=${error.osError?.errorCode ?? 'none'}',
    );
    await stderr.flush();
    rethrow;
  }
}
