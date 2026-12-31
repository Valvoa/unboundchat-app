// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/storage/shared_secure_storage.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<String> logs;

  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    AppLogger.instance.clearSessionSink();
    SharedSecureStorage.debugIsWindowsOverride = null;
    SharedSecureStorage.debugOpenWindowsStoreOverride = null;
  });

  test('read diagnostics identify slot kinds without physical keys', () async {
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    const storage = SharedSecureStorage.standard;
    for (final entry in {
      'unboundchat.guest.e2e_v1.gw-private.state': 'protocol_state',
      'unboundchat.guest.e2e_v1.gw-private.authority': 'binding_authority',
      'e2e_device_keys_v1': 'device_keys',
      'unboundchat.guest.e2e_gateways_v1': 'gateway_registry',
      'unboundchat.account.synced_keys_witness_v1': 'unknown',
      'private-unknown-key': 'unknown',
    }.entries) {
      logs.clear();
      await storage.read(key: entry.key);
      expect(logs, everyElement(contains('slotKind=${entry.value}')));
      expect(logs.join(), isNot(contains('gw-private')));
      expect(logs.join(), isNot(contains('private-unknown-key')));
    }
  });

  test('real default and Apple option objects use the same Android policy', () {
    for (final storage in [
      SharedSecureStorage.standard,
      DeviceKeyStore.platformStorage,
      const SharedSecureStorage(
        iOptions: AppleAiTransferConsentPersistence.iosOptions,
        mOptions: AppleAiTransferConsentPersistence.macOptions,
        wOptions: WindowsOptions.defaultOptions,
      ),
    ]) {
      expect(
        storage.aOptions.toMap(),
        SharedSecureStorage.androidOptions.toMap(),
      );
      expect(storage.aOptions.toMap()['resetOnError'], 'false');
      expect(storage.aOptions.storageNamespace, isNull);
    }
  });

  test(
    'per-operation overrides cannot re-enable reset on any plugin method',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect((call.arguments as Map)['options']['resetOnError'], 'false');
        return switch (call.method) {
          'readAll' => <String, String>{},
          'containsKey' => false,
          _ => null,
        };
      });
      const storage = SharedSecureStorage.standard;
      const unsafe = AndroidOptions(resetOnError: true);
      await storage.read(key: 'fixture', aOptions: unsafe);
      await storage.readAll(aOptions: unsafe);
      await storage.containsKey(key: 'fixture', aOptions: unsafe);
      await storage.write(key: 'fixture', value: 'fixture', aOptions: unsafe);
      await storage.delete(key: 'fixture', aOptions: unsafe);
      await storage.deleteAll(aOptions: unsafe);
    },
  );

  for (final operation in ['read', 'readAll', 'containsKey']) {
    test(
      '$operation preserves failures and exports safe diagnostics',
      () async {
        messenger.setMockMethodCallHandler(channel, (call) async {
          expect((call.arguments as Map)['options']['resetOnError'], 'false');
          throw PlatformException(
            code: 'read_failed',
            message: 'synthetic-private-detail',
          );
        });
        const storage = SharedSecureStorage.standard;
        final Future<Object?> result = switch (operation) {
          'read' => storage.read(key: 'synthetic-private-key'),
          'readAll' => storage.readAll(),
          _ => storage.containsKey(key: 'synthetic-private-key'),
        };
        await expectLater(result, throwsA(isA<PlatformException>()));
        final failure = logs.singleWhere(
          (line) => line.contains('event=storage.secure_storage_read.failed'),
        );
        expect(failure, contains('errorCode=secure_storage_read_failed'));
        expect(failure, contains('errorType='));
        expect(logs.join('\n'), isNot(contains('synthetic-private')));
      },
    );
  }

  for (final (operation, absent, present, read) in [
    ('read', null, 'value', () => SharedSecureStorage.standard.read(key: 'k')),
    (
      'readAll',
      <String, String>{},
      {'k': 'value'},
      () => SharedSecureStorage.standard.readAll(),
    ),
    (
      'containsKey',
      false,
      true,
      () => SharedSecureStorage.standard.containsKey(key: 'k'),
    ),
  ]) {
    test(
      '$operation rejects false absence from a locked Windows store',
      () async {
        messenger.setMockMethodCallHandler(channel, (_) async => absent);
        SharedSecureStorage.debugIsWindowsOverride = true;
        SharedSecureStorage.debugOpenWindowsStoreOverride = () async =>
            throw const FileSystemException('locked', 'synthetic-private-path');

        await expectLater(read(), throwsException);
        final failure = logs.singleWhere(
          (line) => line.contains('event=storage.secure_storage_read.failed'),
        );
        expect(failure, contains('errorCode=secure_storage_read_failed'));
        expect(logs.join('\n'), isNot(contains('synthetic-private-path')));
      },
    );

    test(
      '$operation accepts absence for a missing or readable store',
      () async {
        messenger.setMockMethodCallHandler(channel, (_) async => absent);
        SharedSecureStorage.debugIsWindowsOverride = true;
        for (final missing in [true, false]) {
          var opens = 0;
          SharedSecureStorage.debugOpenWindowsStoreOverride = () async {
            opens++;
            if (missing) {
              throw const PathNotFoundException('k', OSError('missing', 2));
            }
          };
          expect(await read(), absent);
          expect(opens, 1);
        }
      },
    );

    test(
      '$operation skips the probe for present and non-Windows results',
      () async {
        SharedSecureStorage.debugOpenWindowsStoreOverride = () async =>
            fail('Unexpected file open');
        for (final (isWindows, result) in [(true, present), (false, absent)]) {
          messenger.setMockMethodCallHandler(channel, (_) async => result);
          SharedSecureStorage.debugIsWindowsOverride = isWindows;
          expect(await read(), result);
        }
      },
    );
  }

  test('an adapter timeout remains an unknown read outcome', () async {
    // The plugin's in-memory platform keeps this map, letting its real read
    // method return a Dart timeout without a channel converting the exception.
    FlutterSecureStorage.setMockInitialValues(_TimeoutMap());
    await expectLater(
      SharedSecureStorage.standard.read(key: 'private'),
      throwsA(isA<TimeoutException>()),
    );
    expect(
      logs.any(
        (line) =>
            line.contains('event=storage.secure_storage_read.timed_out') &&
            line.contains('errorCode=secure_storage_read_timed_out'),
      ),
      isTrue,
    );
    expect(
      logs.any(
        (line) => line.contains('event=storage.secure_storage_read.failed'),
      ),
      isFalse,
    );
  });
}

class _TimeoutMap extends MapBase<String, String> {
  @override
  String? operator [](Object? key) =>
      throw TimeoutException('synthetic-private-detail');
  @override
  void operator []=(String key, String value) =>
      throw UnsupportedError('read only');
  @override
  Iterable<String> get keys => const [];
  @override
  void clear() => throw UnsupportedError('read only');
  @override
  String? remove(Object? key) => throw UnsupportedError('read only');
}
