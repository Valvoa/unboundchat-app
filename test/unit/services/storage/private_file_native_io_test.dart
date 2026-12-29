// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/storage/private_file_store.dart';
import 'package:unboundchat/services/storage/private_files/private_file_native_io.dart';
import 'package:unboundchat/services/storage/private_files/private_file_operations.dart';
import '../../../helpers/private_file_probe_reason.dart';

class _HeldNativeCalls extends PrivateFileNativeCalls {
  _HeldNativeCalls(
    super.handle, {
    this.holdFlush = false,
    this.uncertain = false,
  });
  final bool holdFlush;
  final bool uncertain;
  final forwarded = Completer<void>();
  final release = Completer<void>();
  int closes = 0;

  @override
  Future<void> flush() async {
    await super.flush();
    if (holdFlush) {
      forwarded.complete();
      await release.future;
    }
  }

  @override
  Future<void> close() async {
    closes++;
    await super.close();
    if (!holdFlush) {
      forwarded.complete();
      await release.future;
    }
    if (uncertain) {
      throw const FileSystemException('Fixture close receipt lost');
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const guest = LocalDataIdentity.guest();
  late Directory root;
  late PrivateFileOperationOwner owner;
  late LocalDataExportOperationBarrier exports;
  var retainedDebt = false;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('private-native-');
    exports = LocalDataExportOperationBarrier();
    retainedDebt = false;
    owner = await PrivateFileOperationOwner.acquire(
      identity: guest,
      admission: LocalDataWorkAdmissionBarrier(guest),
      exports: exports,
      lockDirectory: root,
    );
  });
  tearDown(() async {
    if (!retainedDebt) {
      await owner.close();
      await root.delete(recursive: true);
    }
    // The uncertainty test intentionally retains the OS owner and temporary
    // root until this test process actually exits. A fake cleanup or retry here
    // would contradict the very contract being qualified. Runner retirement
    // is the release boundary; the fixture contains only fixed non-secret bytes.
  });

  for (final holdFlush in [false, true]) {
    test(
      'native ${holdFlush ? 'flush' : 'close'} joins real forwarded settlement',
      () async {
        final file = File('${root.path}/cipher');
        late _HeldNativeCalls calls;
        final opened = Completer<_HeldNativeCalls>();
        final io = PrivateFileNativeIo(
          open: (file, mode) async {
            calls = _HeldNativeCalls(
              await file.open(mode: mode),
              holdFlush: holdFlush,
            );
            opened.complete(calls);
            return calls;
          },
        );
        final work = owner.runOperation(() async {
          final native = await io.open(file, FileMode.writeOnly, owner);
          await native.write(Uint8List.fromList([1, 2, 3]));
          await native.flush();
          final close = native.close();
          expect(identical(close, native.close()), isTrue);
          await close;
        });
        final settlement = work.then<Object?>(
          (_) => null,
          onError: (Object error) => error,
        );
        await opened.future;
        try {
          await calls.forwarded.future;
          expect(await file.readAsBytes(), [1, 2, 3]);
          var closed = false;
          final closing = owner.close().then((_) => closed = true);
          await Future<void>.delayed(Duration.zero);
          expect(closed, isFalse);
          final probe = await Process.run('dart', [
            'test/fixtures/private_file_lock_child.dart',
            'probe',
            '${root.path}/guest.lock',
          ]);
          expect(probe.exitCode, 73, reason: probeReason(probe));
          calls.release.complete();
          await work;
          await closing;
          await exports.waitForIdle();
          expect(calls.closes, 1);
        } finally {
          if (!calls.release.isCompleted) calls.release.complete();
          await settlement;
        }
      },
    );
  }

  test(
    'returned native handle stays owned until its actual close joins',
    () async {
      late _HeldNativeCalls calls;
      final io = PrivateFileNativeIo(
        open: (file, mode) async {
          calls = _HeldNativeCalls(await file.open(mode: mode));
          return calls;
        },
      );
      final native = await owner.runOperation(
        () => io.open(File('${root.path}/returned'), FileMode.writeOnly, owner),
      );
      expect(
        () => native.write(Uint8List.fromList([4])),
        throwsA(isA<PrivateFileException>()),
      );
      var closed = false;
      final closing = owner.close().then((_) => closed = true);
      await calls.forwarded.future;
      try {
        expect(closed, isFalse);
        final probe = await Process.run('dart', [
          'test/fixtures/private_file_lock_child.dart',
          'probe',
          '${root.path}/guest.lock',
        ]);
        expect(probe.exitCode, 73, reason: probeReason(probe));
      } finally {
        calls.release.complete();
        await closing;
      }
      expect(calls.closes, 1);
      await exports.waitForIdle();
    },
  );

  test(
    'uncertain native close retains actual owner, drain and failed receipt',
    () async {
      retainedDebt = true;
      late _HeldNativeCalls calls;
      final opened = Completer<_HeldNativeCalls>();
      final io = PrivateFileNativeIo(
        open: (file, mode) async {
          calls = _HeldNativeCalls(
            await file.open(mode: mode),
            uncertain: true,
          );
          opened.complete(calls);
          return calls;
        },
      );
      final work = owner.runOperation(() async {
        final native = await io.open(
          File('${root.path}/cipher'),
          FileMode.writeOnly,
          owner,
        );
        await native.write(Uint8List.fromList([7]));
        final close = native.close();
        expect(identical(close, native.close()), isTrue);
        await close;
      });
      final failure = expectLater(
        work,
        throwsA(isA<PrivateFileNativeSettlementUnknown>()),
      );
      await opened.future;
      await calls.forwarded.future;
      calls.release.complete();
      await failure;
      final close = owner.close();
      expect(identical(close, owner.close()), isTrue);
      await expectLater(
        close,
        throwsA(isA<PrivateFileNativeSettlementUnknown>()),
      );
      expect(owner.requireCurrent, throwsA(isA<PrivateFileException>()));
      var drained = false;
      // Unknown native ownership deliberately keeps this drain pending until
      // actual test-process retirement; it is observed, never treated as release.
      unawaited(exports.waitForIdle().then((_) => drained = true));
      await Future<void>.delayed(Duration.zero);
      expect(drained, isFalse);
      final probe = await Process.run('dart', [
        'test/fixtures/private_file_lock_child.dart',
        'probe',
        '${root.path}/guest.lock',
      ]);
      expect(probe.exitCode, 73, reason: probeReason(probe));
      expect(calls.closes, 1);
      expect(await File('${root.path}/cipher').readAsBytes(), [7]);
    },
  );
}
