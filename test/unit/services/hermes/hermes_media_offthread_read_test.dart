// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/hermes/hermes_media_cipher_isolate.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

/// Read by a job the production runner dispatches. Top-level state is
/// per-isolate, so a worker never observes what this isolate wrote here.
int _isolateProbe = 1;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late AppDatabase db;
  late HermesMediaVaultPort vault;
  late LocalDataIdentity identity;
  var current = true;
  var storedKey = '12' * 32;
  const version = HermesMediaAssetVersion(
    '11111111-1111-4111-8111-111111111111',
    1,
  );
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  // Two full records plus a partial one, so the single-pass decoder is
  // exercised across record boundaries rather than on one short buffer.
  final payload = Uint8List.fromList([
    for (var i = 0; i < 600 * 1024; i++) (i * 31 + (i >> 9)) & 0xff,
  ]);

  HermesMediaStoreIntent intent(int size) => HermesMediaStoreIntent(
    version: version,
    direction: HermesMessageDirection.outbound,
    kind: HermesMediaKind.document,
    mimeType: 'text/plain',
    displayName: 'Synthetic',
    size: size,
  );

  Stream<List<int>> chunks(List<int> bytes) async* {
    for (var i = 0; i < bytes.length; i += 65536) {
      yield bytes.sublist(
        i,
        i + 65536 < bytes.length ? i + 65536 : bytes.length,
      );
    }
  }

  Future<void> store(Uint8List bytes) async {
    final writer = await vault.beginStore(intent(bytes.length));
    await writer.write(chunks(bytes));
    await writer.close();
  }

  File storedFile() => Directory(root.path)
      .listSync(recursive: true)
      .whereType<File>()
      .firstWhere((file) => file.path.endsWith('.uhm'));

  setUp(() async {
    root = await Directory.systemTemp.createTemp('hermes-offthread-');
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _Paths(root.path);
    identity = LocalDataIdentity.authenticated('synthetic-media-account');
    db = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: identity,
    );
    current = true;
    storedKey = '12' * 32;
    vault = DriftHermesMessengerRepository(db).createMediaVault(
      identity: identity,
      admission: LocalDataWorkAdmissionBarrier(identity),
      exports: LocalDataExportOperationBarrier(),
      isCurrent: () => current,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async => call.method == 'read' ? storedKey : null,
        );
  });

  tearDown(() async {
    resetHermesMediaCipherRunnerForTesting();
    await db.close();
    await HermesMediaVault.releaseClosedPartition(identity);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    AppDirectories.clearCache();
    await root.delete(recursive: true);
  });

  test('an off-thread read returns exactly what the vault stored', () async {
    await store(payload);
    expect(await vault.readVerifiedBytes(version), payload);
  });

  test('a flipped ciphertext byte fails the same integrity check', () async {
    await store(payload);
    final file = storedFile();
    final bytes = await file.readAsBytes();
    // Inside the first record's ciphertext: header (64) + record prefix (16).
    bytes[100] ^= 0x01;
    await file.writeAsBytes(bytes, flush: true);
    await expectLater(
      vault.readVerifiedBytes(version),
      throwsA(isA<FormatException>()),
    );
  });

  test('a different device key yields an error and no bytes', () async {
    await store(payload);
    storedKey = '34' * 32;
    await expectLater(
      vault.readVerifiedBytes(version),
      throwsA(isA<FormatException>()),
    );
  });

  test('the cipher is dispatched through the runner, never inline', () async {
    await store(payload);
    var dispatched = 0;
    hermesMediaCipherRunnerForTesting = <R>(job) async {
      dispatched++;
      return await job();
    };
    final bytes = await vault.readVerifiedBytes(version);
    expect(bytes, payload);
    // An inline decrypt would satisfy the round trip above with zero
    // dispatches; this is the assertion that only the seam can pass.
    expect(dispatched, 1);
  });

  test('the production runner runs its job on another isolate', () async {
    _isolateProbe = 7;
    // A worker starts with a fresh copy of this library's top-level state.
    expect(await runHermesMediaCipher(() => _isolateProbe), 1);
    expect(_isolateProbe, 7);
  });

  test(
    'an abandoned read settles quietly and leaves the vault usable',
    () async {
      await store(payload);
      final gate = Completer<void>();
      hermesMediaCipherRunnerForTesting = <R>(job) async {
        await gate.future;
        return await job();
      };
      Object? failure;
      var completed = false;
      // The disposed widget drops its future; nothing else observes it. The
      // test keeps a handle only to know when the read has settled: the read
      // does real file I/O, so draining the event queue is not a bound on it
      // and failed under a loaded runner.
      final settled = vault
          .readVerifiedBytes(version)
          .then(
            (_) => completed = true,
            onError: (Object error) => failure = error,
          );
      await pumpEventQueue();
      gate.complete();
      await settled.timeout(const Duration(seconds: 30));
      expect(failure, isNull);
      expect(completed, isTrue);

      resetHermesMediaCipherRunnerForTesting();
      expect(await vault.readVerifiedBytes(version), payload);
      // A leaked hold would keep this from ever settling.
      await vault.quiesce().timeout(const Duration(seconds: 10));
    },
  );

  test('a vault swap mid-read yields no bytes from the old vault', () async {
    await store(payload);
    final gate = Completer<void>();
    hermesMediaCipherRunnerForTesting = <R>(job) async {
      await gate.future;
      return await job();
    };
    final pending = vault.readVerifiedBytes(version);
    current = false;
    gate.complete();
    await expectLater(pending, throwsA(isA<StateError>()));
  });
}
