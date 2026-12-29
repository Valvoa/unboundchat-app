// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';

import '../../../helpers/departure_erasure_harness.dart';

const _v2 = 'sync_key_material_v2';
const _consent = 'sync_enabled';
const _secure = DepartureErasureHarness.secure;

class _HeldDelete extends TestFlutterSecureStoragePlatform {
  _HeldDelete(super.data, this.target, {required this.fail});

  final String target;
  final bool fail;
  final entered = Completer<void>();
  final release = Completer<void>();
  final writes = <String, List<String>>{};

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) async {
    if (key == target) {
      if (!entered.isCompleted) {
        entered.complete();
        await release.future;
      }
      if (fail) throw TimeoutException('synthetic platform failure');
    }
    await super.delete(key: key, options: options);
  }

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) {
    (writes[key] ??= []).add(value);
    return super.write(key: key, value: value, options: options);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final h = DepartureErasureHarness();
  setUp(() async {
    final platform = FlutterSecureStoragePlatform.instance;
    addTearDown(() => FlutterSecureStoragePlatform.instance = platform);
    await h.setUp();
    h.attachFollower();
  });
  tearDown(h.tearDown);

  String physical(LocalDataIdentity identity, String key) =>
      SecureStorageService(
        localDataIdentity: identity,
      ).physicalKeyForTesting(key);

  SyncEncryptionService encryption(LocalDataIdentity identity) {
    final provider =
        NotifierProvider<SyncEncryptionService, SyncEncryptionState>(
          () => SyncEncryptionService(
            secureStorage: SecureStorageService(localDataIdentity: identity),
            argon2idParameters: const Argon2idParameters(
              memoryKiB: 64,
              iterations: 1,
              parallelism: 1,
            ),
          ),
        );
    return h.container.read(provider.notifier);
  }

  Future<void> persist(LocalDataIdentity identity) => encryption(
    identity,
  ).initializeWithPassphrase('fresh synthetic passphrase', Uint8List(32));

  Future<void> withDeparture(
    String logicalKey,
    Future<void> Function(_HeldDelete, Future<void>) exercise, {
    bool fail = false,
  }) async {
    final key = physical(h.account, logicalKey);
    await _secure.write(key: key, value: 'old');
    final backend = _HeldDelete(await _secure.readAll(), key, fail: fail);
    FlutterSecureStoragePlatform.instance = backend;
    final departure = h.authService().signOut();
    final settled = expectLater(
      departure,
      fail
          ? throwsA(
              isA<SecureStorageException>().having(
                (error) => error.cause,
                'cause',
                isA<TimeoutException>(),
              ),
            )
          : completes,
    );
    try {
      await backend.entered.future.timeout(const Duration(seconds: 15));
      await h.whenReadyOn(DepartureErasureHarness.guest);
      expect(await _secure.read(key: key), 'old');
      await exercise(backend, departure);
    } finally {
      if (!backend.release.isCompleted) backend.release.complete();
      await settled;
    }
  }

  Future<void> returnToAccount() async {
    final ready = h.whenReadyOn(h.account);
    h.signInAs(h.account);
    await ready;
  }

  Future<int> writeDuringDelete(_HeldDelete backend) async {
    final derived = Completer<void>();
    AppLogger.instance.installSessionSink((line) {
      h.logs.add(line);
      if (line.contains('event=${LogEvents.syncKeyDerivationOk.id}') &&
          line.contains('method=argon2id') &&
          !derived.isCompleted) {
        derived.complete();
      }
    });
    final fresh = persist(h.account);
    try {
      await Future.any([
        derived.future,
        fresh,
      ]).timeout(const Duration(seconds: 15));
      // The derivation returned from its isolate. Drain the writer's remaining
      // microtasks through admission and any unblocked platform dispatch.
      await Future<void>.delayed(Duration.zero);
      expect(derived.isCompleted, isTrue);
      return backend.writes[backend.target]?.length ?? 0;
    } finally {
      backend.release.complete();
      await fresh;
      AppLogger.instance.installSessionSink(h.logs.add);
    }
  }

  test(
    'returned account keeps fresh sync keys after an old handle delete',
    () async {
      await withDeparture(_v2, (backend, departure) async {
        await returnToAccount();
        await writeDuringDelete(backend);
        await departure;
        final fresh = backend.writes[backend.target]!.single;
        expect(fresh, isNot('old'));
        expect(await _secure.read(key: backend.target), fresh);
        for (final key in ['sync_derived_key', 'sync_key_salt']) {
          final slot = physical(h.account, key);
          expect(await _secure.read(key: slot), backend.writes[slot]!.single);
        }
      });
    },
  );

  test(
    'caller timeout keeps namespace blocked until backend settlement',
    () async {
      final starts = <int>[];
      for (final fail in [false, true]) {
        await withDeparture(_v2, (backend, departure) async {
          await expectLater(
            departure.timeout(Duration.zero),
            throwsA(isA<TimeoutException>()),
          );
          await returnToAccount();
          for (final identity in [h.other, DepartureErasureHarness.guest]) {
            await persist(identity);
            expect(backend.writes[physical(identity, _v2)], hasLength(1));
          }
          expect(await _secure.read(key: backend.target), 'old');
          starts.add(await writeDuringDelete(backend));
          expect(backend.writes[backend.target], hasLength(1));
        }, fail: fail);
      }
      expect(starts.first, 0, reason: 'backend completed with a value');
      expect(starts.last, 0, reason: 'backend completed with an error');
      expect(h.logs, contains(contains(LogEvents.syncKeyMutationDegraded.id)));
    },
  );

  test('returned account keeps fresh consent after an old clear', () async {
    await withDeparture(_consent, (backend, departure) async {
      await returnToAccount();
      final fresh = h.authService().setSyncEnabled(true);
      try {
        await Future<void>.delayed(Duration.zero);
      } finally {
        backend.release.complete();
        await fresh;
      }
      await departure;
      expect(backend.writes[backend.target], ['true']);
      expect(await _secure.read(key: backend.target), 'true');
    });
  });
}
