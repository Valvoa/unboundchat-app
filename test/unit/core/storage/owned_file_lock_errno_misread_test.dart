// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:test/test.dart';
import 'package:unboundchat/core/storage/owned_file_lock.dart';

// EIO: an arbitrary non-busy errno standing in for an overwritten reading.
const _misread = 5;

void main() {
  late Directory root;
  late File file;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('owned-file-lock-misread-');
    file = File('${root.path}/synthetic.lock');
  });
  tearDown(() async {
    OwnedFileLock.errnoReadingForTesting = null;
    OwnedFileLock.errnoReadingsReporter = null;
    await root.delete(recursive: true);
  });

  test('a misread first errno on a really busy lock still reports busy, and '
      'reports the two differing readings exactly once', () async {
    final holder = (await OwnedFileLock.tryAcquire(file))!;
    addTearDown(holder.close);
    final reported = <OwnedFileLockErrnoReadings>[];
    OwnedFileLock.errnoReadingsReporter = reported.add;
    OwnedFileLock.errnoReadingForTesting = (attempt, reading) =>
        attempt == 0 ? _misread : reading;

    expect(await OwnedFileLock.tryAcquire(file), isNull);
    expect(reported, hasLength(1));
    expect(reported.single.firstErrno, _misread);
    expect(reported.single.secondErrno, Platform.isLinux ? 11 : 35);
  }, skip: Platform.isWindows ? 'Unix flock backend only' : false);
}
