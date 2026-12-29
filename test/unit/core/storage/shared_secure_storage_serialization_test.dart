// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/storage/shared_secure_storage.dart';
import 'package:unboundchat/services/installation/installation_identity_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const _ordinaryKey = 'ordinary';
const _compatibilityKey = 'compatibility';
const _failingKey = 'failing';
const _otherStorage = SharedSecureStorage(
  iOptions: IOSOptions(
    accessibility: KeychainAccessibility.first_unlock_this_device,
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _WholeMapStorage backend;

  setUp(() {
    final previous = FlutterSecureStoragePlatform.instance;
    backend = _WholeMapStorage();
    FlutterSecureStoragePlatform.instance = backend;
    SharedSecureStorage.debugIsWindowsOverride = true;
    // The fake backend is the store; keep the absence probe off the host disk.
    SharedSecureStorage.debugOpenWindowsStoreOverride = () async {};
    addTearDown(() {
      FlutterSecureStoragePlatform.instance = previous;
      SharedSecureStorage.debugIsWindowsOverride = null;
      SharedSecureStorage.debugOpenWindowsStoreOverride = null;
    });
  });

  test(
    'a late write preserves the identity and compatibility migration',
    () async {
      const uuid = '550e8400-e29b-41d4-a716-446655440000';
      const marker = '550e8400e29b41d4a716446655440000';
      final identity = InstallationIdentityService(uuidGenerator: () => uuid);
      final firstWrite = SharedSecureStorage.standard.write(
        key: _ordinaryKey,
        value: 'updated',
      );
      await backend.ordinaryWriteStarted.future;

      final createIdentity = identity.getOrCreate();
      final compatibilityRead = _otherStorage.read(key: _compatibilityKey);
      final results = Future.wait<Object?>([
        firstWrite.then((_) => null),
        createIdentity,
        compatibilityRead,
      ]);

      // Let competing snapshots settle if admitted while the first save waits.
      await Future<void>.delayed(Duration.zero);
      backend.finishOrdinaryWrite.complete();
      final values = await results;

      expect(backend.file, {
        'unrelated': 'keep',
        _ordinaryKey: 'updated',
        InstallationIdentityService.storageKey: marker,
        _compatibilityKey: 'migrated',
      });
      expect((values[1] as InstallationIdentity).compactMarker, marker);
      expect(values[2], 'migrated');
    },
  );

  test('a failed read reports its error and releases the next write', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);

    final failedRead = expectLater(
      SharedSecureStorage.standard.read(key: _failingKey),
      throwsA(same(backend.readError)),
    );
    final succeedingWrite = _otherStorage.write(key: 'next', value: 'saved');
    await Future.wait([failedRead, succeedingWrite]);

    expect(backend.file['next'], 'saved');
    expect(
      logs,
      contains(contains('event=storage.secure_storage_read.failed')),
    );
  });
}

/// Models a native backend that saves a complete snapshot after yielding.
final class _WholeMapStorage extends TestFlutterSecureStoragePlatform {
  _WholeMapStorage() : super({});

  Map<String, String> file = {'unrelated': 'keep'};
  final ordinaryWriteStarted = Completer<void>();
  final finishOrdinaryWrite = Completer<void>();
  final readError = StateError('synthetic read failure');

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) {
    if (key == _failingKey) throw readError;
    return _update((snapshot) {
      if (key == _compatibilityKey) {
        return snapshot.putIfAbsent(key, () => 'migrated');
      }
      return snapshot[key];
    });
  }

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) => _update((snapshot) => snapshot[key] = value, hold: key == _ordinaryKey);

  Future<T> _update<T>(
    T Function(Map<String, String>) change, {
    bool hold = false,
  }) async {
    final snapshot = Map<String, String>.of(file);
    if (hold) {
      ordinaryWriteStarted.complete();
      await finishOrdinaryWrite.future;
    } else {
      await Future<void>.value();
    }
    final result = change(snapshot);
    file = snapshot;
    return result;
  }
}
