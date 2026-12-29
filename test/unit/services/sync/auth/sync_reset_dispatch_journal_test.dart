// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/auth/sync_reset_dispatch_journal.dart';

SecureStorageService _account(String id) => SecureStorageService(
  localDataIdentity: LocalDataIdentity.authenticated(id),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test(
    'account journal round-trips every dispatch phase in one secure slot',
    () async {
      final storage = _account('owner');
      final journal = SyncResetDispatchJournal(storage);
      final other = SyncResetDispatchJournal(_account('different-owner'));
      final intent = SyncResetDispatchIntent.create(8);
      expect(await journal.read(), isNull);
      expect(base64Decode(intent.capability).length, 32);

      for (final phase in SyncResetDispatchPhase.values) {
        await journal.write(intent.withPhase(phase));
        final restart = SyncResetDispatchJournal(_account('owner'));
        final loaded = (await restart.read())!;
        expect(loaded.phase, phase);
        expect(loaded.expectedGeneration, 8);
        expect(loaded.resetGeneration, 9);
        expect(loaded.capability == intent.capability, isTrue);
        expect(await other.read(), isNull);
        expect(loaded.toString().contains(intent.capability), isFalse);
      }
      await journal.clear();
      expect(await journal.read(), isNull);
    },
  );

  test(
    'serialized journal contains only capability, generation and phase',
    () async {
      final storage = _account('owner');
      final journal = SyncResetDispatchJournal(storage);
      await journal.write(SyncResetDispatchIntent.create(8));

      final raw = (await storage.read(SyncResetDispatchJournal.key))!;
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      expect(
        decoded.keys,
        unorderedEquals(['capability', 'generation', 'phase']),
      );
      expect(decoded['generation'], 8);
      expect(decoded['phase'], 'dispatching');
    },
  );

  test('journal rejects malformed records without echoing input', () async {
    final storage = _account('owner');
    final journal = SyncResetDispatchJournal(storage);
    final intent = SyncResetDispatchIntent.create(0);
    for (final raw in [
      '{"capability":"${intent.capability}"} trailing',
      jsonEncode({
        'expected_generation': -1,
        'phase': 'dispatching',
        'capability': intent.capability,
      }),
      jsonEncode({
        'expected_generation': 0,
        'phase': 'unknown',
        'capability': intent.capability,
      }),
      jsonEncode({
        'expected_generation': 0,
        'phase': 'dispatching',
        'capability': intent.capability.replaceFirst('=', '!'),
      }),
    ]) {
      await storage.write(SyncResetDispatchJournal.key, raw);
      await expectLater(
        journal.read(),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            'Invalid sync reset dispatch journal',
          ),
        ),
      );
    }
  });

  test('guest storage cannot hold an account reset journal', () {
    expect(
      () => SyncResetDispatchJournal(SecureStorageService()),
      throwsStateError,
    );
  });

  test('expected generation cannot overflow the target generation', () {
    expect(() => SyncResetDispatchIntent.create(-1), throwsStateError);
    expect(
      () => SyncResetDispatchIntent.create(0x7fffffffffffffff),
      throwsStateError,
    );
    expect(
      SyncResetDispatchIntent.create(0x7ffffffffffffffe).resetGeneration,
      0x7fffffffffffffff,
    );
  });
}
