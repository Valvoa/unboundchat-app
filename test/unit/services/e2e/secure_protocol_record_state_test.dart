// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SecureProtocolStore store({void Function()? requireCurrent}) =>
      SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-record',
        requireCurrent: requireCurrent ?? () {},
      );
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('absent, active and retired are distinct non-mutating reads', () async {
    final protected = store();
    expect(await protected.readRecord(), (
      state: ProtocolRecordState.absent,
      snapshot: null,
    ));
    await expectLater(protected.readSnapshot(), throwsFormatException);
    const storage = FlutterSecureStorage();
    expect(await storage.readAll(), isEmpty);

    await protected.transaction((state) async => state['private'] = 'canary');
    final record = await protected.readRecord();
    expect(record.state, ProtocolRecordState.active);
    expect(record.snapshot, {'v': 1, 'private': 'canary'});
    expect(await protected.readSnapshot(), record.snapshot);

    await protected.retire();
    final before = await storage.readAll();
    expect(await protected.readRecord(), (
      state: ProtocolRecordState.retired,
      snapshot: null,
    ));
    expect(await storage.readAll(), before);
    await expectLater(protected.readSnapshot(), throwsFormatException);
    await expectLater(
      protected.transaction((_) async {}),
      throwsFormatException,
    );
  });

  for (final raw in [
    '{',
    '[]',
    jsonEncode({'v': 2}),
    jsonEncode({'v': 2, 'retired': true}),
    jsonEncode({'v': 1, 'retired': true, 'private': 'corrupt-canary'}),
  ]) {
    test('malformed records fail closed: $raw', () async {
      FlutterSecureStorage.setMockInitialValues({
        'unboundchat.guest.e2e_v1.gw-record.state': raw,
      });
      await expectLater(store().readRecord(), throwsFormatException);
      await expectLater(store().readSnapshot(), throwsFormatException);
    });
  }

  test(
    'fresh offer replaces only erased records and fences old handles',
    () async {
      final old = store();
      final authority = old.related(ProtocolRecord.authority);
      final rejection = old.related(ProtocolRecord.addCodeRejection);
      await old.retire();
      await authority.retire();
      await rejection.retire();
      await old.replaceRetiredForAddCode('ab' * 32);
      for (final stale in [old, authority, rejection]) {
        await expectLater(
          stale.transaction((s) async => s['private'] = true),
          throwsFormatException,
        );
      }
      expect(
        () => old.related(ProtocolRecord.authority),
        throwsFormatException,
      );
      final fresh = store();
      expect(await fresh.readSnapshot(), {
        'v': 1,
        'addCodeReplacement': 'ab' * 32,
      });
      await fresh.transaction((s) async => s['mode'] = 'e2e_v1');
      await expectLater(
        fresh.replaceRetiredForAddCode('cd' * 32),
        throwsFormatException,
      );
      expect((await fresh.readSnapshot())['mode'], 'e2e_v1');
    },
  );

  test('retirement cannot erase active rejection evidence', () async {
    final protected = store();
    await protected.retire();
    await protected
        .related(ProtocolRecord.addCodeRejection)
        .transaction((s) async => s['intents'] = {'ab' * 32: true});
    await expectLater(
      protected.replaceRetiredForAddCode('cd' * 32),
      throwsFormatException,
    );
    expect((await protected.readRecord()).state, ProtocolRecordState.retired);
  });

  for (final failAt in [1, 2, 3]) {
    test(
      'interrupted replacement at write $failAt stays erased and retries',
      () async {
        final storage = _InterruptedStorage();
        SecureProtocolStore fresh() => SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-replacement',
          storage: storage,
          requireCurrent: () {},
        );
        final protected = fresh();
        await protected.retire();
        await protected.related(ProtocolRecord.authority).retire();
        await protected.related(ProtocolRecord.addCodeRejection).retire();
        storage.failAt = storage.writes + failAt;
        await expectLater(
          protected.replaceRetiredForAddCode('ab' * 32),
          throwsStateError,
        );
        expect((await fresh().readRecord()).state, ProtocolRecordState.retired);
        storage.failAt = null;
        await fresh().replaceRetiredForAddCode('cd' * 32);
        expect(await fresh().readSnapshot(), {
          'v': 1,
          'addCodeReplacement': 'cd' * 32,
        });
      },
    );
  }

  test('a revoked owner is never classified as an absent record', () async {
    final protected = store(
      requireCurrent: () => throw StateError('private-owner-canary'),
    );
    await expectLater(protected.readRecord(), throwsStateError);
  });

  test('an owner revoked during the read is still refused', () async {
    var reads = 0;
    final protected = store(
      requireCurrent: () {
        if (++reads == 2) throw StateError('private-owner-canary');
      },
    );
    await expectLater(protected.readRecord(), throwsStateError);
  });
}

class _InterruptedStorage extends FlutterSecureStorage {
  int writes = 0;
  int? failAt;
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
  }) async {
    if (++writes == failAt) throw StateError('injected_storage_failure');
    await super.write(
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
}
