// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/departed_account_erasure.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/storage/shared_secure_storage.dart';
import 'package:unboundchat/features/onboarding/data/onboarding_admission_provider.dart';
import 'package:unboundchat/services/byoc/boot_admission_providers.dart';
import 'package:unboundchat/services/e2e/device_key_headless.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/e2e/protocol/secure_protocol_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  readFaultTests();

  DeviceKeyStore store({DateTime Function()? now}) =>
      DeviceKeyStore(identity: const LocalDataIdentity.guest(), now: now);

  test('device keys are created once and reloaded identically', () async {
    final first = await store().loadOrCreate();
    final second = await store().loadOrCreate();
    expect(second.signingKey.bytes, first.signingKey.bytes);
    expect(second.encryptionKey.bytes, first.encryptionKey.bytes);
    expect(second.ownerKey, isNull);
  });

  test('concurrent handles create just one device identity', () async {
    final results = await Future.wait([
      for (var i = 0; i < 10; i++) store().loadOrCreate(),
    ]);
    for (final result in results) {
      expect(result.signingKey, results.first.signingKey);
      expect(result.encryptionKey, results.first.encryptionKey);
    }
  });

  test(
    'fingerprints are stable, role-bound and differ for other keys',
    () async {
      final key = SimplePublicKey(
        List.generate(32, (i) => i),
        type: KeyPairType.ed25519,
      );
      final display = await deviceKeyFingerprint(key, DeviceKeyRole.signing);
      // Independently calculated with Python hashlib, not this implementation.
      expect(
        display,
        '09200 22402 98445 41310 18021 51339 '
        '92959 61405 40848 30289 43949 89657',
      );
      expect(await deviceKeyFingerprint(key, DeviceKeyRole.signing), display);
      expect(
        await deviceKeyFingerprint(key, DeviceKeyRole.owner),
        isNot(display),
      );
      final other = await Ed25519().newKeyPair();
      expect(
        await deviceKeyFingerprint(
          await other.extractPublicKey(),
          DeviceKeyRole.signing,
        ),
        isNot(display),
      );
      expect(display.split(' '), hasLength(12));
      expect(display, matches(RegExp(r'^\d{5}( \d{5}){11}$')));
    },
  );

  test(
    'signing and owner keys are independent and verify after reload',
    () async {
      final device = store();
      final keys = await device.loadOrCreate(createOwnerKey: true);
      final reloaded = await store().loadOrCreate(createOwnerKey: true);
      expect(reloaded.ownerKey, keys.ownerKey);
      expect(reloaded.ownerKey, isNot(keys.signingKey));
      final signature = await store().sign([1, 2, 3]);
      expect(signature.publicKey, keys.signingKey);
      expect(await store().verify([1, 2, 3], signature), isTrue);
      expect(await store().verify([1, 2, 4], signature), isFalse);
      final owner = await device.sign([1, 2, 3], owner: true);
      expect(owner.publicKey, keys.ownerKey);
      expect(await device.verify([1, 2, 3], owner), isTrue);
      final payload =
          jsonDecode(
                utf8.decode(base64Url.decode(keys.qrPayload.split(':').last)),
              )
              as Map;
      expect(payload.keys.toSet(), {'v', 'signing', 'encryption', 'owner'});
      expect(payload['signing'], base64UrlEncode(keys.signingKey.bytes));
      expect(await const FlutterSecureStorage().readAll(), hasLength(1));
    },
  );

  test('X25519 produces the same shared secret for both devices', () async {
    final a = store();
    final b = DeviceKeyStore(identity: LocalDataIdentity.authenticated('b'));
    final ap = await a.loadOrCreate();
    final bp = await b.loadOrCreate();
    expect(
      await (await a.agree(bp.encryptionKey)).extractBytes(),
      await (await b.agree(ap.encryptionKey)).extractBytes(),
    );
    await expectLater(
      a.agree(SimplePublicKey(List.filled(32, 0), type: KeyPairType.x25519)),
      throwsStateError,
    );
  });

  test(
    'rotation keeps old encryption during grace and drops it at expiry',
    () async {
      var now = DateTime.utc(2026, 10, 20);
      final a = store(now: () => now);
      final old = await a.loadOrCreate(createOwnerKey: true);
      final peer = await X25519().newKeyPair();
      final peerPublic = await peer.extractPublicKey();
      final before = await (await a.agree(peerPublic)).extractBytes();
      final current = await a.rotateEncryptionKey(
        gracePeriod: const Duration(minutes: 5),
      );
      expect(current.encryptionKey, isNot(old.encryptionKey));
      expect(current.signingKey, old.signingKey);
      expect(current.ownerKey, old.ownerKey);
      final reopened = store(now: () => now);
      expect(
        await (await reopened.agree(
          peerPublic,
          localEncryptionKey: old.encryptionKey,
        )).extractBytes(),
        before,
      );
      expect(
        await (await reopened.agree(peerPublic)).extractBytes(),
        await (await X25519().sharedSecretKey(
          keyPair: peer,
          remotePublicKey: current.encryptionKey,
        )).extractBytes(),
      );
      await expectLater(reopened.rotateEncryptionKey(), throwsStateError);
      now = now.add(const Duration(minutes: 5));
      final reader = DeviceKeyStore.reader(
        identity: const LocalDataIdentity.guest(),
        now: () => now,
      );
      await expectLater(
        reader.agree(peerPublic, localEncryptionKey: old.encryptionKey),
        throwsStateError,
      );
      await reopened.purgeExpiredEncryptionKey();
      final persisted =
          (await const FlutterSecureStorage().readAll()).values.single;
      expect(jsonDecode(persisted), isNot(contains('previous')));
      await expectLater(
        reopened.agree(peerPublic, localEncryptionKey: old.encryptionKey),
        throwsStateError,
      );
      await reopened.rotateEncryptionKey();
    },
  );

  test('rotation rejects zero and unbounded grace periods', () async {
    final device = store();
    await device.loadOrCreate();
    for (final grace in [Duration.zero, const Duration(days: 8)]) {
      await expectLater(
        device.rotateEncryptionKey(gracePeriod: grace),
        throwsStateError,
      );
    }
  });

  test('wipe removes all keys and retained handles lose access', () async {
    final owner = LocalDataIdentity.authenticated('owner');
    DeviceKeyStore ownerStore() => DeviceKeyStore(identity: owner);
    final device = ownerStore();
    final first = await device.loadOrCreate(createOwnerKey: true);
    await device.rotateEncryptionKey();
    final otherIdentity = LocalDataIdentity.authenticated('other');
    final other = DeviceKeyStore(identity: otherIdentity);
    final otherKeys = await other.loadOrCreate();
    final guestKeys = await store().loadOrCreate();
    await device.wipe(DepartedAccountErasure.explicitSignOut(owner));
    await expectLater(device.publicKeys(), throwsStateError);
    await expectLater(device.sign([1]), throwsStateError);
    await expectLater(device.sign([1], owner: true), throwsStateError);
    expect(
      await other.publicKeys().then((keys) => keys.signingKey),
      otherKeys.signingKey,
    );
    expect(
      await store().publicKeys().then((keys) => keys.signingKey),
      guestKeys.signingKey,
    );
    final recreated = await ownerStore().loadOrCreate();
    expect(recreated.signingKey, isNot(first.signingKey));
    expect(recreated.encryptionKey, isNot(first.encryptionKey));
    expect(recreated.ownerKey, isNull);
    await DeviceKeyStore.eraseDepartedAccount(
      DepartedAccountErasure.signOutEverywhere(owner),
    );
    await other.wipe(DepartedAccountErasure.accountDeletion(otherIdentity));
    expect((await const FlutterSecureStorage().readAll()).keys, [
      'e2e_device_keys_v1',
    ]);
  });

  test('wipe refuses an authority for another account', () async {
    final owner = LocalDataIdentity.authenticated('owner');
    final other = LocalDataIdentity.authenticated('other');
    await DeviceKeyStore(identity: owner).loadOrCreate();
    final before = await const FlutterSecureStorage().readAll();
    await expectLater(
      DeviceKeyStore(
        identity: owner,
      ).wipe(DepartedAccountErasure.explicitSignOut(other)),
      throwsStateError,
    );
    expect(await const FlutterSecureStorage().readAll(), before);
  });

  test('Guest has no departure, so no authority can name it', () {
    const guest = LocalDataIdentity.guest();
    expect(
      () => DepartedAccountErasure.explicitSignOut(guest),
      throwsStateError,
    );
    expect(
      () => DepartedAccountErasure.signOutEverywhere(guest),
      throwsStateError,
    );
    expect(
      () => DepartedAccountErasure.accountDeletion(guest),
      throwsStateError,
    );
  });

  test(
    'background engine opens and signs without UI or creating authority',
    () async {
      await expectLater(
        openHeadlessDeviceKeyStore(identity: const LocalDataIdentity.guest()),
        throwsStateError,
      );
      final keys = await store().loadOrCreate();
      final before = await const FlutterSecureStorage().readAll();
      final headless = await openHeadlessDeviceKeyStore(
        identity: const LocalDataIdentity.guest(),
      );
      expect((await headless.publicKeys()).signingKey, keys.signingKey);
      expect(await headless.verify([1], await headless.sign([1])), isTrue);
      final peer = await X25519().newKeyPair();
      final peerPublic = await peer.extractPublicKey();
      expect(
        await (await headless.agree(peerPublic)).extractBytes(),
        await (await X25519().sharedSecretKey(
          keyPair: peer,
          remotePublicKey: keys.encryptionKey,
        )).extractBytes(),
      );
      await expectLater(headless.loadOrCreate(), throwsStateError);
      await expectLater(headless.rotateEncryptionKey(), throwsStateError);
      expect(await const FlutterSecureStorage().readAll(), before);
    },
  );

  test('a background engine cannot wipe, even with an authority', () async {
    final owner = LocalDataIdentity.authenticated('owner');
    await DeviceKeyStore(identity: owner).loadOrCreate();
    final before = await const FlutterSecureStorage().readAll();
    final headless = await openHeadlessDeviceKeyStore(identity: owner);
    await expectLater(
      headless.wipe(DepartedAccountErasure.explicitSignOut(owner)),
      throwsStateError,
    );
    expect(await const FlutterSecureStorage().readAll(), before);
  });

  test('platform storage options forbid prompts and Apple sync/migration', () {
    const storage = DeviceKeyStore.platformStorage;
    for (final options in [storage.iOptions, storage.mOptions]) {
      expect(
        options.accessibility,
        KeychainAccessibility.first_unlock_this_device,
      );
      expect(options.synchronizable, isFalse);
      expect(options.authenticationUIBehavior, isNull);
      expect(options.accessControlFlags, isEmpty);
    }
    final android = storage.aOptions.toMap();
    expect(android['resetOnError'], 'false');
    expect(android['enforceBiometrics'], 'false');
    expect(
      android['keyCipherAlgorithm'],
      'RSA_ECB_OAEPwithSHA_256andMGF1Padding',
    );
    expect(android['storageCipherAlgorithm'], 'AES_GCM_NoPadding');
    expect(android['migrateWithBackup'], 'false');
    expect(storage.mOptions.toMap()['usesDataProtectionKeychain'], 'true');
    expect(storage.wOptions.toMap()['useBackwardCompatibility'], 'true');
    expect(storage.lOptions.toMap(), const LinuxOptions().toMap());
  });

  test(
    'key record stays out of the API-key backup and settings-sync snapshot',
    () async {
      await store().loadOrCreate(createOwnerKey: true);
      await store().rotateEncryptionKey();
      final record =
          (await const FlutterSecureStorage().readAll()).values.single;
      final snapshot = await SecureStorageService().exportAllApiKeys();
      expect(snapshot, isEmpty);
      expect(jsonEncode(snapshot), isNot(contains(record)));
    },
  );

  test(
    'corrupt records fail closed rather than silently replacing identity',
    () async {
      await const FlutterSecureStorage().write(
        key: 'e2e_device_keys_v1',
        value: 'private-canary-invalid-record',
      );
      await expectLater(store().loadOrCreate(), throwsStateError);
      expect(
        await const FlutterSecureStorage().read(key: 'e2e_device_keys_v1'),
        'private-canary-invalid-record',
      );
    },
  );

  test(
    'platform errors never expose a private record or nested cause',
    () async {
      final device = DeviceKeyStore(
        identity: const LocalDataIdentity.guest(),
        storage: _FaultStorage(),
      );
      try {
        await device.loadOrCreate();
        fail('Must refuse a failed storage read');
      } on DeviceKeyStoreException catch (error) {
        expect(error.toString(), isNot(contains('private-canary')));
        expect(error.errorCode, 'secure_storage_failure_unclassified');
      }
    },
  );

  const marker = 'obviously fake device record marker';
  for (final (fixture, reason, code, outcome)
      in <(Map<String, String>, DeviceKeyReadFailure, String, String)>[
        (
          _ReadFailureMap(
            PlatformException(code: 'fake_read_failure', message: marker),
          ),
          DeviceKeyReadFailure.readFailed,
          AppErrorCode.secureStorageReadFailed,
          'failed',
        ),
        (
          _ReadFailureMap(TimeoutException(marker)),
          DeviceKeyReadFailure.readTimedOut,
          AppErrorCode.secureStorageReadTimedOut,
          'timed_out',
        ),
        (
          {'e2e_device_keys_v1': marker},
          DeviceKeyReadFailure.recordInvalid,
          AppErrorCode.deviceKeyRecordInvalid,
          'ok',
        ),
        (
          {
            'e2e_device_keys_v1': jsonEncode({'v': 99, 'fixture': marker}),
          },
          DeviceKeyReadFailure.versionUnsupported,
          AppErrorCode.deviceKeyVersionUnsupported,
          'ok',
        ),
      ]) {
    test('serial key load preserves ${reason.name} without payload', () async {
      FlutterSecureStorage.setMockInitialValues(fixture);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      final device = fixture is _ReadFailureMap
          ? DeviceKeyStore(
              identity: const LocalDataIdentity.guest(),
              storage: SharedSecureStorage(
                iOptions: DeviceKeyStore.platformStorage.iOptions,
                mOptions: DeviceKeyStore.platformStorage.mOptions,
              ),
            )
          : store();
      await expectLater(
        device.loadOrCreate(),
        throwsA(
          isA<DeviceKeyStoreException>()
              .having((error) => error.readFailure, 'read failure', reason)
              .having((error) => error.errorCode, 'diagnostic code', code)
              .having(
                (error) => '$error',
                'safe text',
                isNot(contains(marker)),
              ),
        ),
      );
      final receipt = logs.singleWhere(
        (line) => line.contains('event=storage.secure_storage_read.$outcome'),
      );
      if (outcome != 'ok') expect(receipt, contains('errorCode=$code'));
      expect(logs.join('\n'), isNot(contains(marker)));
    });
  }

  final fakeSeed = base64Encode(List<int>.filled(32, 0));
  for (final (label, fields) in <(String, Map<String, Object>)>[
    ('wrong field type', {'signing': 17}),
    ('bad base64', {'signing': marker}),
    (
      'short seed',
      {
        'encryption': base64Encode([0]),
      },
    ),
    ('invalid expiry', {'previous': fakeSeed, 'expires': marker}),
    ('missing expiry', {'previous': fakeSeed}),
  ]) {
    test('a record with $label stays classified as invalid', () async {
      FlutterSecureStorage.setMockInitialValues({
        'e2e_device_keys_v1': jsonEncode({
          'v': 1,
          'signing': fakeSeed,
          'encryption': fakeSeed,
          ...fields,
        }),
      });
      await expectLater(
        store().loadOrCreate(),
        throwsA(
          isA<DeviceKeyStoreException>().having(
            (error) => error.errorCode,
            'diagnostic code',
            AppErrorCode.deviceKeyRecordInvalid,
          ),
        ),
      );
    });
  }

  for (final onRead in [true, false]) {
    test('a programming error during ${onRead ? 'read' : 'key derivation'} '
        'is sanitized and does not enable Retry', () async {
      if (onRead) {
        FlutterSecureStorage.setMockInitialValues(
          _ReadFailureMap(StateError(marker)),
        );
      } else {
        final original = Cryptography.instance;
        addTearDown(() {
          Cryptography.instance = original;
        });
        Cryptography.instance = _FailingCryptography(StateError(marker));
        // Structurally valid fake seed bytes. The fake throws before use.
        FlutterSecureStorage.setMockInitialValues({
          'e2e_device_keys_v1': jsonEncode({
            'v': 1,
            'signing': fakeSeed,
            'encryption': fakeSeed,
          }),
        });
      }
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      final device = onRead
          ? DeviceKeyStore(
              identity: const LocalDataIdentity.guest(),
              storage: SharedSecureStorage(
                iOptions: DeviceKeyStore.platformStorage.iOptions,
                mOptions: DeviceKeyStore.platformStorage.mOptions,
              ),
            )
          : store();
      final admission = await device.loadOrCreate().then<AsyncValue<bool>>(
        (_) => const AsyncData(true),
        onError: (Object error, StackTrace stack) =>
            AsyncError<bool>(error, stack),
      );
      expect(
        admission.error,
        isA<DeviceKeyStoreException>()
            .having((error) => error.readFailure, 'read failure', isNull)
            .having(
              (error) => error.errorCode,
              'diagnostic code',
              AppErrorCode.secureStorageFailureUnclassified,
            )
            .having((error) => '$error', 'safe text', isNot(contains(marker))),
      );
      final container = ProviderContainer.test(
        overrides: [
          onboardingManualAdmissionProvider.overrideWithValue(admission),
        ],
      );
      expect(
        container.read(onboardingAdmissionProblemProvider)?.kind,
        OnboardingAdmissionFailure.other,
      );
      await container.read(onboardingAdmissionRetryProvider.notifier).retry();
      expect(container.exists(bootAdmissionKeyAvailableProvider), isFalse);
      final readOutcome = onRead ? 'failed' : 'ok';
      expect(
        logs,
        contains(contains('event=storage.secure_storage_read.$readOutcome')),
      );
      expect(logs.join('\n'), isNot(contains(marker)));
    });
  }

  test('a null read still creates and persists the normal identity', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    const storage = FlutterSecureStorage();
    expect(await storage.read(key: 'e2e_device_keys_v1'), isNull);
    final created = await store().loadOrCreate();
    expect((await store().publicKeys()).signingKey, created.signingKey);
    expect(logs.join('\n'), contains('event=storage.secure_storage_read.ok'));
    expect(logs.join('\n'), isNot(contains(marker)));
  });
}

void readFaultTests() {
  const guest = LocalDataIdentity.guest();
  const backend = FlutterSecureStorage();
  final unavailable = throwsA(isA<DeviceKeyStoreException>());

  _WindowsStorageMap lockableWindowsStore() {
    final map = _WindowsStorageMap();
    FlutterSecureStorage.setMockInitialValues(map);
    SharedSecureStorage.debugIsWindowsOverride = true;
    SharedSecureStorage.debugOpenWindowsStoreOverride = map.open;
    addTearDown(() {
      SharedSecureStorage.debugIsWindowsOverride = null;
      SharedSecureStorage.debugOpenWindowsStoreOverride = null;
    });
    return map;
  }

  test('protocol and device erasure refuse a locked Windows store', () async {
    final map = lockableWindowsStore();
    const storage = SharedSecureStorage.standard;
    final account = LocalDataIdentity.authenticated('departed-account');
    final device = DeviceKeyStore(identity: account, storage: storage);
    final erasure = DepartedAccountErasure.explicitSignOut(account);
    await device.loadOrCreate();
    final key = map.keys.single;
    final protocolKey = 'unboundchat.${account.namespace}.e2e_v1.fixture.state';
    await storage.write(key: protocolKey, value: 'synthetic protocol record');

    map.locked = true;
    await expectLater(
      SecureProtocolStore.wipeIdentity(account, storage),
      throwsException,
    );
    await expectLater(device.wipe(erasure), unavailable);
    map.locked = false;
    expect(await storage.read(key: key), isNotNull);
    expect(await storage.read(key: protocolKey), isNotNull);

    await device.wipe(erasure);
    expect(await storage.read(key: key), isNull);
    expect(await storage.read(key: protocolKey), isNull);
  });

  test(
    'locked Windows wipe readback latches the device fault until retry',
    () async {
      final map = lockableWindowsStore();
      const storage = SharedSecureStorage.standard;
      final account = LocalDataIdentity.authenticated('departed-account');
      final device = DeviceKeyStore(identity: account, storage: storage);
      final erasure = DepartedAccountErasure.explicitSignOut(account);
      await device.loadOrCreate();
      final key = map.keys.single;

      map.lockOnDelete = true;
      await expectLater(device.wipe(erasure), unavailable);
      map.locked = false;
      expect(await storage.read(key: key), isNotNull);
      // The latched fault refuses to treat a later absence as a fresh store.
      final record = map.remove(key)!;
      await expectLater(device.loadOrCreate(), unavailable);
      map[key] = record;

      await device.wipe(erasure);
      expect(await storage.read(key: key), isNull);
      await device.loadOrCreate();
      expect(await storage.read(key: key), isNotNull);
    },
  );

  test(
    'queued and fresh handles share a guard for the same adapter and slot',
    () async {
      final started = Completer<void>();
      final firstRead = Completer<String?>();
      final storage = _FaultStorage.scripted((key) {
        if (!started.isCompleted) {
          started.complete();
          return firstRead.future;
        }
        return backend.read(key: key);
      });
      final first = DeviceKeyStore(identity: guest, storage: storage);
      final failing = expectLater(first.loadOrCreate(), unavailable);
      await started.future;
      final queued = DeviceKeyStore(identity: guest, storage: storage);
      final waiting = expectLater(queued.loadOrCreate(), unavailable);
      firstRead.completeError(TimeoutException('test read'));
      await failing;
      await waiting;
      expect((storage.writes, storage.deletes), (0, 0));
      final fresh = DeviceKeyStore(identity: guest, storage: storage);
      await expectLater(fresh.loadOrCreate(), unavailable);
      expect((storage.writes, storage.deletes), (0, 0));
      expect(await backend.readAll(), isEmpty);

      final otherAccount = DeviceKeyStore(
        identity: LocalDataIdentity.authenticated('other-account'),
        storage: storage,
      );
      final accountKeys = await otherAccount.loadOrCreate();
      expect(
        (await otherAccount.publicKeys()).signingKey,
        accountKeys.signingKey,
      );
      final otherAdapter = DeviceKeyStore(
        identity: guest,
        storage: _FaultStorage.scripted((key) => backend.read(key: key)),
      );
      expect((await otherAdapter.loadOrCreate()).ownerKey, isNull);
    },
  );

  test(
    'a platform read failure blocks absence and preserves the restored identity',
    () async {
      const slot = 'e2e_device_keys_v1';
      final original = await DeviceKeyStore(
        identity: guest,
        storage: backend,
      ).loadOrCreate(createOwnerKey: true);
      final originalRecord = await backend.read(key: slot);
      var failNextRead = true;
      String? returnedRecord;
      final storage = _FaultStorage.scripted((key) {
        if (failNextRead) {
          failNextRead = false;
          throw PlatformException(code: 'test_read_failure');
        }
        return returnedRecord;
      });
      final writer = DeviceKeyStore(identity: guest, storage: storage);
      final readFailed = throwsA(
        isA<DeviceKeyStoreException>().having(
          (error) => error.readFailure,
          'read failure',
          DeviceKeyReadFailure.readFailed,
        ),
      );

      await expectLater(writer.loadOrCreate(), readFailed);
      final fresh = DeviceKeyStore(identity: guest, storage: storage);
      await expectLater(fresh.loadOrCreate(), readFailed);
      expect((storage.writes, storage.deletes), (0, 0));
      expect(await backend.read(key: slot), originalRecord);

      returnedRecord = originalRecord;
      final recovered = await fresh.loadOrCreate();
      expect(recovered.signingKey, original.signingKey);
      expect(recovered.encryptionKey, original.encryptionKey);
      expect(recovered.ownerKey, original.ownerKey);
      expect((storage.writes, storage.deletes), (0, 0));
    },
  );

  test('a post-write readback fault blocks a later absent read', () async {
    var reads = 0;
    final storage = _FaultStorage.scripted((key) {
      if (++reads == 2) throw TimeoutException('test readback');
      return backend.read(key: key);
    });
    final writer = DeviceKeyStore(identity: guest, storage: storage);
    await expectLater(writer.loadOrCreate(), unavailable);
    expect((storage.writes, storage.deletes), (1, 0));
    final persistedSlot = (await backend.readAll()).keys.single;
    await backend.delete(key: persistedSlot);
    await expectLater(writer.loadOrCreate(), unavailable);
    expect((storage.writes, storage.deletes), (1, 0));
    expect(await backend.readAll(), isEmpty);
  });

  for (final hasOwner in [false, true]) {
    test(
      'owner access after a read fault requires existing owner: $hasOwner',
      () async {
        var failNextRead = false;
        final storage = _FaultStorage.scripted((key) {
          if (failNextRead) {
            failNextRead = false;
            throw const FormatException('test backend fault');
          }
          return backend.read(key: key);
        });
        final writer = DeviceKeyStore(identity: guest, storage: storage);
        final original = await writer.loadOrCreate(createOwnerKey: hasOwner);
        failNextRead = true;
        await expectLater(writer.publicKeys(), unavailable);
        expect((storage.writes, storage.deletes), (1, 0));
        final owner = writer.loadOrCreate(createOwnerKey: true);
        if (hasOwner) {
          expect((await owner).ownerKey, original.ownerKey);
        } else {
          await expectLater(owner, unavailable);
          expect((await writer.publicKeys()).ownerKey, isNull);
        }
        expect((storage.writes, storage.deletes), (1, 0));
        await expectLater(writer.rotateEncryptionKey(), unavailable);
        expect(
          (await writer.publicKeys()).encryptionKey,
          original.encryptionKey,
        );
        expect((storage.writes, storage.deletes), (1, 0));
      },
    );
  }

  test(
    'verified erasure lets a queued bootstrap create one replacement',
    () async {
      final account = LocalDataIdentity.authenticated('departed-account');
      final verificationStarted = Completer<void>();
      final finishVerification = Completer<void>();
      var failNextRead = false;
      var verifyWipe = false;
      final storage = _FaultStorage.scripted((key) async {
        if (failNextRead) {
          failNextRead = false;
          throw TimeoutException('test read');
        }
        if (verifyWipe) {
          verifyWipe = false;
          verificationStarted.complete();
          await finishVerification.future;
        }
        return backend.read(key: key);
      });
      final writer = DeviceKeyStore(identity: account, storage: storage);
      final original = await writer.loadOrCreate();
      failNextRead = true;
      await expectLater(writer.publicKeys(), unavailable);
      expect((storage.writes, storage.deletes), (1, 0));
      verifyWipe = true;
      final wipe = writer.wipe(DepartedAccountErasure.explicitSignOut(account));
      await Future.any([verificationStarted.future, wipe]);
      addTearDown(() {
        if (!finishVerification.isCompleted) finishVerification.complete();
      });
      expect(await backend.readAll(), isEmpty);
      expect((storage.writes, storage.deletes), (1, 1));
      final fresh = DeviceKeyStore(identity: account, storage: storage);
      final bootstrap = fresh.loadOrCreate();
      finishVerification.complete();
      await wipe;
      final replacement = await bootstrap;
      expect(replacement.signingKey, isNot(original.signingKey));
      expect((await fresh.publicKeys()).signingKey, replacement.signingKey);
      expect((storage.writes, storage.deletes), (2, 1));
    },
  );

  for (final (failure, priorFault) in [
    ('delete error', true),
    ('readback exception', true),
    ('record still present', true),
    ('lifecycle refusal', true),
    ('readback exception', false),
  ]) {
    test(
      'wipe $failure guards later absence (prior fault: $priorFault)',
      () async {
        final account = LocalDataIdentity.authenticated('departed-account');
        var failNextRead = false;
        var verifyWipe = false;
        var retired = false;
        var verificationReads = 0;
        final storage = _FaultStorage.scripted((key) {
          if (failNextRead) {
            failNextRead = false;
            throw TimeoutException('test read');
          }
          if (verifyWipe) {
            verificationReads++;
            if (failure == 'readback exception') {
              throw TimeoutException('test deletion readback');
            }
            if (failure == 'record still present') return 'test record';
            if (failure == 'lifecycle refusal') retired = true;
          }
          return backend.read(key: key);
        }, failDelete: failure == 'delete error');
        final writer = DeviceKeyStore(
          identity: account,
          storage: storage,
          requireCurrent: () {
            if (retired) throw StateError('test lifecycle fence');
          },
        );
        await writer.loadOrCreate();
        final slot = (await backend.readAll()).keys.single;
        if (priorFault) {
          failNextRead = true;
          await expectLater(writer.publicKeys(), unavailable);
          expect((storage.writes, storage.deletes), (1, 0));
        }

        verifyWipe = true;
        await expectLater(
          writer.wipe(DepartedAccountErasure.explicitSignOut(account)),
          unavailable,
        );
        expect(verificationReads, failure == 'delete error' ? 0 : 1);
        expect((storage.writes, storage.deletes), (1, 1));

        verifyWipe = false;
        // Simulate a later absent read even when the failed delete kept the record.
        if (failure == 'delete error') await backend.delete(key: slot);
        final fresh = DeviceKeyStore(identity: account, storage: storage);
        await expectLater(fresh.loadOrCreate(), unavailable);
        expect((storage.writes, storage.deletes), (1, 1));
        expect(await backend.readAll(), isEmpty);
      },
    );
  }

  test('verified account erasure preserves a faulted Guest latch', () async {
    final account = LocalDataIdentity.authenticated('departed-account');
    final failingSlots = <String>{};
    final storage = _FaultStorage.scripted((key) {
      if (failingSlots.remove(key)) throw TimeoutException('test read');
      return backend.read(key: key);
    });
    final writer = DeviceKeyStore(identity: account, storage: storage);
    await writer.loadOrCreate();
    failingSlots.addAll([
      'e2e_device_keys_v1',
      (await backend.readAll()).keys.single,
    ]);
    final guestWriter = DeviceKeyStore(identity: guest, storage: storage);
    await expectLater(guestWriter.publicKeys(), unavailable);
    await expectLater(writer.publicKeys(), unavailable);
    expect((storage.writes, storage.deletes), (1, 0));
    await writer.wipe(DepartedAccountErasure.explicitSignOut(account));
    expect((storage.writes, storage.deletes), (1, 1));
    await expectLater(guestWriter.loadOrCreate(), unavailable);
    expect((storage.writes, storage.deletes), (1, 1));
    expect(await backend.readAll(), isEmpty);
  });

  for (final malformed in ['invalid JSON', '{"v":2}']) {
    test(
      'decoder refusal preserves first-run creation after absence ($malformed)',
      () async {
        final storage = _FaultStorage.scripted((key) => backend.read(key: key));
        final writer = DeviceKeyStore(identity: guest, storage: storage);
        const slot = 'e2e_device_keys_v1';
        await backend.write(key: slot, value: malformed);
        await expectLater(writer.loadOrCreate(), unavailable);
        await backend.delete(key: slot);
        final created = await writer.loadOrCreate();
        expect((await writer.publicKeys()).signingKey, created.signingKey);
      },
    );
  }

  test(
    'storage Dart errors and lifecycle fences do not latch the slot',
    () async {
      var failNextRead = true;
      var retired = true;
      final storage = _FaultStorage.scripted((key) {
        if (failNextRead) {
          failNextRead = false;
          throw StateError('test read error');
        }
        return backend.read(key: key);
      });
      final writer = DeviceKeyStore(
        identity: guest,
        storage: storage,
        requireCurrent: () {
          if (retired) throw const FormatException('test lifecycle fence');
        },
      );
      await expectLater(writer.loadOrCreate(), unavailable);
      expect(failNextRead, isTrue);
      retired = false;
      await expectLater(writer.loadOrCreate(), unavailable);
      expect(failNextRead, isFalse);
      final created = await writer.loadOrCreate();
      expect((await writer.publicKeys()).signingKey, created.signingKey);
    },
  );
}

class _FaultStorage extends FlutterSecureStorage {
  _FaultStorage() : _read = null, _failDelete = false;
  _FaultStorage.scripted(this._read, {bool failDelete = false})
    : _failDelete = failDelete;

  final FutureOr<String?> Function(String)? _read;
  final bool _failDelete;
  int writes = 0;
  int deletes = 0;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (_read case final read?) return read(key);
    throw StateError('private-canary platform payload');
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) {
    writes++;
    return super.write(
      key: key,
      value: value,
      iOptions: iOptions,
      aOptions: aOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    );
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    deletes++;
    if (_failDelete) throw StateError('test delete failure');
    await super.delete(
      key: key,
      iOptions: iOptions,
      aOptions: aOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    );
  }
}

class _FailingCryptography extends DartCryptography {
  _FailingCryptography(this.error);

  final Error error;

  @override
  Ed25519 ed25519() => _FailingEd25519(error);
}

class _FailingEd25519 extends DartEd25519 {
  _FailingEd25519(this.error);

  final Error error;

  @override
  Future<SimpleKeyPair> newKeyPairFromSeed(List<int> seed) async => throw error;
}

class _ReadFailureMap extends MapBase<String, String> {
  _ReadFailureMap(this.error);

  final Object error;

  @override
  String? operator [](Object? key) => throw error;

  @override
  void operator []=(String key, String value) =>
      throw UnsupportedError('Unexpected write');

  @override
  void clear() => throw UnsupportedError('Unexpected clear');

  @override
  Iterable<String> get keys => const [];

  @override
  String? remove(Object? key) => throw UnsupportedError('Unexpected removal');
}

/// Models the Windows plugin: a locked file reads as empty and is not saved.
class _WindowsStorageMap extends MapBase<String, String> {
  final _records = <String, String>{};
  bool locked = false;
  bool lockOnDelete = false;

  Future<void> open() async {
    if (locked) throw const FileSystemException('fixture is locked');
  }

  @override
  String? operator [](Object? key) => locked ? null : _records[key];

  @override
  void operator []=(String key, String value) => _records[key] = value;

  @override
  Iterable<String> get keys => locked ? const [] : _records.keys;

  @override
  void clear() => _records.clear();

  @override
  String? remove(Object? key) {
    if (lockOnDelete) {
      lockOnDelete = false;
      locked = true;
    }
    return locked ? null : _records.remove(key);
  }
}
