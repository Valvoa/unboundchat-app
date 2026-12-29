// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/database/database_work_isolate.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  late Directory tempDir;
  late _MemoryKeyStore keys;
  late _FakeCipherDriver driver;
  late DatabaseEncryptionManager manager;
  late List<String> logs;

  setUp(() async {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    resetDatabaseWorkRunnerForTesting();
    tempDir = await Directory.systemTemp.createTemp(
      'database-encryption-test-',
    );
    keys = _MemoryKeyStore();
    driver = _FakeCipherDriver();
    manager = DatabaseEncryptionManager(
      keyStore: keys,
      driver: driver,
      random: Random(7),
    );
  });

  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    resetDatabaseWorkRunnerForTesting();
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  test('partition attribution preserves the original diagnostic evidence', () {
    final cause = StateError('synthetic failure');
    final rollback = StateError('synthetic rollback failure');
    final detach = StateError('synthetic detach failure');
    final close = StateError('synthetic close failure');
    final original = DatabaseEncryptionException(
      'synthetic export failure',
      reason: DatabaseEncryptionReason.exportCleanupFailed,
      sqliteCode: 1,
      sqliteExtendedCode: 2,
      cause: cause,
      rollbackFailure: rollback,
      detachFailure: detach,
      closeFailure: close,
    );
    final attributed = original.forIdentity(const LocalDataIdentity.guest());
    expect(attributed.identity, const LocalDataIdentity.guest());
    expect(attributed.message, original.message);
    expect(attributed.reason, original.reason);
    expect(attributed.errorCode, original.errorCode);
    expect(attributed.sqliteCode, 1);
    expect(attributed.sqliteExtendedCode, 2);
    expect(attributed.cause, same(cause));
    expect(attributed.rollbackFailure, same(rollback));
    expect(attributed.detachFailure, same(detach));
    expect(attributed.closeFailure, same(close));
    expect(
      attributed.forIdentity(LocalDataIdentity.authenticated('synthetic-user')),
      same(attributed),
      reason: 'An outer account open must retain the Guest failure owner',
    );
  });

  for (final identity in [
    const LocalDataIdentity.guest(),
    LocalDataIdentity.authenticated('synthetic-user'),
  ]) {
    test(
      'malformed key reads retain ${identity.kind.name} ownership',
      () async {
        keys.values[identity] = 'synthetic-malformed-key';
        await expectLater(
          manager.readKey(identity),
          throwsA(
            isA<DatabaseEncryptionException>()
                .having((error) => error.identity, 'identity', identity)
                .having(
                  (error) => error.reason,
                  'reason',
                  DatabaseEncryptionReason.malformedKey,
                ),
          ),
        );
      },
    );
  }

  test(
    'fresh partitions receive distinct account-scoped 256-bit keys',
    () async {
      final guestFile = File('${tempDir.path}/guest.sqlite');
      final accountFile = File('${tempDir.path}/account.sqlite');
      final account = LocalDataIdentity.authenticated('user-1');

      final guestKey = await manager.prepare(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      final accountKey = await manager.prepare(accountFile, account);

      expect(guestKey, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(accountKey, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(accountKey, isNot(guestKey));
      expect(await keys.read(const LocalDataIdentity.guest()), guestKey);
      expect(await keys.read(account), accountKey);
      expect(await guestFile.exists(), isFalse);
      expect(await accountFile.exists(), isFalse);
    },
  );

  test('plaintext database migrates before it is reopened', () async {
    final file = File('${tempDir.path}/chatapp.sqlite');
    await file.writeAsString('plain:conversation-data', flush: true);

    final key = await manager.prepare(file, const LocalDataIdentity.guest());

    expect(await file.readAsString(), 'encrypted:$key:conversation-data');
    expect(await File('${file.path}.encryption-staging').exists(), isFalse);
    expect(await File('${file.path}.encryption-rollback').exists(), isFalse);
    expect(driver.encryptedExports, 1);
  });

  test('existing encrypted database reopens without rewriting it', () async {
    const key =
        '000102030405060708090a0b0c0d0e0f'
        '101112131415161718191a1b1c1d1e1f';
    final file = File('${tempDir.path}/chatapp.sqlite');
    await file.writeAsString('encrypted:$key:stable-data', flush: true);
    await keys.write(const LocalDataIdentity.guest(), key);

    final reopened = await manager.prepare(
      file,
      const LocalDataIdentity.guest(),
    );

    expect(reopened, key);
    expect(await file.readAsString(), 'encrypted:$key:stable-data');
    expect(driver.encryptedExports, 0);
  });

  test('missing key fails closed without modifying encrypted data', () async {
    const payload = 'encrypted:lost-device-key:user-data';
    final file = File('${tempDir.path}/chatapp.sqlite');
    await file.writeAsString(payload, flush: true);

    await expectLater(
      manager.prepare(file, const LocalDataIdentity.guest()),
      throwsA(
        isA<DatabaseEncryptionException>().having(
          (error) => error.message,
          'message',
          contains('device key is unavailable'),
        ),
      ),
    );

    expect(await file.readAsString(), payload);
    expect(keys.values, isEmpty);
    expect(driver.encryptedExports, 0);
  });

  test('key persistence failure leaves plaintext database untouched', () async {
    final file = File('${tempDir.path}/chatapp.sqlite');
    await file.writeAsString('plain:keep-me', flush: true);
    keys.failWrites = true;

    await expectLater(
      manager.prepare(file, const LocalDataIdentity.guest()),
      throwsA(
        isA<DatabaseEncryptionException>().having(
          (error) => error.reason,
          'reason',
          DatabaseEncryptionReason.keyWriteFailed,
        ),
      ),
    );

    expect(await file.readAsString(), 'plain:keep-me');
    expect(driver.encryptedExports, 0);
    expect(
      logs.any(
        (line) =>
            line.contains('reason=key_write_failed') &&
            line.contains('errorCode=database_encryption_failed'),
      ),
      isTrue,
    );
  });

  test('unverified key write leaves plaintext database untouched', () async {
    final file = File('${tempDir.path}/chatapp.sqlite');
    await file.writeAsString('plain:keep-me', flush: true);
    keys.dropWrites = true;

    await expectLater(
      manager.prepare(file, const LocalDataIdentity.guest()),
      throwsA(
        isA<DatabaseEncryptionException>().having(
          (error) => error.message,
          'message',
          contains('could not be persisted'),
        ),
      ),
    );

    expect(await file.readAsString(), 'plain:keep-me');
    expect(driver.encryptedExports, 0);
    expect(
      logs.any(
        (line) =>
            line.contains('reason=key_not_durable') &&
            line.contains('errorCode=database_encryption_failed'),
      ),
      isTrue,
    );
  });

  test(
    'completed migration is committed after an interrupted cleanup',
    () async {
      const key =
          'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
          'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
      final file = File('${tempDir.path}/chatapp.sqlite');
      final rollback = File('${file.path}.encryption-rollback');
      await file.writeAsString('encrypted:$key:new-data', flush: true);
      await rollback.writeAsString('plain:old-data', flush: true);
      await keys.write(const LocalDataIdentity.guest(), key);

      await manager.prepare(file, const LocalDataIdentity.guest());

      expect(await file.readAsString(), 'encrypted:$key:new-data');
      expect(await rollback.exists(), isFalse);
      expect(driver.encryptedExports, 0);
    },
  );

  test(
    'interrupted install restores plaintext then retries migration',
    () async {
      const key =
          'cccccccccccccccccccccccccccccccc'
          'dddddddddddddddddddddddddddddddd';
      final file = File('${tempDir.path}/chatapp.sqlite');
      final staged = File('${file.path}.encryption-staging');
      final rollback = File('${file.path}.encryption-rollback');
      await staged.writeAsString('encrypted:$key:new-data', flush: true);
      await rollback.writeAsString('plain:old-data', flush: true);
      await keys.write(const LocalDataIdentity.guest(), key);

      await manager.prepare(file, const LocalDataIdentity.guest());

      expect(await file.readAsString(), 'encrypted:$key:old-data');
      expect(await staged.exists(), isFalse);
      expect(await rollback.exists(), isFalse);
      expect(driver.encryptedExports, 1);
    },
  );

  test('portable snapshot is plaintext and preserves logical data', () async {
    const key =
        'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee'
        'ffffffffffffffffffffffffffffffff';
    final source = File('${tempDir.path}/chatapp.sqlite');
    final destination = File('${tempDir.path}/backup.sqlite');
    await source.writeAsString('encrypted:$key:portable-data', flush: true);
    await keys.write(const LocalDataIdentity.guest(), key);

    await manager.createPortableSnapshot(
      source,
      destination,
      const LocalDataIdentity.guest(),
    );

    expect(await destination.readAsString(), 'plain:portable-data');
    expect(driver.plaintextExports, 1);
  });

  test('at-rest snapshot stays encrypted and preserves logical data', () async {
    const key =
        'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee'
        'ffffffffffffffffffffffffffffffff';
    final source = File('${tempDir.path}/chatapp.sqlite');
    final destination = File('${tempDir.path}/recovery.sqlite');
    await source.writeAsString('encrypted:$key:recovery-data', flush: true);
    await keys.write(const LocalDataIdentity.guest(), key);

    await manager.createEncryptedSnapshot(
      source,
      destination,
      const LocalDataIdentity.guest(),
    );

    expect(await destination.readAsString(), 'encrypted:$key:recovery-data');
    expect(driver.encryptedSnapshots, 1);
  });

  test('malformed persisted key is rejected rather than replaced', () async {
    final file = File('${tempDir.path}/chatapp.sqlite');
    await file.writeAsString('plain:keep-me', flush: true);
    keys.values[const LocalDataIdentity.guest()] = 'malformed';

    await expectLater(
      manager.prepare(file, const LocalDataIdentity.guest()),
      throwsA(
        isA<DatabaseEncryptionException>().having(
          (error) => error.message,
          'message',
          contains('malformed'),
        ),
      ),
    );

    expect(await file.readAsString(), 'plain:keep-me');
    expect(
      logs.any(
        (line) =>
            line.contains('reason=malformed_key') &&
            line.contains('errorCode=database_encryption_failed'),
      ),
      isTrue,
    );
  });

  test('key deletion is verified before account erasure can finish', () async {
    const identity = LocalDataIdentity.guest();
    const key =
        '000102030405060708090a0b0c0d0e0f'
        '101112131415161718191a1b1c1d1e1f';
    await keys.write(identity, key);
    keys.dropDeletes = true;

    await expectLater(
      manager.deleteKey(identity),
      throwsA(
        isA<DatabaseEncryptionException>().having(
          (error) => error.message,
          'message',
          contains('could not be deleted'),
        ),
      ),
    );
    expect(await keys.read(identity), key);
  });

  test('secure storage keys use the existing account namespace contract', () {
    final store = SecureDatabaseEncryptionKeyStore();
    final account = LocalDataIdentity.authenticated('user-1');

    expect(
      store.physicalKeyForTesting(const LocalDataIdentity.guest()),
      'database_encryption_key_v1',
    );
    expect(
      store.physicalKeyForTesting(account),
      'local_data_account_v1.${account.namespace}.database_encryption_key_v1',
    );
  });

  test(
    'SQLCipher exports round-trip through the real database isolate',
    () async {
      const key =
          '0123456789abcdef0123456789abcdef'
          '0123456789abcdef0123456789abcdef';
      const payloadBytes = 8 * 1024 * 1024;
      const cipherDriver = SqlCipherDatabaseDriver();
      final plaintextSource = File('${tempDir.path}/plaintext-source.sqlite');
      final encryptedCopy = File('${tempDir.path}/encrypted-copy.sqlite');
      final encryptedSnapshot = File(
        '${tempDir.path}/encrypted-snapshot.sqlite',
      );
      final plaintextCopy = File('${tempDir.path}/plaintext-copy.sqlite');

      final sourceDatabase = sqlite.sqlite3.open(plaintextSource.path);
      try {
        sourceDatabase.execute(
          'CREATE TABLE payloads (id INTEGER PRIMARY KEY, payload BLOB)',
        );
        sourceDatabase.execute(
          'INSERT INTO payloads (payload) VALUES (zeroblob($payloadBytes))',
        );
        sourceDatabase.execute('PRAGMA user_version = 17');
      } finally {
        sourceDatabase.close();
      }

      // Keep the production runner installed. This simultaneously exercises
      // native-library resolution and SQLCipher work in a spawned isolate.
      resetDatabaseWorkRunnerForTesting();
      await cipherDriver.ensureAvailable();
      var timerTicks = 0;
      final timer = Timer.periodic(
        const Duration(milliseconds: 1),
        (_) => timerTicks++,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      timerTicks = 0;
      await cipherDriver.exportEncryptedCopy(
        plaintextSource,
        encryptedCopy,
        key,
      );
      timer.cancel();

      // This proves scheduling during a controlled native export, not device
      // frame smoothness; device validation remains the UI acceptance gate.
      expect(timerTicks, greaterThanOrEqualTo(5));
      expect(await cipherDriver.canReadEncrypted(encryptedCopy, key), isTrue);

      await cipherDriver.exportEncryptedSnapshot(
        encryptedCopy,
        encryptedSnapshot,
        key,
      );
      expect(
        await cipherDriver.canReadEncrypted(encryptedSnapshot, key),
        isTrue,
      );

      await cipherDriver.exportPlaintextCopy(
        encryptedSnapshot,
        plaintextCopy,
        key,
      );
      expect(await cipherDriver.canReadPlaintext(plaintextCopy), isTrue);

      final restored = sqlite.sqlite3.open(
        plaintextCopy.path,
        mode: sqlite.OpenMode.readOnly,
      );
      try {
        expect(restored.select('PRAGMA quick_check').single.columnAt(0), 'ok');
        expect(restored.select('PRAGMA user_version').single.columnAt(0), 17);
        expect(
          restored
              .select('SELECT length(payload) FROM payloads')
              .single
              .columnAt(0),
          payloadBytes,
        );
      } finally {
        restored.close();
      }
    },
  );

  for (final mode in [
    'encrypted copy',
    'encrypted snapshot',
    'plaintext copy',
  ]) {
    test('SQLCipher $mode rolls back an incomplete schema export', () async {
      const key =
          '0123456789abcdef0123456789abcdef'
          '0123456789abcdef0123456789abcdef';
      const cipherDriver = SqlCipherDatabaseDriver();
      final encryptedSource = mode != 'encrypted copy';
      final encryptedDestination = mode != 'plaintext copy';
      final source = File('${tempDir.path}/failed-export-source.sqlite');
      final destination = File('${tempDir.path}/failed-export-target.sqlite');
      await cipherDriver.ensureAvailable();

      final sourceDatabase = sqlite.sqlite3.open(source.path);
      try {
        if (encryptedSource) unlockSqlCipherDatabase(sourceDatabase, key);
        sourceDatabase.createFunction(
          functionName: 'fixture_accept_value',
          function: (_) => 1,
          argumentCount: const sqlite.AllowedArgumentCount(1),
          deterministic: true,
          directOnly: false,
        );
        sourceDatabase.execute(
          'CREATE TABLE first_payload (id INTEGER PRIMARY KEY)',
        );
        sourceDatabase.execute('INSERT INTO first_payload VALUES (41)');
        sourceDatabase.execute(
          'CREATE TABLE requires_fixture_function '
          '(id INTEGER CHECK (fixture_accept_value(id)))',
        );
        sourceDatabase.execute(
          'INSERT INTO requires_fixture_function VALUES (7)',
        );
        sourceDatabase.execute('PRAGMA user_version = 17');
        expect(
          sourceDatabase
              .select("SELECT name FROM sqlite_schema WHERE type = 'table'")
              .map((row) => row.columnAt(0)),
          ['first_payload', 'requires_fixture_function'],
        );
      } finally {
        // Function registration belongs to this handle only. The real export
        // creates the first table before resolving the unavailable CHECK
        // function in the next CREATE TABLE statement.
        sourceDatabase.close();
      }

      final export = switch (mode) {
        'encrypted copy' => cipherDriver.exportEncryptedCopy(
          source,
          destination,
          key,
        ),
        'encrypted snapshot' => cipherDriver.exportEncryptedSnapshot(
          source,
          destination,
          key,
        ),
        _ => cipherDriver.exportPlaintextCopy(source, destination, key),
      };
      await expectLater(
        export,
        throwsA(
          isA<sqlite.SqliteException>().having(
            (error) => error.message,
            'message',
            contains('no such function: fixture_accept_value'),
          ),
        ),
      );

      expect(await destination.exists(), isTrue);
      final failedTarget = sqlite.sqlite3.open(
        destination.path,
        mode: sqlite.OpenMode.readOnly,
      );
      try {
        if (encryptedDestination) unlockSqlCipherDatabase(failedTarget, key);
        expect(failedTarget.select('SELECT name FROM sqlite_schema'), isEmpty);
        expect(
          failedTarget.select('PRAGMA user_version').single.columnAt(0),
          0,
        );
        expect(
          failedTarget.select('PRAGMA quick_check').single.columnAt(0),
          'ok',
        );
      } finally {
        failedTarget.close();
      }

      final unchangedSource = sqlite.sqlite3.open(
        source.path,
        mode: sqlite.OpenMode.readOnly,
      );
      try {
        if (encryptedSource) unlockSqlCipherDatabase(unchangedSource, key);
        expect(
          unchangedSource
              .select('SELECT id FROM first_payload')
              .single
              .columnAt(0),
          41,
        );
        expect(
          unchangedSource
              .select('SELECT id FROM requires_fixture_function')
              .single
              .columnAt(0),
          7,
        );
        expect(
          unchangedSource.select('PRAGMA user_version').single.columnAt(0),
          17,
        );
      } finally {
        unchangedSource.close();
      }
    });
  }
}

final class _MemoryKeyStore implements DatabaseEncryptionKeyStore {
  final values = <LocalDataIdentity, String>{};
  bool failWrites = false;
  bool dropWrites = false;
  bool dropDeletes = false;

  @override
  Future<void> delete(LocalDataIdentity identity) async {
    if (dropDeletes) return;
    values.remove(identity);
  }

  @override
  Future<String?> read(LocalDataIdentity identity) async => values[identity];

  @override
  Future<void> write(LocalDataIdentity identity, String keyHex) async {
    if (failWrites) throw StateError('secure storage unavailable');
    if (dropWrites) return;
    values[identity] = keyHex;
  }
}

final class _FakeCipherDriver implements DatabaseCipherDriver {
  int encryptedExports = 0;
  int plaintextExports = 0;
  int encryptedSnapshots = 0;

  @override
  Future<void> ensureAvailable() async {}

  @override
  Future<bool> canReadEncrypted(File file, String keyHex) async {
    if (!await file.exists()) return false;
    return (await file.readAsString()).startsWith('encrypted:$keyHex:');
  }

  @override
  Future<bool> canReadPlaintext(File file) async {
    if (!await file.exists()) return false;
    return (await file.readAsString()).startsWith('plain:');
  }

  @override
  Future<void> exportEncryptedCopy(
    File plaintextSource,
    File encryptedDestination,
    String keyHex,
  ) async {
    encryptedExports++;
    final source = await plaintextSource.readAsString();
    if (!source.startsWith('plain:')) throw StateError('not plaintext');
    await encryptedDestination.writeAsString(
      'encrypted:$keyHex:${source.substring('plain:'.length)}',
      flush: true,
    );
  }

  @override
  Future<void> exportEncryptedSnapshot(
    File encryptedSource,
    File encryptedDestination,
    String keyHex,
  ) async {
    encryptedSnapshots++;
    final source = await encryptedSource.readAsString();
    final prefix = 'encrypted:$keyHex:';
    if (!source.startsWith(prefix)) throw StateError('wrong key');
    await encryptedDestination.writeAsString(source, flush: true);
  }

  @override
  Future<void> exportPlaintextCopy(
    File encryptedSource,
    File plaintextDestination,
    String keyHex,
  ) async {
    plaintextExports++;
    final source = await encryptedSource.readAsString();
    final prefix = 'encrypted:$keyHex:';
    if (!source.startsWith(prefix)) throw StateError('wrong key');
    await plaintextDestination.writeAsString(
      'plain:${source.substring(prefix.length)}',
      flush: true,
    );
  }
}
