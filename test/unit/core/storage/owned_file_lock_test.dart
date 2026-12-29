// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:test/test.dart';
import 'package:unboundchat/core/storage/owned_file_lock.dart';
import 'package:unboundchat/core/errors/exceptions.dart';

Future<bool> _otherIsolate(String path) async {
  return Isolate.run(() async {
    final owner = await OwnedFileLock.tryAcquire(File(path));
    if (owner == null) return false;
    await owner.close();
    return true;
  });
}

void main() {
  late Directory root;
  late File file;

  setUp(() async {
    OwnedFileLock.reattachEngine();
    root = await Directory.systemTemp.createTemp('owned-file-lock-');
    file = File('${root.path}/synthetic.lock');
  });
  tearDown(() async {
    OwnedFileLock.reattachEngine();
    await root.delete(recursive: true);
  });

  Future<ProcessResult> child(String command) => Process.run('dart', [
    'test/fixtures/owned_file_lock_child.dart',
    command,
    file.path,
  ]);

  test(
    'independent same-process descriptions exclude concurrent isolates',
    () async {
      final owner = (await OwnedFileLock.tryAcquire(file))!;
      addTearDown(owner.close);
      expect(await _otherIsolate(file.path), isFalse);
      expect(await OwnedFileLock.tryAcquire(file), isNull);
      await owner.close();
      expect(await _otherIsolate(file.path), isTrue);
    },
  );

  test('unrelated descriptor close preserves owned exclusion', () async {
    final owner = (await OwnedFileLock.tryAcquire(file))!;
    addTearDown(owner.close);
    final unrelated = await file.open(mode: FileMode.append);
    await unrelated.close();
    expect((await child('probe')).exitCode, 73);
    expect(await _otherIsolate(file.path), isFalse);
    await owner.close();
    expect((await child('probe')).exitCode, 0);
  });

  test('different resource or account paths admit independently', () async {
    final owner = (await OwnedFileLock.tryAcquire(file))!;
    addTearDown(owner.close);
    final other = await OwnedFileLock.tryAcquire(
      File('${root.path}/other.lock'),
    );
    expect(other, isNotNull);
    await other!.close();
    expect(await _otherIsolate(file.path), isFalse);
  });

  test('stable inode survives protected account root replacement', () async {
    final account = Directory('${root.path}/account');
    await account.create();
    final owner = (await OwnedFileLock.tryAcquire(file))!;
    addTearDown(owner.close);
    await account.delete(recursive: true);
    await account.create();
    expect(await _otherIsolate(file.path), isFalse);
    expect(await file.exists(), isTrue);
    await owner.close();
    expect(await _otherIsolate(file.path), isTrue);
  });

  test('actual owner process death permits a successor', () async {
    final process = await Process.start('dart', [
      'test/fixtures/owned_file_lock_child.dart',
      'hold',
      file.path,
    ]);
    final errors = process.stderr.drain<void>();
    addTearDown(() async {
      process.kill(
        Platform.isWindows ? ProcessSignal.sigterm : ProcessSignal.sigkill,
      );
      await process.exitCode;
      await errors;
    });
    expect(
      await process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first,
      'owned',
    );
    expect(await OwnedFileLock.tryAcquire(file), isNull);
    process.kill(
      Platform.isWindows ? ProcessSignal.sigterm : ProcessSignal.sigkill,
    );
    await process.exitCode;
    final next = await OwnedFileLock.tryAcquire(file);
    expect(next, isNotNull);
    await next!.close();
  });

  test(
    'fresh close-on-detach acquisition is refused while engine stays detached',
    () async {
      OwnedFileLock.detachEngine();
      await expectLater(
        OwnedFileLock.tryAcquire(file, canCloseOnDetach: () => true),
        throwsA(isA<OwnedFileLockCancelled>()),
      );
      expect(await file.exists(), isFalse);
    },
  );

  test('busy error carries a source-literal diagnostic code', () {
    final error = OwnedFileLockBusy();
    expect(error, isA<LoggableError>());
    expect(error.errorCode, 'media_owner_busy');
  });

  test(
    'reattach admits fresh attempts but never revives an interrupted attempt',
    () async {
      await file.create();
      var checks = 0;
      await expectLater(
        OwnedFileLock.tryAcquire(
          file,
          canCloseOnDetach: () => true,
          isCurrent: () {
            if (++checks == 4) {
              OwnedFileLock.detachEngine();
              OwnedFileLock.reattachEngine();
            }
            return true;
          },
        ),
        throwsA(isA<OwnedFileLockCancelled>()),
      );
      final next = await OwnedFileLock.tryAcquire(
        file,
        canCloseOnDetach: () => true,
      );
      expect(next, isNotNull);
      await next!.close();
    },
  );

  test('pre-cancelled admission creates no inode', () async {
    await expectLater(
      OwnedFileLock.tryAcquire(file, isCurrent: () => false),
      throwsA(isA<OwnedFileLockCancelled>()),
    );
    expect(await file.exists(), isFalse);
  });

  test(
    'lost freshness at publication closes the newly acquired handle',
    () async {
      await file.create();
      var checks = 0;
      await expectLater(
        OwnedFileLock.tryAcquire(file, isCurrent: () => ++checks < 4),
        throwsA(isA<OwnedFileLockCancelled>()),
      );
      expect(checks, 4);
      expect((await child('probe')).exitCode, 0);
    },
  );

  test(
    'nonregular and linked lock paths are errors rather than contention',
    () async {
      await Directory(file.path).create();
      await expectLater(
        OwnedFileLock.tryAcquire(file),
        throwsA(isA<FileSystemException>()),
      );
      await Directory(file.path).delete();
      if (!Platform.isWindows) {
        final target = File('${root.path}/target');
        await target.create();
        await Link(file.path).create(target.path);
        await expectLater(
          OwnedFileLock.tryAcquire(file),
          throwsA(isA<FileSystemException>()),
        );
      }
    },
  );

  test(
    'detached engine isolate exits without explicit close; next isolate acquires',
    () async {
      if (Platform.isWindows) return;
      final path = file.path;
      final result = await Isolate.run(() async {
        final owner = (await OwnedFileLock.tryAcquire(
          File(path),
          canCloseOnDetach: () => true,
        ))!;
        final contended = await OwnedFileLock.tryAcquire(File(path));
        final failures = OwnedFileLock.detachEngine();
        return (contended == null, failures.isEmpty, owner.isClosed);
        // No explicit close: this isolate now dies while the process lives.
      });
      expect(result, (true, true, true));
      expect(await _otherIsolate(path), isTrue);
    },
  );

  test('detach retains busy native work until its actual idle proof', () async {
    if (Platform.isWindows) return;
    var busy = true;
    final owner = (await OwnedFileLock.tryAcquire(
      file,
      canCloseOnDetach: () => !busy,
    ))!;
    addTearDown(owner.close);
    expect(OwnedFileLock.detachEngine(), isEmpty);
    expect(owner.isClosed, isFalse);
    expect(OwnedFileLock.hasOpenEngineLocks, isTrue);
    expect(await _otherIsolate(file.path), isFalse);
    expect((await child('probe')).exitCode, 73);
    busy = false;
    owner.closeDetachedIfIdle();
    expect(owner.isClosed, isTrue);
    expect(OwnedFileLock.hasOpenEngineLocks, isFalse);
    expect(await _otherIsolate(file.path), isTrue);
  });

  test('only engine-scoped owners count as open engine locks', () async {
    final plain = (await OwnedFileLock.tryAcquire(file))!;
    expect(OwnedFileLock.hasOpenEngineLocks, isFalse);
    await plain.close();
    final engine = (await OwnedFileLock.tryAcquire(
      file,
      canCloseOnDetach: () => true,
    ))!;
    expect(OwnedFileLock.hasOpenEngineLocks, isTrue);
    await engine.close();
    expect(OwnedFileLock.hasOpenEngineLocks, isFalse);
  });

  test(
    'detach during acquisition refuses publication and joins close',
    () async {
      await file.create();
      var checks = 0;
      await expectLater(
        OwnedFileLock.tryAcquire(
          file,
          canCloseOnDetach: () => true,
          isCurrent: () {
            if (++checks == 4) OwnedFileLock.detachEngine();
            return true;
          },
        ),
        throwsA(isA<OwnedFileLockCancelled>()),
      );
      expect(await _otherIsolate(file.path), isTrue);
    },
  );

  // Shared consumers rely on this default: release on the calling isolate,
  // complete before close() returns.
  test('Unix close releases the lock before its future is awaited', () async {
    if (Platform.isWindows) return;
    var callerIsolateCloses = 0;
    OwnedFileLock.onCallerIsolateCloseForTesting = () => callerIsolateCloses++;
    addTearDown(() => OwnedFileLock.onCallerIsolateCloseForTesting = null);
    final owner = (await OwnedFileLock.tryAcquire(file))!;
    addTearDown(owner.close);
    final closing = owner.close();
    expect(owner.isClosed, isTrue);
    expect(callerIsolateCloses, 1);
    await closing;
    expect(await _otherIsolate(file.path), isTrue);
  });

  test(
    'off-isolate Unix close settles on a worker, never the caller',
    () async {
      if (Platform.isWindows) return;
      var callerIsolateCloses = 0;
      OwnedFileLock.onCallerIsolateCloseForTesting = () =>
          callerIsolateCloses++;
      addTearDown(() => OwnedFileLock.onCallerIsolateCloseForTesting = null);
      final owner = (await OwnedFileLock.tryAcquire(file))!;

      final closing = owner.close(offIsolate: true);

      expect(owner.isClosed, isFalse);
      expect(owner.admissionClosed, isTrue);
      expect(identical(owner.close(), closing), isTrue);
      await closing;
      expect(owner.isClosed, isTrue);
      expect(callerIsolateCloses, 0);
      expect(await _otherIsolate(file.path), isTrue);
    },
  );

  test('detach leaves an in-flight off-isolate close to its worker', () async {
    if (Platform.isWindows) return;
    var callerIsolateCloses = 0;
    OwnedFileLock.onCallerIsolateCloseForTesting = () => callerIsolateCloses++;
    addTearDown(() => OwnedFileLock.onCallerIsolateCloseForTesting = null);
    final owner = (await OwnedFileLock.tryAcquire(
      file,
      canCloseOnDetach: () => true,
    ))!;

    final closing = owner.close(offIsolate: true);

    expect(OwnedFileLock.detachEngine(), isEmpty);
    expect(OwnedFileLock.hasOpenEngineLocks, isTrue);
    await closing;
    expect(callerIsolateCloses, 0);
    expect(OwnedFileLock.hasOpenEngineLocks, isFalse);
    expect(await _otherIsolate(file.path), isTrue);
  });

  test('concurrent close callers share actual settlement', () async {
    final owner = (await OwnedFileLock.tryAcquire(file))!;
    final first = owner.close();
    final second = owner.close();
    expect(identical(first, second), isTrue);
    await first;
    expect(owner.isClosed, isTrue);
    expect(await _otherIsolate(file.path), isTrue);
  });
}
