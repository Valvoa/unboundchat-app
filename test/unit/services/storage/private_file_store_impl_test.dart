// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/storage/private_file_store.dart';
import 'package:unboundchat/services/storage/private_files/private_file_envelope.dart';
import 'package:unboundchat/services/storage/private_files/private_file_keys.dart';
import 'package:unboundchat/services/storage/private_files/private_file_manifest.dart';
import 'package:unboundchat/services/storage/private_files/private_file_operations.dart';
import 'package:unboundchat/services/storage/private_files/private_file_store_impl.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import '../../../helpers/private_file_probe_reason.dart';
import '../../../helpers/service_failure_logs.dart';

const _guest = LocalDataIdentity.guest();
// Fixed 32-byte test keys; low entropy so they read as fixtures.
const _key = '1111111111111111111111111111111111111111111111111111111111111111';
const _wrongKey =
    '2222222222222222222222222222222222222222222222222222222222222222';

class _Bootstrap extends SecureStorageService {
  String? value;
  @override
  Future<String?> readPrivateFileBootstrap() async => value;
  @override
  Future<void> writePrivateFileBootstrap(String text) async => value = text;
  @override
  Future<void> deletePrivateFileBootstrap() async => value = null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late AppDatabase database;
  late _Bootstrap bootstrap;
  late LocalDataWorkAdmissionBarrier admission;
  late LocalDataExportOperationBarrier exports;
  late PrivateFileOperationOwner owner;
  late PrivateFileManifest manifest;
  late ManifestPrivateFileStore store;

  PrivateFileBinding binding(String id, int length) => PrivateFileBinding(
    owner: _guest,
    objectId: id,
    revision: 1,
    logicalLength: length,
  );
  PrivateFileEnvelope envelope([String key = _key]) =>
      PrivateFileEnvelope(keys: PrivateFileKeys(readRoot: (_) async => key));
  Future<void> open({
    void Function(PrivateFileWriteStep)? onStep,
    Future<void> Function(RandomAccessFile, List<int>)? append,
    String key = _key,
  }) async {
    database = AppDatabase.forTesting(
      NativeDatabase(File('${root.path}/manifest.sqlite')),
    );
    admission = LocalDataWorkAdmissionBarrier(_guest);
    exports = LocalDataExportOperationBarrier();
    owner = await PrivateFileOperationOwner.acquire(
      identity: _guest,
      admission: admission,
      exports: exports,
      lockDirectory: root,
    );
    manifest = PrivateFileManifest(
      database: database,
      owner: owner,
      bootstrap: bootstrap,
    );
    store = ManifestPrivateFileStore(
      root: root,
      manifest: manifest,
      envelope: envelope(key),
      onWriteStep: onStep,
      appendCiphertext: append == null
          ? null
          : (handle, bytes) => append(handle, bytes),
    );
  }

  Future<void> restart({String key = _key}) async {
    await owner.close();
    await database.close();
    await open(key: key);
  }

  Future<List<int>> read(PrivateFileBinding target) async {
    final lease = await store.readVerified(target);
    try {
      return await lease.read().expand((part) => part).toList();
    } finally {
      await lease.close();
    }
  }

  Future<int> liveCount() async =>
      (await database
              .customSelect(
                "SELECT * FROM private_file_objects WHERE state = 'live'",
              )
              .get())
          .length;

  setUp(() async {
    final base = Directory('build/private-store-tests');
    await base.create(recursive: true);
    root = await base.createTemp('case-');
    bootstrap = _Bootstrap();
    await open();
  });
  tearDown(() async {
    await owner.close();
    await database.close();
    await root.delete(recursive: true);
  });

  test(
    'close joins actual appended bytes through native and SQL publication',
    () async {
      final written = Completer<void>();
      final release = Completer<void>();
      var first = true;
      final held = ManifestPrivateFileStore(
        root: root,
        manifest: manifest,
        envelope: envelope(),
        appendCiphertext: (handle, bytes) async {
          await handle.writeFrom(bytes);
          if (first) {
            first = false;
            written.complete();
            await release.future;
          }
        },
      );
      final target = binding('held-native', 3);
      final putting = held.put(target, Stream.value([1, 2, 3]));
      final settlement = putting.then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      try {
        await written.future;
        final temps = await root
            .list()
            .where((entry) => entry.path.endsWith('.tmp'))
            .toList();
        expect(temps, hasLength(1));
        expect(await File(temps.single.path).length(), greaterThan(0));
        final phase = await database
            .customSelect('SELECT phase FROM private_file_operations')
            .getSingle();
        expect(phase.read<String>('phase'), 'planned');
        var closed = false;
        var drained = false;
        final closing = admission.closeAndWait().then((_) => closed = true);
        final draining = exports.waitForIdle().then((_) => drained = true);
        final probe = await Process.run('dart', [
          'test/fixtures/private_file_lock_child.dart',
          'probe',
          '${root.path}/guest.lock',
        ]);
        expect(probe.exitCode, 73, reason: probeReason(probe));
        expect(closed, isFalse);
        expect(drained, isFalse);
        await expectLater(
          store.remove(target),
          throwsA(isA<PrivateFileException>()),
        );
        release.complete();
        await putting;
        await closing;
        await draining;
        expect(await liveCount(), 1);
        expect(bootstrap.value, isNull);
        final after = await Process.run('dart', [
          'test/fixtures/private_file_lock_child.dart',
          'probe',
          '${root.path}/guest.lock',
        ]);
        expect(after.exitCode, 0, reason: probeReason(after));
      } finally {
        if (!release.isCompleted) release.complete();
        await settlement;
      }
    },
  );

  test(
    'close joins held key read then real encryption and native publication',
    () async {
      final keyRead = Completer<void>();
      final release = Completer<void>();
      final held = ManifestPrivateFileStore(
        root: root,
        manifest: manifest,
        envelope: PrivateFileEnvelope(
          keys: PrivateFileKeys(
            readRoot: (_) async {
              final key = await Future<String>.value(_key);
              keyRead.complete();
              await release.future;
              return key;
            },
          ),
        ),
      );
      final putting = held.put(binding('held-key', 2), Stream.value([8, 9]));
      final settlement = putting.then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      try {
        await keyRead.future;
        var closed = false;
        final closing = admission.closeAndWait().then((_) => closed = true);
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        release.complete();
        await putting;
        await closing;
        expect(await liveCount(), 1);
        expect(bootstrap.value, isNull);
      } finally {
        if (!release.isCompleted) release.complete();
        await settlement;
      }
    },
  );

  for (final step in PrivateFileWriteStep.values) {
    test('crash at ${step.name} recovers only complete bytes', () async {
      final target = binding('crash', 3);
      final crashed = ManifestPrivateFileStore(
        root: root,
        manifest: manifest,
        envelope: envelope(),
        onWriteStep: (seen) {
          if (seen == step) throw const PrivateFileSimulatedCrash();
        },
      );
      await expectLater(
        crashed.put(target, Stream.value([1, 2, 3])),
        throwsA(isA<PrivateFileSimulatedCrash>()),
      );
      await restart();
      await store.recover(_guest);
      if (step == PrivateFileWriteStep.beforeTempWrite) {
        expect(await liveCount(), 0);
      } else {
        expect(await liveCount(), 1);
        expect(await read(target), [1, 2, 3]);
      }
      expect(bootstrap.value, isNull);
      expect(
        root.listSync().where((entry) => entry.path.endsWith('.tmp')),
        isEmpty,
      );
    });
  }

  test('corrupt interrupted temp rolls back and is removed', () async {
    final failureLogs = captureServiceFailureLogs();

    final target = binding('interrupted', 3);
    final crashed = ManifestPrivateFileStore(
      root: root,
      manifest: manifest,
      envelope: envelope(),
      onWriteStep: (step) {
        if (step == PrivateFileWriteStep.afterTempWrite) {
          throw const PrivateFileSimulatedCrash();
        }
      },
    );
    await expectLater(
      crashed.put(target, Stream.value([1, 2, 3])),
      throwsA(isA<PrivateFileSimulatedCrash>()),
    );
    final temp = root.listSync().whereType<File>().singleWhere(
      (entry) => entry.path.endsWith('.tmp'),
    );
    final bytes = await temp.readAsBytes();
    bytes[80] ^= 1;
    await temp.writeAsBytes(bytes, flush: true);
    await restart();
    await store.recover(_guest);
    expect(await liveCount(), 0);
    final aborted = await database
        .customSelect('SELECT phase,failure_code FROM private_file_operations')
        .getSingle();
    expect(aborted.read<String>('phase'), 'aborted');
    expect(
      aborted.read<String>('failure_code'),
      AppErrorCode.privateFileAuthenticationFailed,
    );
    expect(await temp.exists(), isFalse);

    await Future<void>.delayed(Duration.zero);
    expectServiceFailureLog(
      failureLogs,
      event: 'storage.private_read.degraded',
      source: 'private_file_store_impl',
    );
  });

  test('wrong key and changed ciphertext return typed errors', () async {
    final target = binding('auth', 3);
    await store.put(target, Stream.value([1, 2, 3]));
    await restart(key: _wrongKey);
    await expectLater(
      store.readVerified(target),
      throwsA(
        isA<PrivateFileException>().having(
          (error) => error.errorCode,
          'errorCode',
          AppErrorCode.privateFileAuthenticationFailed,
        ),
      ),
    );
    await restart();
    final file = File('${root.path}/guest.auth.1.ucpf');
    final bytes = await file.readAsBytes();
    bytes[80] ^= 1;
    await file.writeAsBytes(bytes, flush: true);
    await expectLater(
      store.readVerified(target),
      throwsA(
        isA<PrivateFileException>().having(
          (error) => error.errorCode,
          'errorCode',
          AppErrorCode.privateFileAuthenticationFailed,
        ),
      ),
    );
  });

  test(
    'failed ciphertext write records a finished abort and clears bootstrap',
    () async {
      final target = binding('disk', 3);
      store = ManifestPrivateFileStore(
        root: root,
        manifest: manifest,
        envelope: envelope(),
        appendCiphertext: (_, _) async =>
            throw const FileSystemException('synthetic low disk'),
      );
      await expectLater(
        store.put(target, Stream.value([1, 2, 3])),
        throwsA(isA<FileSystemException>()),
      );
      expect(await liveCount(), 0);
      final operation = await database
          .customSelect(
            'SELECT phase,failure_code FROM private_file_operations',
          )
          .getSingle();
      expect(operation.read<String>('phase'), 'aborted');
      expect(
        operation.read<String>('failure_code'),
        AppErrorCode.privateFileManifestInvalid,
      );
      expect(bootstrap.value, isNull);
    },
  );

  test(
    'future manifest tags fail with a typed error before reading bytes',
    () async {
      final target = binding('future', 3);
      await store.put(target, Stream.value([1, 2, 3]));
      await database.customStatement(
        "UPDATE private_file_objects SET key_id = 2 WHERE object_id = 'future'",
      );
      await expectLater(
        store.readVerified(target),
        throwsA(
          isA<PrivateFileException>().having(
            (error) => error.errorCode,
            'errorCode',
            AppErrorCode.privateFileKeyUnavailable,
          ),
        ),
      );
      await database.customStatement(
        "UPDATE private_file_objects SET key_id = 1, format_version = 2 WHERE object_id = 'future'",
      );
      await expectLater(
        store.readVerified(target),
        throwsA(
          isA<PrivateFileException>().having(
            (error) => error.errorCode,
            'errorCode',
            AppErrorCode.privateFileFormatUnsupported,
          ),
        ),
      );
    },
  );

  test('failure after publication keeps phase and lets recovery finish', () async {
    final target = binding('published', 3);
    store = ManifestPrivateFileStore(
      root: root,
      manifest: manifest,
      envelope: envelope(),
      onWriteStep: (step) {
        if (step == PrivateFileWriteStep.afterManifestCommit) {
          throw StateError('synthetic postcommit failure');
        }
      },
    );
    await expectLater(
      store.put(target, Stream.value([1, 2, 3])),
      throwsA(isA<StateError>()),
    );
    final failed = await database
        .customSelect(
          "SELECT operation_id,phase,failure_code FROM private_file_operations WHERE kind = 'put' AND target_object_id = 'published'",
        )
        .getSingle();
    expect(failed.read<String>('phase'), 'committed');
    expect(
      failed.read<String>('failure_code'),
      AppErrorCode.privateFileManifestInvalid,
    );
    await restart();
    await store.recover(_guest);
    expect(await read(target), [1, 2, 3]);
    final recovered = await database
        .customSelect(
          "SELECT operation_id,phase,failure_code FROM private_file_operations WHERE kind = 'put' AND target_object_id = 'published'",
        )
        .getSingle();
    expect(
      recovered.read<String>('operation_id'),
      failed.read<String>('operation_id'),
    );
    expect(recovered.read<String>('phase'), 'done');
    expect(
      recovered.read<String>('failure_code'),
      AppErrorCode.privateFileManifestInvalid,
    );
  });

  test(
    'missing key during recovery keeps ciphertext for another attempt',
    () async {
      final target = binding('missingkey', 3);
      final crashed = ManifestPrivateFileStore(
        root: root,
        manifest: manifest,
        envelope: envelope(),
        onWriteStep: (step) {
          if (step == PrivateFileWriteStep.afterTempWrite) {
            throw const PrivateFileSimulatedCrash();
          }
        },
      );
      await expectLater(
        crashed.put(target, Stream.value([1, 2, 3])),
        throwsA(isA<PrivateFileSimulatedCrash>()),
      );
      await restart();
      store = ManifestPrivateFileStore(
        root: root,
        manifest: manifest,
        envelope: PrivateFileEnvelope(
          keys: PrivateFileKeys(readRoot: (_) async => null),
        ),
      );
      await expectLater(
        store.recover(_guest),
        throwsA(
          isA<PrivateFileException>().having(
            (error) => error.errorCode,
            'errorCode',
            AppErrorCode.privateFileKeyUnavailable,
          ),
        ),
      );
      expect(
        root.listSync().where((entry) => entry.path.endsWith('.tmp')),
        hasLength(1),
      );
      await restart();
      await store.recover(_guest);
      expect(await read(target), [1, 2, 3]);
    },
  );

  test('recovery removes bytes left after the delete marker', () async {
    final target = binding('removed', 3);
    await store.put(target, Stream.value([1, 2, 3]));
    await manifest.markRemoved(target);
    final file = File('${root.path}/guest.removed.1.ucpf');
    expect(await file.exists(), isTrue);
    await restart();
    await store.recover(_guest);
    expect(await file.exists(), isFalse);
    expect(await liveCount(), 0);
  });

  test('another live owner cannot recover or take the lock', () async {
    await expectLater(
      PrivateFileOperationOwner.acquire(
        identity: _guest,
        admission: admission,
        exports: exports,
        lockDirectory: root,
      ),
      throwsA(isA<PrivateFileException>()),
    );
    expect(await liveCount(), 0);
  });
  test(
    'default verified read streams beyond the explicit whole-memory codec limit',
    () async {
      const length = 65 * 1024 * 1024;
      final target = binding('stream-above-memory', length);
      Stream<List<int>> source() async* {
        for (
          var offset = 0;
          offset < length;
          offset += PrivateFileEnvelope.chunkBytes
        ) {
          yield Uint8List(PrivateFileEnvelope.chunkBytes)..fillRange(
            0,
            PrivateFileEnvelope.chunkBytes,
            (offset ~/ PrivateFileEnvelope.chunkBytes) % 251,
          );
        }
      }

      final proof = await store.put(target, source());
      final lease = await store.readVerified(target);
      try {
        var delivered = 0;
        final digest = await sha256
            .bind(
              lease.read().map((bytes) {
                delivered += bytes.length;
                expect(
                  bytes.length,
                  lessThanOrEqualTo(PrivateFileEnvelope.chunkBytes),
                );
                return bytes;
              }),
            )
            .single;
        expect(delivered, length);
        expect(digest.toString(), proof.logicalSha256);
      } finally {
        await lease.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'returned verified read retains a real SQL lease that fences native remove',
    () async {
      final target = binding('read-remove-fence', 3);
      await store.put(target, Stream.value([1, 2, 3]));
      final lease = await store.readVerified(target);
      try {
        final rows = await database
            .customSelect(
              "SELECT * FROM private_file_leases WHERE kind = 'consumer' AND state = 'active'",
            )
            .get();
        expect(rows, hasLength(1));
        expect(rows.single.read<String>('process_nonce'), owner.processNonce);
        await expectLater(
          store.remove(target),
          throwsA(
            isA<PrivateFileException>().having(
              (error) => error.errorCode,
              'errorCode',
              AppErrorCode.privateFileManifestInvalid,
            ),
          ),
        );
        expect(await lease.read().expand((bytes) => bytes).toList(), [1, 2, 3]);
      } finally {
        await lease.close();
      }
      await store.remove(target);
      expect(
        await File('${root.path}/guest.read-remove-fence.1.ucpf').exists(),
        isFalse,
      );
    },
  );
}
