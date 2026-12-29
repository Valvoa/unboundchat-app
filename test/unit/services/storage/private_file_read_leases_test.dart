// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/storage/owned_file_lock.dart';
import 'package:unboundchat/core/storage/private_file_store.dart';
import 'package:unboundchat/services/storage/private_files/private_file_envelope.dart';
import 'package:unboundchat/services/storage/private_files/private_file_keys.dart';
import 'package:unboundchat/services/storage/private_files/private_file_manifest.dart';
import 'package:unboundchat/services/storage/private_files/private_file_native_io.dart';
import 'package:unboundchat/services/storage/private_files/private_file_operations.dart';
import 'package:unboundchat/services/storage/private_files/private_file_store_impl.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import '../../../helpers/private_file_probe_reason.dart';

part '../../../helpers/private_file_read_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late File manifestFile;
  late AppDatabase db;
  late _Bootstrap bootstrap;
  late PrivateFileOperationOwner owner;
  late PrivateFileManifest manifest;
  late ManifestPrivateFileStore store;
  late LocalDataWorkAdmissionBarrier admission;
  late LocalDataExportOperationBarrier exports;
  final sessions = <_NativeSession>[];
  var retainedDebt = false;
  PrivateFileBinding binding(String id, int length) => PrivateFileBinding(
    owner: _guest,
    objectId: id,
    revision: 1,
    logicalLength: length,
  );
  PrivateFileEnvelope codec([String key = _key]) =>
      PrivateFileEnvelope(keys: PrivateFileKeys(readRoot: (_) async => key));
  ManifestPrivateFileStore custom({
    PrivateFileNativeIo? io,
    String key = _key,
  }) => ManifestPrivateFileStore(
    root: root,
    manifest: manifest,
    envelope: codec(key),
    nativeIo: io,
  );
  Future<void> open() async {
    db = AppDatabase.forTesting(NativeDatabase(manifestFile));
    admission = LocalDataWorkAdmissionBarrier(_guest);
    exports = LocalDataExportOperationBarrier();
    owner = await PrivateFileOperationOwner.acquire(
      identity: _guest,
      admission: admission,
      exports: exports,
      lockDirectory: root,
    );
    manifest = PrivateFileManifest(
      database: db,
      owner: owner,
      bootstrap: bootstrap,
    );
    store = custom();
  }

  Future<void> restart() async {
    await owner.close();
    await db.close();
    await open();
  }

  File ciphertext(PrivateFileBinding b) =>
      File('${root.path}/guest.${b.objectId}.${b.revision}.ucpf');
  Future<int> active() async =>
      (await db
              .customSelect(
                "SELECT lease_id FROM private_file_leases WHERE kind = 'consumer' AND state != 'closed'",
              )
              .get())
          .length;
  Future<List<FileSystemEntity>> plaintext() => root
      .list()
      .where(
        (entry) =>
            entry.path.endsWith('.plain') || entry.path.endsWith('.candidate'),
      )
      .toList();
  setUp(() async {
    root = await Directory.systemTemp.createTemp('private-read-fixture-');
    manifestFile = File('${root.path}/manifest.sqlite');
    bootstrap = _Bootstrap();
    retainedDebt = false;
    await open();
  });
  tearDown(() async {
    for (final session in sessions) {
      await session.forceRetire();
    }
    sessions.clear();
    if (!retainedDebt) {
      await owner.close();
      await db.close();
      await root.delete(recursive: true);
    }
    // Unknown-debt fixtures keep their owner/SQL/root until actual test-process
    // exit. Never retry an ambiguous descriptor or unlink its permanent inode.
  });

  test(
    'native startup errors name the failed step and retain stderr',
    () async {
      final session = _NativeSession(manifestFile);
      sessions.add(session);
      // A missing lock parent used to be an uncaught error (255). The real
      // failing step must now survive the child's subsequent cleanup steps.
      final path = _missingNativePath(root);
      await expectLater(
        session.start(path),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'startup cause',
            allOf(
              contains('Native fixture refused (81)'),
              contains('stage=slotLock'),
              contains('stderr='),
              contains('fixture-error stage=slotLock code=81'),
              contains('${root.path}/missing'),
            ),
          ),
        ),
      );
      await expectLater(session.settled, throwsStateError);
      expect(session.observations, isNot(contains('owned')));
      expect(session.stderrBytes, greaterThan(0));
    },
  );

  for (final missingExecutable in [false, true]) {
    test(
      'startup failure reaches both waiters (missing executable: $missingExecutable)',
      () async {
        final b = binding('launch-refusal', 3);
        await store.put(b, Stream.value([1, 2, 3]));
        final path = await store.readPathVerified(b, maximumPlaintextBytes: 3);
        final session = _NativeSession(
          manifestFile,
          waitBeforeAcquire: true,
          childScript: '${root.path}/missing.dart',
          childExecutable: missingExecutable
              ? '${root.path}/missing-dart'
              : 'dart',
        );
        sessions.add(session);
        final readiness = session.ready.future.then<Object?>(
          (_) => null,
          onError: (Object error) => error,
        );
        final consuming = path.consume(session);
        final outcome = consuming.then<Object?>(
          (_) => null,
          onError: (Object error) => error,
        );
        try {
          await expectLater(consuming, throwsStateError);
          expect(session.ready.isCompleted, isTrue);
          expect(session.opened.isCompleted, isTrue);
          expect(
            await readiness,
            isA<StateError>().having(
              (error) => error.message,
              'launcher stage',
              contains(
                'stage=${missingExecutable ? 'process-start' : 'dart-launch'}',
              ),
            ),
          );
          expect(await outcome, isA<StateError>());
        } finally {
          await session.forceRetire();
          await outcome;
          await path.close();
        }
      },
    );
  }

  test('native length refusal survives handle and lock cleanup', () async {
    final b = binding('length-refusal', 3);
    await store.put(b, Stream.value([1, 2, 3]));
    final path = await store.readPathVerified(b, maximumPlaintextBytes: 3);
    final session = _NativeSession(manifestFile, truncateBeforeStart: true);
    sessions.add(session);
    try {
      await expectLater(
        path.consume(session),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'native length cause',
            allOf(
              contains('Native fixture refused (95)'),
              contains('stage=lengthRefused'),
              contains('fixture-error stage=lengthRefused code=95'),
            ),
          ),
        ),
      );
      await expectLater(session.settled, throwsStateError);
      expect(session.observations, isNot(contains('owned')));
    } finally {
      await session.forceRetire();
      await path.close();
    }
  });

  test(
    'streams an authenticated object above memory-open limit with bounded pull and pause',
    () async {
      const length = 65 * 1024 * 1024;
      final target = binding('large', length);
      Stream<List<int>> source() async* {
        for (
          var offset = 0;
          offset < length;
          offset += PrivateFileEnvelope.chunkBytes
        ) {
          yield Uint8List.fromList(
            List<int>.generate(
              PrivateFileEnvelope.chunkBytes,
              (i) => (offset + i) % 251,
            ),
          );
        }
      }

      final proof = await store.put(target, source());
      var replayReads = 0;
      var maximumNativeEvent = 0;
      final observed = custom(
        io: PrivateFileNativeIo(
          open: (file, mode) async =>
              _ObservedCalls(await file.open(mode: mode), (count, replay) {
                if (count > maximumNativeEvent) maximumNativeEvent = count;
                if (replay) replayReads++;
              }),
        ),
      );
      final read = await observed.readVerified(target);
      final first = Completer<void>();
      final done = Completer<void>();
      final digest = _DigestSink();
      var delivered = 0;
      late StreamSubscription<List<int>> subscription;
      try {
        subscription = read.read().listen(
          (bytes) {
            delivered += bytes.length;
            digest.add(bytes);
            if (!first.isCompleted) {
              subscription.pause();
              first.complete();
            }
          },
          onDone: done.complete,
          onError: done.completeError,
        );
        await first.future;
        final pausedReads = replayReads;
        await Future<void>.delayed(Duration.zero);
        expect(replayReads, pausedReads);
        expect(replayReads, lessThan(5));
        expect(delivered, PrivateFileEnvelope.chunkBytes);
        subscription.resume();
        await done.future;
        expect(delivered, length);
        expect(digest.value, proof.logicalSha256);
        expect(
          maximumNativeEvent,
          lessThanOrEqualTo(PrivateFileNativeHandle.chunkBytes),
        );
        await read.close();
        expect(await active(), 0);
      } finally {
        await read.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'independent real SQL consumer leases preserve the other bootstrap and prevent remove',
    () async {
      final b = binding('independent', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final first = await store.readVerified(b);
      final second = await store.readVerified(b);
      try {
        final rows = await db
            .customSelect(
              "SELECT l.*,o.kind AS operation_kind,o.process_nonce AS operation_nonce FROM private_file_leases l JOIN private_file_operations o ON o.operation_id = l.operation_id AND o.owner_namespace = l.owner_namespace WHERE l.kind = 'consumer' AND l.state = 'active'",
            )
            .get();
        expect(rows, hasLength(2));
        for (final row in rows) {
          expect(row.read<String>('process_nonce'), owner.processNonce);
          expect(row.read<String>('operation_nonce'), owner.processNonce);
          expect(row.read<int>('graph_generation'), owner.generation);
          expect(row.read<String>('operation_kind'), 'readStream');
        }
        await expectLater(
          store.remove(b),
          _code(AppErrorCode.privateFileManifestInvalid),
        );
        await first.close();
        expect(await active(), 1);
        final ids = (jsonDecode(bootstrap.value!) as Map)['operations'] as List;
        expect(ids, hasLength(1));
        expect(await second.read().expand((bytes) => bytes).toList(), [
          1,
          2,
          3,
        ]);
        await second.close();
        expect(bootstrap.value, isNull);
        await store.remove(b);
        expect(await ciphertext(b).exists(), isFalse);
      } finally {
        await first.close();
        await second.close();
      }
    },
  );

  test(
    'single subscription and closed read cannot admit new native work',
    () async {
      final b = binding('single', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final read = await store.readVerified(b);
      final stream = read.read();
      expect(await stream.expand((bytes) => bytes).toList(), [1, 2, 3]);
      expect(() => stream.listen((_) {}), throwsA(isA<PrivateFileException>()));
      await read.close();
      await expectLater(
        read.read().drain<void>(),
        _code(AppErrorCode.privateFileOwnerUnavailable),
      );
      expect(await active(), 0);
    },
  );

  test(
    'consumer limit refuses ninth read before native opens and closes every own ID',
    () async {
      final b = binding('limit', 1);
      await store.put(b, Stream.value([9]));
      var opens = 0;
      final observed = custom(
        io: PrivateFileNativeIo(
          open: (file, mode) async {
            opens++;
            return PrivateFileNativeCalls(await file.open(mode: mode));
          },
        ),
      );
      final reads = <PrivateFileVerifiedRead>[];
      try {
        for (var index = 0; index < 8; index++) {
          reads.add(await observed.readVerified(b));
        }
        expect(opens, 8);
        await expectLater(
          observed.readVerified(b),
          _code(AppErrorCode.privateFileOwnerUnavailable),
        );
        expect(opens, 8);
        expect(await active(), 8);
      } finally {
        for (final read in reads) {
          await read.close();
        }
      }
      expect(await active(), 0);
      expect(bootstrap.value, isNull);
      final locks = await root
          .list()
          .where((entry) => entry.path.contains('-consumer-'))
          .toList();
      expect(locks, hasLength(8));
    },
  );

  test(
    'path byte budget refuses before candidate, SQL lease, or native open',
    () async {
      final b = binding('budget', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      var opens = 0;
      final observed = custom(
        io: PrivateFileNativeIo(
          open: (file, mode) async {
            opens++;
            return PrivateFileNativeCalls(await file.open(mode: mode));
          },
        ),
      );
      await expectLater(
        observed.readPathVerified(b, maximumPlaintextBytes: 2),
        _code(AppErrorCode.privateFileReadTooLarge),
      );
      expect(opens, 0);
      expect(await active(), 0);
      expect(await plaintext(), isEmpty);
    },
  );

  test(
    'owner close joins an actual held replay read, then closes SQL and native ownership',
    () async {
      final b = binding('held-read', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final readStarted = Completer<void>();
      final release = Completer<void>();
      final closeStarted = Completer<void>();
      final releaseClose = Completer<void>();
      final observed = custom(
        io: PrivateFileNativeIo(
          open: (file, mode) async => _ObservedCalls(
            await file.open(mode: mode),
            (_, _) {},
            holdRead: (readStarted, release),
            holdClose: (closeStarted, releaseClose),
          ),
        ),
      );
      final read = await observed.readVerified(b);
      final consuming = read.read().drain<void>();
      final outcome = consuming.then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      try {
        await readStarted.future;
        var closed = false;
        final closing = admission.closeAndWait().then((_) => closed = true);
        var drained = false;
        final draining = exports.waitForIdle().then((_) => drained = true);
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        expect(drained, isFalse);
        expect(await active(), 1);
        await expectLater(
          store.readVerified(b),
          _code(AppErrorCode.privateFileOwnerUnavailable),
        );
        release.complete();
        await closeStarted.future;
        expect(closed, isFalse);
        expect(drained, isFalse);
        expect(await active(), 1);
        releaseClose.complete();
        await closing;
        await draining;
        expect(
          await outcome,
          isA<PrivateFileException>().having(
            (error) => error.errorCode,
            'errorCode',
            AppErrorCode.privateFileSourceCancelled,
          ),
        );
        expect(await active(), 0);
        expect(bootstrap.value, isNull);
        final probe = await Process.run('dart', [
          'test/fixtures/private_file_lock_child.dart',
          'probe',
          '${root.path}/guest.lock',
        ]);
        expect(probe.exitCode, 0, reason: probeReason(probe));
      } finally {
        if (!release.isCompleted) release.complete();
        if (!releaseClose.isCompleted) releaseClose.complete();
        await outcome;
        await read.close();
      }
    },
  );

  test(
    'owner cancellation of toList joins held replay and native close with a typed terminal',
    () async {
      final b = binding('public-terminal', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final replayStarted = Completer<void>();
      final releaseReplay = Completer<void>();
      final closeStarted = Completer<void>();
      final releaseClose = Completer<void>();
      late _ObservedCalls native;
      final observed = custom(
        io: PrivateFileNativeIo(
          open: (file, mode) async {
            native = _ObservedCalls(
              await file.open(mode: mode),
              (_, _) {},
              holdRead: (replayStarted, releaseReplay),
              holdClose: (closeStarted, releaseClose),
            );
            return native;
          },
        ),
      );
      final read = await observed.readVerified(b);
      var terminalSettled = false;
      final terminal = read.read().toList().then<Object?>(
        (_) {
          terminalSettled = true;
          return null;
        },
        onError: (Object error) {
          terminalSettled = true;
          return error;
        },
      );
      Future<void>? closing;
      try {
        await replayStarted.future;
        var ownerSettled = false;
        closing = owner.close().then((_) => ownerSettled = true);
        await Future<void>.delayed(Duration.zero);
        expect(ownerSettled, isFalse);
        expect(terminalSettled, isFalse);
        expect(await active(), 1);
        releaseReplay.complete();
        await closeStarted.future;
        expect(native.closeCalls, 1);
        expect(ownerSettled, isFalse);
        expect(terminalSettled, isFalse);
        expect(await active(), 1);
        releaseClose.complete();
        await closing;
        expect(await active(), 0);
        expect(bootstrap.value, isNull);
        // This bounds only the public terminal observation AFTER actual replay,
        // native close and owner/SQL retirement joined. Old code leaves this
        // toList future pending despite positively retired effect ownership.
        expect(
          await terminal.timeout(const Duration(seconds: 1)),
          isA<PrivateFileException>().having(
            (error) => error.errorCode,
            'errorCode',
            AppErrorCode.privateFileSourceCancelled,
          ),
        );
      } finally {
        if (!releaseReplay.isCompleted) releaseReplay.complete();
        if (!releaseClose.isCompleted) releaseClose.complete();
        await closing;
        await read.close();
      }
    },
  );

  test(
    'caller cancellation joins held native work without an owner-generated error',
    () async {
      final b = binding('caller-cancel', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final replayStarted = Completer<void>();
      final releaseReplay = Completer<void>();
      final closeStarted = Completer<void>();
      final releaseClose = Completer<void>();
      late _ObservedCalls native;
      final observed = custom(
        io: PrivateFileNativeIo(
          open: (file, mode) async {
            native = _ObservedCalls(
              await file.open(mode: mode),
              (_, _) {},
              holdRead: (replayStarted, releaseReplay),
              holdClose: (closeStarted, releaseClose),
            );
            return native;
          },
        ),
      );
      final read = await observed.readVerified(b);
      final errors = <Object>[];
      final delivered = <List<int>>[];
      final subscription = read.read().listen(
        delivered.add,
        onError: errors.add,
      );
      Future<void>? cancelling;
      try {
        await replayStarted.future;
        var cancelled = false;
        cancelling = subscription.cancel().then((_) => cancelled = true);
        final closing = read.close();
        expect(identical(closing, read.close()), isTrue);
        await Future<void>.delayed(Duration.zero);
        expect(cancelled, isFalse);
        releaseReplay.complete();
        await closeStarted.future;
        expect(native.closeCalls, 1);
        expect(cancelled, isFalse);
        expect(await active(), 1);
        releaseClose.complete();
        await cancelling;
        await closing;
        expect(delivered, isEmpty);
        expect(errors, isEmpty);
        expect(await active(), 0);
        expect(native.closeCalls, 1);
      } finally {
        if (!releaseReplay.isCompleted) releaseReplay.complete();
        if (!releaseClose.isCompleted) releaseClose.complete();
        await cancelling;
        await read.close();
      }
    },
  );

  test(
    'normal verified stream completion emits done once and joins native close',
    () async {
      final b = binding('normal-terminal', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      late _ObservedCalls native;
      final observed = custom(
        io: PrivateFileNativeIo(
          open: (file, mode) async {
            native = _ObservedCalls(await file.open(mode: mode), (_, _) {});
            return native;
          },
        ),
      );
      final read = await observed.readVerified(b);
      final bytes = <int>[];
      final errors = <Object>[];
      final terminal = Completer<void>();
      var doneCount = 0;
      read.read().listen(
        bytes.addAll,
        onError: errors.add,
        onDone: () {
          doneCount++;
          terminal.complete();
        },
      );
      await terminal.future;
      await read.close();
      await owner.close();
      expect(bytes, [1, 2, 3]);
      expect(errors, isEmpty);
      expect(doneCount, 1);
      expect(native.closeCalls, 1);
      expect(await active(), 0);
    },
  );

  test(
    'paused consumer receives cancellation without later plaintext while owner close joins',
    () async {
      const length = PrivateFileEnvelope.chunkBytes + 1;
      final b = binding('paused-terminal', length);
      await store.put(
        b,
        Stream.fromIterable([
          Uint8List(PrivateFileEnvelope.chunkBytes),
          Uint8List(1),
        ]),
      );
      final read = await store.readVerified(b);
      final paused = Completer<void>();
      final terminal = Completer<void>();
      final errors = <Object>[];
      var delivered = 0;
      late StreamSubscription<List<int>> subscription;
      subscription = read.read().listen(
        (bytes) {
          delivered += bytes.length;
          if (!paused.isCompleted) {
            subscription.pause();
            paused.complete();
          }
        },
        onError: errors.add,
        onDone: terminal.complete,
      );
      try {
        await paused.future;
        final beforeClose = delivered;
        expect(beforeClose, PrivateFileEnvelope.chunkBytes);
        await owner.close();
        expect(await active(), 0);
        expect(bootstrap.value, isNull);
        expect(terminal.isCompleted, isFalse);
        expect(delivered, beforeClose);
        subscription.resume();
        await terminal.future;
        expect(delivered, beforeClose);
        expect(errors, hasLength(1));
        expect(
          errors.single,
          isA<PrivateFileException>().having(
            (error) => error.errorCode,
            'errorCode',
            AppErrorCode.privateFileSourceCancelled,
          ),
        );
      } finally {
        subscription.resume();
        await subscription.cancel();
        await read.close();
      }
    },
  );

  test(
    'stream native close failure stays memoized with SQL and namespace debt',
    () async {
      retainedDebt = true;
      final b = binding('stream-close-unknown', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final replayStarted = Completer<void>();
      final releaseReplay = Completer<void>();
      late _ObservedCalls native;
      final observed = custom(
        io: PrivateFileNativeIo(
          open: (file, mode) async {
            native = _ObservedCalls(
              await file.open(mode: mode),
              (_, _) {},
              holdRead: (replayStarted, releaseReplay),
              unknownClose: true,
            );
            return native;
          },
        ),
      );
      final read = await observed.readVerified(b);
      final errors = <Object>[];
      final terminal = Completer<void>();
      read.read().listen(
        (_) {},
        onError: errors.add,
        onDone: terminal.complete,
      );
      await replayStarted.future;
      final closing = read.close();
      final failure = expectLater(
        closing,
        throwsA(isA<PrivateFileNativeSettlementUnknown>()),
      );
      releaseReplay.complete();
      await failure;
      await terminal.future;
      expect(identical(closing, read.close()), isTrue);
      await expectLater(
        read.close(),
        throwsA(isA<PrivateFileNativeSettlementUnknown>()),
      );
      await expectLater(
        owner.close(),
        throwsA(isA<PrivateFileNativeSettlementUnknown>()),
      );
      expect(native.closeCalls, 1);
      expect(await active(), 1);
      expect(bootstrap.value, isNotNull);
      expect(errors, hasLength(1));
      expect(errors.single, isA<PrivateFileNativeSettlementUnknown>());
      final probe = await Process.run('dart', [
        'test/fixtures/private_file_lock_child.dart',
        'probe',
        '${root.path}/guest.lock',
      ]);
      expect(probe.exitCode, 73, reason: probeReason(probe));
    },
  );

  test(
    'wrong key and tampered terminal publish neither stream nor plaintext path',
    () async {
      final b = binding('authenticate', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      await expectLater(
        custom(key: _wrongKey).readVerified(b),
        _code(AppErrorCode.privateFileAuthenticationFailed),
      );
      expect(await active(), 0);
      final file = ciphertext(b);
      final bytes = await file.readAsBytes();
      bytes[bytes.length - 1] ^= 1;
      await file.writeAsBytes(bytes, flush: true);
      await expectLater(
        store.readPathVerified(b, maximumPlaintextBytes: 3),
        _code(AppErrorCode.privateFileAuthenticationFailed),
      );
      expect(await plaintext(), isEmpty);
      expect(await active(), 0);
      expect(bootstrap.value, isNull);
    },
  );

  test(
    'replay authenticates each changed record before delivering its bytes',
    () async {
      final b = binding('replay-mutation', PrivateFileEnvelope.chunkBytes + 1);
      await store.put(
        b,
        Stream.fromIterable([
          Uint8List(PrivateFileEnvelope.chunkBytes),
          [7],
        ]),
      );
      final read = await store.readVerified(b);
      final file = ciphertext(b);
      final bytes = await file.readAsBytes();
      const position =
          PrivateFileEnvelope.headerBytes +
          16 +
          PrivateFileEnvelope.chunkBytes +
          16 +
          16;
      bytes[position] ^= 1;
      await file.writeAsBytes(bytes, flush: true);
      var delivered = 0;
      final done = Completer<void>();
      Object? failure;
      try {
        read.read().listen(
          (bytes) => delivered += bytes.length,
          onError: (Object error) {
            failure = error;
          },
          onDone: done.complete,
        );
        await done.future;
        expect(delivered, PrivateFileEnvelope.chunkBytes);
        expect(
          failure,
          isA<PrivateFileException>().having(
            (error) => error.errorCode,
            'errorCode',
            AppErrorCode.privateFileAuthenticationFailed,
          ),
        );
      } finally {
        await read.close();
      }
    },
  );

  test(
    'partial actual candidate write leaves no admitted plaintext path or active lease',
    () async {
      final b = binding('partial-candidate', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final observed = custom(
        io: PrivateFileNativeIo(
          open: (file, mode) async => _ObservedCalls(
            await file.open(mode: mode),
            (_, _) {},
            partialWriteFailure: file.path.endsWith('.candidate'),
          ),
        ),
      );
      await expectLater(
        observed.readPathVerified(b, maximumPlaintextBytes: 3),
        throwsA(isA<FileSystemException>()),
      );
      expect(await plaintext(), isEmpty);
      expect(await active(), 0);
      expect(bootstrap.value, isNull);
      expect(await ciphertext(b).exists(), isTrue);
    },
  );

  test(
    'path preparation joins real candidate flush before publication and owner close',
    () async {
      final b = binding('held-candidate-flush', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final flushed = Completer<void>();
      final release = Completer<void>();
      final observed = custom(
        io: PrivateFileNativeIo(
          open: (file, mode) async => _ObservedCalls(
            await file.open(mode: mode),
            (_, _) {},
            holdFlush: file.path.endsWith('.candidate')
                ? (flushed, release)
                : null,
          ),
        ),
      );
      final preparing = observed.readPathVerified(b, maximumPlaintextBytes: 3);
      final outcome = preparing.then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      try {
        await flushed.future;
        final files = await plaintext();
        expect(files, hasLength(1));
        expect(files.single.path, endsWith('.candidate'));
        expect(await File(files.single.path).readAsBytes(), [1, 2, 3]);
        expect(await active(), 1);
        final state = await db
            .customSelect(
              "SELECT state FROM private_file_leases WHERE kind = 'consumer'",
            )
            .getSingle();
        expect(state.read<String>('state'), 'planned');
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
        release.complete();
        await closing;
        expect(
          await outcome,
          isA<PrivateFileException>().having(
            (error) => error.errorCode,
            'errorCode',
            AppErrorCode.privateFileSourceCancelled,
          ),
        );
        expect(await plaintext(), isEmpty);
        expect(await active(), 0);
        expect(bootstrap.value, isNull);
      } finally {
        if (!release.isCompleted) release.complete();
        await outcome;
      }
    },
  );

  test(
    'parent namespace remains owned through child acquire acknowledgment',
    () async {
      final b = binding('acquire-ack', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final path = await store.readPathVerified(b, maximumPlaintextBytes: 3);
      final session = _NativeSession(manifestFile, waitBeforeAcquire: true);
      sessions.add(session);
      final consuming = path.consume(session);
      final outcome = consuming.then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      try {
        await session.ready.future;
        final probe = await Process.run('dart', [
          'test/fixtures/private_file_lock_child.dart',
          'probe',
          '${root.path}/guest.lock',
        ]);
        expect(probe.exitCode, 73, reason: probeReason(probe));
        expect(session.observations, isNot(contains('owned')));
        expect(await active(), 1);
        session.admit();
        await session.opened.future;
        expect(session.observations, contains('owned'));
        await path.close();
        await consuming;
        expect(session.ownedAcknowledgements, 1);
        expect(session.nativeReadAcknowledgements, 1);
        expect(session.stderrBytes, 0);
        expect(session.totalStderrBytes, session.buildHookProgressBytes);
        expect(await active(), 0);
        expect(await plaintext(), isEmpty);
      } finally {
        await session.forceRetire();
        await outcome;
        await path.close();
      }
    },
  );

  test(
    'unknown candidate close retains SQL cleanup debt and actual namespace ownership',
    () async {
      retainedDebt = true;
      final b = binding('candidate-close-unknown', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final observed = custom(
        io: PrivateFileNativeIo(
          open: (file, mode) async => _ObservedCalls(
            await file.open(mode: mode),
            (_, _) {},
            unknownClose: file.path.endsWith('.candidate'),
          ),
        ),
      );
      await expectLater(
        observed.readPathVerified(b, maximumPlaintextBytes: 3),
        throwsA(isA<PrivateFileNativeSettlementUnknown>()),
      );
      expect(await active(), 1);
      expect(await plaintext(), hasLength(1));
      expect(bootstrap.value, isNotNull);
      await expectLater(
        owner.close(),
        throwsA(isA<PrivateFileNativeSettlementUnknown>()),
      );
      var drained = false;
      unawaited(exports.waitForIdle().then((_) => drained = true));
      await Future<void>.delayed(Duration.zero);
      expect(drained, isFalse);
      final probe = await Process.run('dart', [
        'test/fixtures/private_file_lock_child.dart',
        'probe',
        '${root.path}/guest.lock',
      ]);
      expect(probe.exitCode, 73, reason: probeReason(probe));
      expect(await ciphertext(b).exists(), isTrue);
    },
  );

  test(
    'failed native stop receipt retains plaintext and exact cleanupPending debt',
    () async {
      retainedDebt = true;
      final b = binding('native-stop-unknown', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final path = await store.readPathVerified(b, maximumPlaintextBytes: 3);
      final session = _NativeSession(manifestFile, failStop: true);
      sessions.add(session);
      final consuming = path.consume(session);
      final outcome = consuming.then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      await session.opened.future;
      await expectLater(path.close(), throwsA(isA<StateError>()));
      expect(await outcome, isA<StateError>());
      expect(await File(session.received!.plaintextPath).exists(), isTrue);
      final lease = await db
          .customSelect(
            "SELECT state FROM private_file_leases WHERE kind = 'consumer'",
          )
          .getSingle();
      expect(lease.read<String>('state'), 'cleanupPending');
      expect(bootstrap.value, isNotNull);
      await expectLater(owner.close(), throwsA(isA<StateError>()));
      final probe = await Process.run('dart', [
        'test/fixtures/private_file_lock_child.dart',
        'probe',
        '${root.path}/guest.lock',
      ]);
      expect(probe.exitCode, 73, reason: probeReason(probe));
      expect(await ciphertext(b).exists(), isTrue);
    },
  );

  test(
    'native path consumer owns actual read handle until stop and exact SQL cleanup',
    () async {
      final b = binding('native-path', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final path = await store.readPathVerified(b, maximumPlaintextBytes: 3);
      final session = _NativeSession(manifestFile);
      sessions.add(session);
      final consuming = path.consume(session);
      final outcome = consuming.then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      try {
        await session.opened.future;
        final received = session.received!;
        expect(await File(received.plaintextPath).readAsBytes(), [1, 2, 3]);
        expect(
          await OwnedFileLock.tryAcquire(File(received.ownershipLockPath)),
          isNull,
        );
        expect(await active(), 1);
        await expectLater(
          store.remove(b),
          _code(AppErrorCode.privateFileManifestInvalid),
        );
        await path.close();
        await consuming;
        expect(session.observations, containsAllInOrder(['owned', 'closed']));
        expect(await plaintext(), isEmpty);
        expect(await active(), 0);
        expect(bootstrap.value, isNull);
        final guard = await OwnedFileLock.tryAcquire(
          File(received.ownershipLockPath),
        );
        expect(guard, isNotNull);
        await guard!.close();
        expect(await File(received.ownershipLockPath).exists(), isTrue);
      } finally {
        await session.forceRetire();
        await outcome;
        await path.close();
      }
    },
  );

  // Construct an orphan at the durable boundary, using actual authenticated
  // ciphertext, native candidate flush/close and exact SQL leases. No public
  // adapter is activated; a parent crash cannot call Dart close hooks.
  Future<PrivateFileConsumerPath> orphan(PrivateFileBinding b) async {
    final lease = await manifest.beginConsumer(
      operationId: 'orphan',
      binding: b,
      pathConsumer: true,
    );
    final target = (await manifest.liveTarget(b))!;
    final plain = File('${root.path}/.private-guest-orphan.plain');
    final output = await plain.open(mode: FileMode.writeOnly);
    try {
      await codec().decryptCandidate(
        binding: b,
        source: ciphertext(b).openRead(),
        expected: target.proof!,
        maximumPlaintextBytes: b.logicalLength,
        append: (bytes) async {
          await output.writeFrom(bytes);
        },
      );
      await output.flush();
    } finally {
      await output.close();
    }
    await manifest.activateConsumer(lease, target.proof!);
    return PrivateFileConsumerPath(
      plaintextPath: plain.path,
      ownershipLockPath:
          '${root.path}/.private-guest-consumer-${lease.slot}.lock',
      authority: PrivateFileConsumerAuthority(
        ownerNamespace: 'guest',
        operationId: lease.operationId,
        leaseId: lease.leaseId,
        processNonce: lease.processNonce,
        graphGeneration: lease.generation,
        objectId: b.objectId,
        revision: b.revision,
        logicalLength: b.logicalLength,
      ),
    );
  }

  test(
    'independently surviving native child refuses recovery until actual exit',
    () async {
      final b = binding('surviving-child', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final path = await orphan(b);
      final session = _NativeSession(manifestFile);
      sessions.add(session);
      await session.start(path);
      try {
        await restart();
        await expectLater(
          store.recover(_guest),
          _code(AppErrorCode.privateFileOwnerUnavailable),
        );
        expect(await File(path.plaintextPath).exists(), isTrue);
        expect(await active(), 1);
        expect(bootstrap.value, isNotNull);
        await session.stopAndJoin();
        await store.recover(_guest);
        expect(await File(path.plaintextPath).exists(), isFalse);
        expect(await active(), 0);
        expect(bootstrap.value, isNull);
        expect(await ciphertext(b).exists(), isTrue);
      } finally {
        await session.forceRetire();
      }
    },
  );

  test(
    'actual namespace parent death cannot retire its independently locked native child',
    () async {
      final b = binding('parent-death', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final path = await orphan(b);
      final a = path.authority;
      final marker = File('${root.path}/release-child.fixture');
      // This fixture starts from the durable crash boundary. The namespace broker
      // owns the actual parent descriptor; the child independently owns its slot.
      await owner.close();
      final broker = await Process.start('dart', [
        'run',
        'test/fixtures/private_file_native_consumer_child.dart',
        jsonEncode({
          'broker': true,
          'namespaceLock': '${root.path}/guest.lock',
          'releaseMarker': marker.path,
          'manifest': manifestFile.path,
          'plain': path.plaintextPath,
          'lock': path.ownershipLockPath,
          'namespace': a.ownerNamespace,
          'operation': a.operationId,
          'lease': a.leaseId,
          'nonce': a.processNonce,
          'generation': a.graphGeneration,
          'object': a.objectId,
          'revision': a.revision,
          'length': a.logicalLength,
        }),
      ]);
      final childOwned = Completer<int>();
      final brokerOwned = Completer<int>();
      final errors = broker.stderr.drain<void>();
      final output = broker.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            if (line.startsWith('child:')) {
              childOwned.complete(int.parse(line.substring(6)));
            }
            if (line.startsWith('broker:')) {
              brokerOwned.complete(int.parse(line.substring(7)));
            }
          });
      int? childPid;
      int? brokerPid;
      String? brokerBirth;
      String? childBirth;
      try {
        brokerPid = await brokerOwned.future;
        brokerBirth = _birth(brokerPid);
        childPid = await childOwned.future;
        childBirth = _birth(childPid);
        expect(childBirth, isNotNull);
        final before = await Process.run('dart', [
          'test/fixtures/private_file_lock_child.dart',
          'probe',
          '${root.path}/guest.lock',
        ]);
        expect(before.exitCode, 73, reason: probeReason(before));
        expect(brokerBirth, isNotNull);
        Process.killPid(brokerPid, ProcessSignal.sigkill);
        await broker.exitCode;
        await _waitForBirthRetirement(brokerPid, brokerBirth!);
        await errors;
        expect(_birth(childPid), childBirth);
        await db.close();
        await open();
        await expectLater(
          store.recover(_guest),
          _code(AppErrorCode.privateFileOwnerUnavailable),
        );
        expect(await File(path.plaintextPath).exists(), isTrue);
        expect(await active(), 1);
        await marker.create();
        // The kernel slot, not process age, establishes actual handle retirement.
        final guard = await _waitForSlot(File(path.ownershipLockPath));
        await guard.close();
        await _waitForBirthRetirement(childPid, childBirth!);
        await store.recover(_guest);
        expect(await File(path.plaintextPath).exists(), isFalse);
        expect(await active(), 0);
        expect(await ciphertext(b).exists(), isTrue);
      } finally {
        if (brokerPid != null && _birth(brokerPid) == brokerBirth) {
          Process.killPid(brokerPid, ProcessSignal.sigkill);
        } else {
          broker.kill(ProcessSignal.sigkill);
        }
        await broker.exitCode;
        if (childPid != null && _birth(childPid) == childBirth) {
          Process.killPid(childPid, ProcessSignal.sigkill);
          await _waitForBirthRetirement(childPid, childBirth!);
        }
        await output.cancel();
        await errors;
      }
    },
    skip: !Platform.isLinux,
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'recovery wins release-before-acquire gap and old native consumer refuses stale path',
    () async {
      final b = binding('handoff-gap', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final path = await orphan(b);
      final session = _NativeSession(manifestFile, waitBeforeAcquire: true);
      sessions.add(session);
      final starting = session.start(path);
      final outcome = starting.then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      try {
        await session.ready.future;
        await restart();
        await store.recover(_guest);
        expect(await File(path.plaintextPath).exists(), isFalse);
        session.admit();
        await expectLater(starting, throwsA(isA<StateError>()));
        await expectLater(session.settled, throwsA(isA<StateError>()));
        expect(session.observations, contains('refused'));
        expect(session.observations, isNot(contains('owned')));
        expect(await plaintext(), isEmpty);
        expect(await active(), 0);
      } finally {
        await session.forceRetire();
        await outcome;
      }
    },
  );

  test(
    'orphan plaintext recovery authenticates source before cleanup with unavailable key',
    () async {
      final b = binding('recovery-key', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final path = await orphan(b);
      await restart();
      final missingKey = ManifestPrivateFileStore(
        root: root,
        manifest: manifest,
        envelope: PrivateFileEnvelope(
          keys: PrivateFileKeys(readRoot: (_) async => null),
        ),
      );
      await expectLater(
        missingKey.recover(_guest),
        _code(AppErrorCode.privateFileKeyUnavailable),
      );
      expect(await File(path.plaintextPath).exists(), isTrue);
      expect(await active(), 1);
      await expectLater(
        custom(key: _wrongKey).recover(_guest),
        _code(AppErrorCode.privateFileAuthenticationFailed),
      );
      expect(await File(path.plaintextPath).exists(), isTrue);
      expect(await active(), 1);
      expect(bootstrap.value, isNotNull);
      await store.recover(_guest);
      expect(await plaintext(), isEmpty);
      expect(await active(), 0);
    },
  );

  test(
    'disagreeing actual SQL nonce authority refuses orphan cleanup before unlink',
    () async {
      final b = binding('tuple-mismatch', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final path = await orphan(b);
      final originalNonce = path.authority.processNonce;
      await restart();
      await db.customStatement(
        "UPDATE private_file_operations SET process_nonce = ? WHERE operation_id = 'orphan'",
        ['2' * 64],
      );
      await expectLater(
        store.recover(_guest),
        _code(AppErrorCode.privateFileManifestInvalid),
      );
      expect(await File(path.plaintextPath).exists(), isTrue);
      final lease = await db
          .customSelect(
            "SELECT process_nonce,state FROM private_file_leases WHERE kind = 'consumer'",
          )
          .getSingle();
      expect(lease.read<String>('process_nonce'), originalNonce);
      expect(lease.read<String>('state'), 'active');
      expect(bootstrap.value, isNotNull);
      await db.customStatement(
        "UPDATE private_file_operations SET process_nonce = ? WHERE operation_id = 'orphan'",
        [originalNonce],
      );
      await store.recover(_guest);
      expect(await File(path.plaintextPath).exists(), isFalse);
      expect(await active(), 0);
    },
  );

  test(
    'duplicate, future, oversized, omitted and SQL-only consumer bootstrap never authorize unlink',
    () async {
      final b = binding('bootstrap', 3);
      await store.put(b, Stream.value([1, 2, 3]));
      final path = await orphan(b);
      await restart();
      final original = bootstrap.value;
      for (final raw in [
        null,
        jsonEncode({
          'version': 2,
          'owner': 'guest',
          'operations': ['orphan', 'orphan'],
        }),
        jsonEncode({
          'version': 3,
          'owner': 'guest',
          'operations': ['orphan'],
        }),
        ' ' * 8193,
        jsonEncode({
          'version': 2,
          'owner': 'guest',
          'operations': ['other'],
        }),
      ]) {
        bootstrap.value = raw;
        await expectLater(
          store.recover(_guest),
          _code(AppErrorCode.privateFileManifestInvalid),
        );
        expect(await File(path.plaintextPath).exists(), isTrue);
        expect(await active(), 1);
      }
      bootstrap.value = original;
      await store.recover(_guest);
      expect(await active(), 0);
    },
  );
}

class _DigestSink implements Sink<List<int>> {
  final _DigestResult result = _DigestResult();
  late final Sink<List<int>> input = sha256.startChunkedConversion(result);
  @override
  void add(List<int> bytes) => input.add(bytes);
  @override
  void close() => input.close();
  String get value {
    close();
    return result.value!;
  }
}

class _DigestResult implements Sink<Digest> {
  String? value;
  @override
  void add(Digest digest) {
    value = digest.toString();
  }

  @override
  void close() {}
}

// Linux fixture receipt helpers. Time bounds only fail the test; they never
// grant ownership. The actual descriptor lock and PID+birth exit do that.
String? _birth(int pid) {
  try {
    final fields = File(
      '/proc/$pid/stat',
    ).readAsStringSync().split(')').last.trim().split(' ');
    if (fields.first == 'Z') return null; // kernel has positively exited it
    return fields[19];
  } on FileSystemException {
    return null;
  }
}

Future<void> _waitForBirthRetirement(int pid, String birth) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (_birth(pid) == birth) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Native fixture PID+birth did not retire');
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

Future<OwnedFileLock> _waitForSlot(File file) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (true) {
    final guard = await OwnedFileLock.tryAcquire(file);
    if (guard != null) return guard;
    if (DateTime.now().isAfter(deadline)) {
      fail('Native fixture slot stayed owned');
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}
