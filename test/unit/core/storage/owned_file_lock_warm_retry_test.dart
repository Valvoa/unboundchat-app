// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:test/test.dart';
import 'package:unboundchat/core/storage/owned_file_lock.dart';

// EIO: an arbitrary non-busy errno standing in for an overwritten reading.
const _misread = 5;
final _busy = Platform.isLinux ? 11 : 35;

void main() {
  late Directory root;
  late File file;
  late List<OwnedFileLockErrnoReadings> reported;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('owned-file-lock-retry-');
    file = File('${root.path}/synthetic.lock');
    reported = [];
    OwnedFileLock.errnoReadingsReporter = reported.add;
  });
  tearDown(() async {
    OwnedFileLock.errnoReadingForTesting = null;
    OwnedFileLock.flockResultForTesting = null;
    OwnedFileLock.errnoReadingsReporter = null;
    await root.delete(recursive: true);
  });

  group('warm retry invariant', skip: Platform.isWindows, () {
    test('error then busy: busy, with content-free readings', () async {
      final holder = (await OwnedFileLock.tryAcquire(file))!;
      addTearDown(holder.close);
      OwnedFileLock.errnoReadingForTesting = (attempt, reading) =>
          attempt == 0 ? _misread : reading;

      expect(await OwnedFileLock.tryAcquire(file), isNull);
      final readings = reported.single;
      expect(readings.firstErrno, _misread);
      expect(readings.secondErrno, _busy);
      expect(
        readings.platform,
        Platform.isLinux
            ? OwnedFileLockPlatform.linux
            : OwnedFileLockPlatform.macos,
      );
      // `dart test` and `flutter test` run JIT.
      expect(readings.runtime, OwnedFileLockRuntime.jit);
    });

    test('error then acquired: owned only through flock() == 0', () async {
      // The first flock really succeeds; the seam reports it as failed with a
      // non-busy reading. The warm retry on the same descriptor acquires.
      OwnedFileLock.flockResultForTesting = (attempt, result) =>
          attempt == 0 ? -1 : result;
      OwnedFileLock.errnoReadingForTesting = (attempt, reading) =>
          attempt == 0 ? _misread : reading;

      final owner = await OwnedFileLock.tryAcquire(file);
      expect(owner, isNotNull);
      addTearDown(owner!.close);
      expect(reported.single.firstErrno, _misread);
      expect(reported.single.secondErrno, 0, reason: '0 = retry acquired');

      OwnedFileLock.flockResultForTesting = null;
      OwnedFileLock.errnoReadingForTesting = null;
      expect(
        await OwnedFileLock.tryAcquire(file),
        isNull,
        reason: 'the retried descriptor really holds the lock',
      );
      await owner.close();
      final successor = await OwnedFileLock.tryAcquire(file);
      expect(successor, isNotNull);
      await successor!.close();
    });

    test('busy stays busy: a busy reading is never retried', () async {
      final holder = (await OwnedFileLock.tryAcquire(file))!;
      addTearDown(holder.close);
      // Were a busy reading retried, this seam would turn it into "acquired".
      OwnedFileLock.flockResultForTesting = (attempt, result) =>
          attempt == 1 ? 0 : result;

      expect(await OwnedFileLock.tryAcquire(file), isNull);
      expect(reported, isEmpty);
    });

    test('two agreeing non-busy readings: error, and no event', () async {
      final holder = (await OwnedFileLock.tryAcquire(file))!;
      addTearDown(holder.close);
      OwnedFileLock.errnoReadingForTesting = (_, _) => _misread;

      await expectLater(
        OwnedFileLock.tryAcquire(file),
        throwsA(
          isA<FileSystemException>()
              .having(
                (e) => e.message,
                'message',
                'Ownership lock acquire failed',
              )
              .having((e) => e.osError?.errorCode, 'errno', _misread)
              .having((e) => e.path, 'path', isNull),
        ),
      );
      expect(reported, isEmpty);
    });

    test('a plain busy lock reports busy with no event', () async {
      final holder = (await OwnedFileLock.tryAcquire(file))!;
      addTearDown(holder.close);

      expect(await OwnedFileLock.tryAcquire(file), isNull);
      expect(reported, isEmpty);
    });

    test('an unset reporter leaves the outcome unchanged', () async {
      OwnedFileLock.errnoReadingsReporter = null;
      final holder = (await OwnedFileLock.tryAcquire(file))!;
      addTearDown(holder.close);
      OwnedFileLock.errnoReadingForTesting = (attempt, reading) =>
          attempt == 0 ? _misread : reading;

      expect(await OwnedFileLock.tryAcquire(file), isNull);
    });
  });
}
