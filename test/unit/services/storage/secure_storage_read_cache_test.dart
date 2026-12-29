// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/startup_recovery_controller.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/local_data/startup_wait_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Map<String, String> values;
  late List<String> logs;
  late SecureStorageService storage;
  var reads = 0;
  var failRead = false, failWrite = false, dropWrite = false;
  Completer<void>? holdRead, enteredRead;
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  setUp(() {
    values = {'e2e_gateways_v1': 'synthetic-secret'};
    logs = [];
    reads = 0;
    failRead = failWrite = dropWrite = false;
    holdRead = enteredRead = null;
    storage = SecureStorageService();
    AppLogger.instance.installSessionSink(logs.add);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          final args = (call.arguments as Map).cast<String, dynamic>();
          final key = args['key'] as String?;
          switch (call.method) {
            case 'read':
              reads++;
              if (failRead) throw PlatformException(code: 'unavailable');
              final value = values[key];
              enteredRead?.complete();
              enteredRead = null;
              await holdRead?.future;
              return value;
            case 'write':
              if (failWrite) throw PlatformException(code: 'unavailable');
              if (dropWrite) return null;
              values[key!] = args['value'] as String;
              return null;
            case 'delete':
              values.remove(key);
              return null;
            case 'readAll':
              return Map.of(values);
            default:
              throw StateError('Unexpected operation');
          }
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    AppLogger.instance.clearSessionSink();
  });

  test('concurrent handles coalesce present and absent values', () async {
    final other = SecureStorageService();
    expect(
      await Future.wait([
        for (var i = 0; i < 30; i++)
          (i.isEven ? storage : other).read('e2e_gateways_v1'),
      ]),
      everyElement('synthetic-secret'),
    );
    expect(reads, 1);
    for (var i = 0; i < 30; i++) {
      expect(await storage.read('unboundchat.guest.e2e_gateways_v1'), isNull);
    }
    expect(reads, 2);
    SecureStorageReadCache.clearAll();
    expect(logs.join(), contains('coalescedCount=29'));
    expect(logs.join(), contains('hitCount=29'));
    expect(logs.join(), isNot(contains('synthetic-secret')));
    expect(
      logs.where((line) => line.contains('secure_storage_read.started')),
      hasLength(2),
    );
  });

  test('write, delete and writes through another handle invalidate', () async {
    expect(await storage.read('e2e_gateways_v1'), 'synthetic-secret');
    await storage.write('e2e_gateways_v1', 'replacement');
    expect(await storage.read('e2e_gateways_v1'), 'replacement');
    await const FlutterSecureStorage().write(
      key: 'e2e_gateways_v1',
      value: 'other',
    );
    expect(await storage.read('e2e_gateways_v1'), 'other');
    await storage.delete('e2e_gateways_v1');
    expect(await storage.read('e2e_gateways_v1'), isNull);
    expect(reads, 4);
  });

  test('an overlapping old read cannot repopulate after a write', () async {
    holdRead = Completer<void>();
    enteredRead = Completer<void>();
    final entered = enteredRead!.future;
    final old = storage.read('e2e_gateways_v1');
    await entered;
    await storage.write('e2e_gateways_v1', 'new');
    holdRead!.complete();
    expect(await old, 'synthetic-secret');
    expect(await storage.read('e2e_gateways_v1'), 'new');
    expect(reads, 2);
  });

  test('reset fences an in-flight read and reloads absent values', () async {
    holdRead = Completer<void>();
    enteredRead = Completer<void>();
    final entered = enteredRead!.future;
    final old = storage.read('e2e_gateways_v1');
    await entered;
    SecureStorageReadCache.clearAll();
    values.clear();
    holdRead!.complete();
    await old;
    expect(await storage.read('e2e_gateways_v1'), isNull);
    expect(reads, 2);
    expect(
      logs.join(),
      contains('storage.secure_storage_cache_clear.observed'),
    );
  });

  test(
    'failed reads retry and failed writes invalidate cached values',
    () async {
      failRead = true;
      await expectLater(
        storage.read('e2e_gateways_v1'),
        throwsA(isA<SecureStorageException>()),
      );
      expect(logs.join(), contains('storage.secure_storage_read.failed'));
      expect(logs.join(), contains('errorCode=secure_storage_read_failed'));
      failRead = false;
      expect(await storage.read('e2e_gateways_v1'), 'synthetic-secret');
      failWrite = true;
      await expectLater(
        storage.write('e2e_gateways_v1', 'uncertain'),
        throwsA(isA<SecureStorageException>()),
      );
      values['e2e_gateways_v1'] = 'reconciled';
      expect(await storage.read('e2e_gateways_v1'), 'reconciled');
      expect(reads, 3);
    },
  );

  test(
    'an in-flight admission read cannot hide a later backend failure',
    () async {
      const key = 'unboundchat.guest.e2e_v1.gw-inflight.state';
      values[key] =
          '{"v":1,"mode":"e2e_v1","boot":{"secret":"synthetic-secret"}}';
      final protocol = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-inflight',
        requireCurrent: () {},
      );
      holdRead = Completer<void>();
      enteredRead = Completer<void>();
      final entered = enteredRead!.future;
      final old = protocol.readSnapshot();
      await entered;
      failRead = true;
      final current = protocol.readSnapshot();
      holdRead!.complete();
      await expectLater(current, throwsStateError);
      await old;
      expect(reads, 2);
      expect(logs.join(), contains('storage.secure_storage_read.failed'));
      expect(logs.join(), contains('errorCode=secure_storage_read_failed'));
      expect(logs.join(), isNot(contains('synthetic-secret')));
    },
  );

  test(
    'protected and unknown slots always observe backend failures after warming',
    () async {
      final account = LocalDataIdentity.authenticated('protected');
      for (final key in [
        'e2e_device_keys_v1',
        'unboundchat.${account.namespace}.e2e_device_keys_v1',
        'unboundchat.guest.e2e_v1.gw-protected.authority',
        'unboundchat.${account.namespace}.e2e_v1.gw-protected.authority',
        'database_encryption_key_v1',
        'local_data_account_v1.${account.namespace}.database_encryption_key_v1',
        'backup_v3_key_material',
        'backup_v2_device_wrapping_key',
        'api_key_openrouter',
        'unboundchat.${account.namespace}.api_key_openrouter',
        'unboundchat.workspace_owner_install_secret_v1',
        'future_protected_key',
      ]) {
        values[key] = 'synthetic-secret';
        failRead = false;
        expect(await storage.read(key), 'synthetic-secret');
        failRead = true;
        final before = reads;
        await expectLater(
          storage.read(key),
          throwsA(isA<SecureStorageException>()),
          reason: key,
        );
        expect(reads, before + 1, reason: key);
        failRead = false;
        values.remove(key);
        expect(await storage.read(key), isNull);
        values[key] = 'recovered';
        expect(await storage.read(key), 'recovered');
      }
      expect(
        logs.where((line) => line.contains('secure_storage_read.failed')),
        hasLength(12),
      );
      expect(logs.join(), contains('errorCode=secure_storage_read_failed'));
      expect(logs.join(), isNot(contains('synthetic-secret')));
    },
  );

  for (final identity in [
    const LocalDataIdentity.guest(),
    LocalDataIdentity.authenticated('protected-operations'),
  ]) {
    test('warmed ${identity.kind.name} key operations fail closed', () async {
      final device = DeviceKeyStore(identity: identity);
      final public = await device.loadOrCreate(createOwnerKey: true);
      final binding = BindingKeys(
        SecureProtocolStore(
          identity: identity,
          binding: 'gw-protected',
          record: ProtocolRecord.authority,
          requireCurrent: () {},
        ),
      );
      await binding.create();
      await device.sign([1]);
      await device.agree(public.encryptionKey);
      await binding.sign([1]);
      final recipient = await binding.recipient();
      failRead = true;
      for (final operation in <Future<Object?> Function()>[
        device.publicKeys,
        () => device.sign([1]),
        () => device.sign([1], owner: true),
        () => device.agree(public.encryptionKey),
        binding.publicDevice,
        () => binding.sign([1]),
        binding.recipient,
        () => recipient.agree(public.encryptionKey.bytes),
      ]) {
        final before = reads;
        await expectLater(operation(), throwsStateError);
        expect(reads, before + 1);
      }
      expect(
        logs.where((line) => line.contains('secure_storage_read.failed')),
        hasLength(8),
      );
      expect(logs.join(), contains('errorCode=secure_storage_read_failed'));
      expect(logs.join(), isNot(contains('synthetic-secret')));
    });
  }

  test(
    'pairing and admission secrets inside state records remain backend-only',
    () async {
      const key = 'unboundchat.guest.e2e_v1.gw-admission.state';
      final protocol = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-admission',
        requireCurrent: () {},
      );
      for (final field in [
        'boot',
        'pair',
        'pairs',
        'joining',
        'deviceAdd',
        'offeredPairs',
        'addCode',
        'addCodeOwner',
        'addCodeHistory',
      ]) {
        values[key] =
            '{"v":1,"mode":"e2e_v1","$field":{"secret":"synthetic-secret"}}';
        failRead = false;
        expect(await protocol.readSnapshot(), contains(field));
        failRead = true;
        final before = reads;
        await expectLater(protocol.readSnapshot(), throwsStateError);
        expect(reads, before + 1);
      }
      expect(
        logs.where((line) => line.contains('secure_storage_read.failed')),
        hasLength(9),
      );
      expect(logs.join(), contains('errorCode=secure_storage_read_failed'));
      expect(logs.join(), isNot(contains('synthetic-secret')));
    },
  );

  test(
    'uninitialized state cannot hide a later protected read failure',
    () async {
      const key = 'unboundchat.guest.e2e_v1.gw-uninitialized.state';
      values[key] = '{"v":1}';
      final protocol = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-uninitialized',
        requireCurrent: () {},
      );
      expect(await protocol.readSnapshot(), {'v': 1});
      failRead = true;
      await expectLater(protocol.readSnapshot(), throwsStateError);
      expect(reads, 2);
      expect(logs.join(), contains('storage.secure_storage_read.failed'));
      expect(logs.join(), contains('errorCode=secure_storage_read_failed'));
    },
  );

  test(
    'state snapshots reject nested key material but cache terminal journals',
    () async {
      const key = 'unboundchat.guest.e2e_v1.gw-terminal.state';
      final protocol = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-terminal',
        requireCurrent: () {},
      );
      for (final field in [
        'secret',
        'seed',
        'signing',
        'encryption',
        'ownerSeed',
        'code',
        'ticket',
      ]) {
        values[key] =
            '{"v":1,"mode":"e2e_v1","journal":[{"$field":"synthetic-secret"}]}';
        failRead = false;
        await protocol.readSnapshot();
        failRead = true;
        await expectLater(protocol.readSnapshot(), throwsStateError);
      }
      expect(reads, 14);
      expect(
        logs.where((line) => line.contains('secure_storage_read.failed')),
        hasLength(7),
      );
      expect(logs.join(), contains('errorCode=secure_storage_read_failed'));
      expect(logs.join(), isNot(contains('synthetic-secret')));
      failRead = false;
      values[key] =
          '{"v":1,"mode":"e2e_v1","boot":{"state":"paired"},'
          '"addCode":{"state":"paired"}}';
      for (var i = 0; i < 30; i++) {
        expect((await protocol.readSnapshot())['boot']['state'], 'paired');
      }
      expect(reads, 15, reason: 'Terminal journals have erased their secrets');
    },
  );

  test(
    'database key recovery reads backend changes and missing values',
    () async {
      final keys = SecureDatabaseEncryptionKeyStore();
      for (final identity in [
        const LocalDataIdentity.guest(),
        LocalDataIdentity.authenticated('recovery'),
      ]) {
        final physicalKey = keys.physicalKeyForTesting(identity);
        await keys.write(identity, '12' * 32);
        expect(await keys.read(identity), '12' * 32);
        values[physicalKey] = 'damaged';
        expect(await keys.read(identity), 'damaged');
        values.remove(physicalKey);
        expect(await keys.read(identity), isNull);
        values[physicalKey] = '34' * 32;
        expect(await keys.read(identity), '34' * 32);
        await keys.delete(identity);
        expect(await keys.read(identity), isNull);
      }
      expect(reads, 10);
    },
  );

  test(
    'first startup attempt clears positive and negative snapshots',
    () async {
      expect(await storage.read('e2e_gateways_v1'), 'synthetic-secret');
      expect(await storage.read('unboundchat.guest.e2e_gateways_v1'), isNull);
      values['e2e_gateways_v1'] = 'current';
      values['unboundchat.guest.e2e_gateways_v1'] = 'now-present';
      final owner = StartupWaitController();
      addTearDown(owner.dispose);
      final result = await owner.wait(
        'local_data',
        () async => (
          await storage.read('e2e_gateways_v1'),
          await storage.read('unboundchat.guest.e2e_gateways_v1'),
        ),
      );
      expect(result, ('current', 'now-present'));
      expect(reads, 4);
      expect(
        logs.join(),
        contains('storage.secure_storage_cache_clear.observed'),
      );
    },
  );

  test('startup retry re-reads backend after a damaged key', () async {
    final keys = SecureDatabaseEncryptionKeyStore();
    final encryption = DatabaseEncryptionManager(keyStore: keys);
    const guest = LocalDataIdentity.guest();
    final physicalKey = keys.physicalKeyForTesting(guest);
    values[physicalKey] = 'damaged';
    final owner = StartupWaitController();
    addTearDown(owner.dispose);
    var calls = 0;
    final completion = owner.wait('local_data', () async {
      calls++;
      final secret = await storage.read('e2e_gateways_v1');
      final absent = await storage.read('unboundchat.guest.e2e_gateways_v1');
      final key = await encryption.readKey(guest);
      expect(key, '12' * 32);
      expect(secret, 'recovered');
      expect(absent, 'now-present');
    });
    await Future<void>.delayed(Duration.zero);
    expect(owner.state, StartupWaitState.failed);
    expect(owner.errorCode, 'malformed_key');
    expect(logs.join(), contains('event=performance.startup_step.failed'));
    values[physicalKey] = '12' * 32;
    values['e2e_gateways_v1'] = 'recovered';
    values['unboundchat.guest.e2e_gateways_v1'] = 'now-present';
    owner.retry();
    await Future<void>.delayed(Duration.zero);
    expect(calls, 2);
    expect(owner.state, StartupWaitState.waiting);
    await completion;
    expect(reads, 6);
    expect(logs.join(), contains('event=ui.startup_retry.ok'));
  });

  testWidgets('recovery callback sees fresh storage before startup resumes', (
    tester,
  ) async {
    var attempts = 0;
    String? observed;
    final recovery = StartupRecoveryController(
      attempt: (_) async {
        observed = await storage.read('e2e_gateways_v1');
        return ++attempts == 1
            ? const StartupRecoveryResult(StartupRecoveryStatus.unresolved)
            : const StartupRecoveryResult.ready();
      },
    );
    addTearDown(recovery.dispose);
    final owner = StartupWaitController()..observeRecovery(recovery);
    addTearDown(owner.dispose);
    var starts = 0;
    final completion = owner.wait(
      'local_data',
      () {
        starts++;
        unawaited(recovery.retry());
        return recovery.whenReady;
      },
      within: const Duration(seconds: 1),
      onRetry: () => unawaited(recovery.retry()),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(owner.state, StartupWaitState.failed);
    expect(observed, 'synthetic-secret');
    values['e2e_gateways_v1'] = 'recovered';
    owner.retry();
    await tester.pump();
    expect(await completion, isTrue);
    expect(observed, 'recovered');
    expect(reads, 2);
    expect(starts, 1);
    expect(logs.join(), contains('event=ui.startup_retry.ok'));
  });

  test('a cached protocol record cannot mask a dropped native write', () async {
    const key = 'unboundchat.guest.e2e_v1.gw-cache.state';
    values[key] = '{"v":1,"mode":"e2e_v1","revision":1}';
    final protocol = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-cache',
      requireCurrent: () {},
    );
    expect((await protocol.readSnapshot())['revision'], 1);
    dropWrite = true;
    await expectLater(
      protocol.transaction((state) async => state['revision'] = 2),
      throwsFormatException,
    );
    expect(reads, 2, reason: 'Durability verification must read the backend');
    expect((await protocol.readSnapshot())['revision'], 1);
  });

  test(
    'verified protocol writes supply subsequent snapshots and no-op reads',
    () async {
      final protocol = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-verified',
        requireCurrent: () {},
      );
      await protocol.transaction((state) async {
        state['mode'] = 'e2e_v1';
        state['revision'] = 1;
      });
      expect(reads, 2, reason: 'Initial load and native durability readback');
      for (var i = 0; i < 30; i++) {
        expect((await protocol.readSnapshot())['revision'], 1);
        await protocol.transaction((state) async {
          expect(state['revision'], 1);
        });
      }
      expect(reads, 2);
    },
  );

  test(
    'account namespace erasure invalidates cached and absent records',
    () async {
      final account = SecureStorageService(
        localDataIdentity: LocalDataIdentity.authenticated('erased'),
      );
      await account.write('e2e_gateways_v1', 'account-secret');
      expect(await account.read('e2e_gateways_v1'), 'account-secret');
      await account.deleteAccountNamespace();
      expect(await account.read('e2e_gateways_v1'), isNull);
      expect(await storage.read('e2e_gateways_v1'), 'synthetic-secret');
    },
  );

  test(
    'production partition close clears every storage policy cache',
    () async {
      final account = SecureStorageService(
        localDataIdentity: LocalDataIdentity.authenticated('other'),
      );
      await account.write('e2e_gateways_v1', 'account-secret');
      expect(await account.read('e2e_gateways_v1'), 'account-secret');
      expect(await storage.read('e2e_gateways_v1'), 'synthetic-secret');
      final owner = Provider<RiverpodLocalDataPartitionHooks>(
        RiverpodLocalDataPartitionHooks.new,
      );
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await container.read(owner).closeDatabaseIfActive();
      values['e2e_gateways_v1'] = 'guest-after-switch';
      values[account.physicalKeyForTesting('e2e_gateways_v1')] =
          'account-after-switch';
      expect(await storage.read('e2e_gateways_v1'), 'guest-after-switch');
      expect(await account.read('e2e_gateways_v1'), 'account-after-switch');
      expect(reads, 4);
    },
  );
}
