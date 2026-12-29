// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:unboundchat/core/database/database_key_durability.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const storageChannel = MethodChannel(
    'plugins.it_nomads.com/flutter_secure_storage',
  );
  const durabilityChannel = MethodChannel(
    'com.marko.unboundchat/database_key_durability',
  );
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory root;
  late List<String> logs;

  setUp(() async {
    root = await Directory(
      '${Directory.current.path}/build',
    ).createTemp('l180-key-safety-');
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(storageChannel, null);
    messenger.setMockMethodCallHandler(durabilityChannel, null);
    AppLogger.instance.clearSessionSink();
    await root.delete(recursive: true);
  });

  Future<File> hotDatabase(String? key) async {
    final source = File('${root.path}/interrupted.sqlite');
    final file = File('${root.path}/chatapp.sqlite');
    final database = sqlite.sqlite3.open(source.path);
    try {
      if (key != null) unlockSqlCipherDatabase(database, key);
      database.execute('PRAGMA journal_mode=DELETE');
      database.execute('PRAGMA synchronous=FULL');
      database.execute('PRAGMA cache_size=5');
      database.execute('CREATE TABLE proof (id INTEGER, payload BLOB)');
      database.execute('INSERT INTO proof VALUES (1, zeroblob(100000))');
      database.execute('BEGIN IMMEDIATE');
      database.execute('UPDATE proof SET id=2, payload=randomblob(100000)');
      // Copy disk state while the transaction is live: no native connection
      // owns the copied journal, exactly as after process termination.
      await source.copy(file.path);
      await File('${source.path}-journal').copy('${file.path}-journal');
    } finally {
      database.close();
    }
    return file;
  }

  test(
    'credential store first cannot enable reset for the database key',
    () async {
      bool? cachedReset;
      var resets = 0;
      // The mock messenger turns a thrown test failure into a platform error,
      // so every call is recorded here and asserted after the calls return.
      final calls = <(String, Object?)>[];
      messenger.setMockMethodCallHandler(storageChannel, (call) async {
        final args = (call.arguments as Map).cast<String, dynamic>();
        calls.add((call.method, args['key']));
        cachedReset ??= (args['options'] as Map)['resetOnError'] == 'true';
        if (call.method == 'read') {
          if (cachedReset!) {
            resets++;
            return null;
          }
          throw PlatformException(code: 'read_failed');
        }
        return null;
      });
      await expectLater(
        SecureStorageService().readCodexCredentials(),
        throwsA(isA<Exception>()),
      );
      await expectLater(
        SecureDatabaseEncryptionKeyStore().read(
          const LocalDataIdentity.guest(),
        ),
        throwsA(isA<Exception>()),
      );
      expect(calls, [
        (
          'read',
          SecureStorageService().physicalKeyForTesting(
            'chatgpt_codex_credentials_v1',
          ),
        ),
        (
          'read',
          SecureDatabaseEncryptionKeyStore().physicalKeyForTesting(
            const LocalDataIdentity.guest(),
          ),
        ),
      ], reason: 'a failed read must never be followed by a write or delete');
      expect(cachedReset, isFalse);
      expect(resets, 0);
      expect(
        logs.where(
          (line) =>
              line.contains('event=storage.secure_storage_read.failed') &&
              line.contains('errorCode=secure_storage_read_failed'),
        ),
        hasLength(2),
      );
    },
  );

  test(
    'a new manager reconfirms a surviving key before creating a database',
    () async {
      String? key;
      var flushes = 0;
      messenger.setMockMethodCallHandler(storageChannel, (call) async {
        final args = (call.arguments as Map).cast<String, dynamic>();
        if (call.method == 'read') return key;
        if (call.method == 'write') key = args['value'] as String;
        return null;
      });
      messenger.setMockMethodCallHandler(durabilityChannel, (_) async {
        flushes++;
        return flushes == 1;
      });
      final file = File('${root.path}/chatapp.sqlite');
      final first = DatabaseEncryptionManager(
        durability: DatabaseKeyDurability(isAndroid: true),
      );
      await first.prepare(file, const LocalDataIdentity.guest());
      // Power loss after the key confirmation but before opening SQLCipher.
      expect(await file.exists(), isFalse);
      final cold = DatabaseEncryptionManager(
        durability: DatabaseKeyDurability(isAndroid: true),
      );
      await expectLater(
        cold.prepare(file, const LocalDataIdentity.guest()),
        throwsA(
          isA<DatabaseEncryptionException>().having(
            (e) => e.reason,
            'reason',
            DatabaseEncryptionReason.keyNotDurable,
          ),
        ),
      );
      expect(flushes, 2);
      expect(await file.exists(), isFalse);
      final savedKey = key;
      messenger.setMockMethodCallHandler(durabilityChannel, (_) async => true);
      final reopenedKey = await cold.prepare(
        file,
        const LocalDataIdentity.guest(),
      );
      expect(reopenedKey, savedKey);
      final opened = sqlite.sqlite3.open(file.path);
      try {
        unlockSqlCipherDatabase(opened, reopenedKey);
        opened.execute('CREATE TABLE proof (id INTEGER)');
      } finally {
        opened.close();
      }
      expect(await file.length(), greaterThan(0));
      expect(
        logs.any(
          (line) =>
              line.contains('event=storage.database_key_durability.failed'),
        ),
        isTrue,
      );
    },
  );

  test(
    'surviving key must be committed before plaintext migration creates ciphertext',
    () async {
      final key = List.filled(64, '1').join();
      messenger.setMockMethodCallHandler(storageChannel, (call) async {
        expect(call.method, 'read');
        return key;
      });
      var committed = false;
      messenger.setMockMethodCallHandler(durabilityChannel, (_) async {
        return committed;
      });
      final file = File('${root.path}/chatapp.sqlite');
      final plaintext = sqlite.sqlite3.open(file.path);
      try {
        plaintext.execute('CREATE TABLE proof (id INTEGER)');
        plaintext.execute('INSERT INTO proof VALUES (1)');
      } finally {
        plaintext.close();
      }
      final original = await file.readAsBytes();
      final manager = DatabaseEncryptionManager(
        durability: DatabaseKeyDurability(isAndroid: true),
      );
      await expectLater(
        manager.prepare(file, const LocalDataIdentity.guest()),
        throwsA(
          isA<DatabaseEncryptionException>().having(
            (error) => error.reason,
            'reason',
            DatabaseEncryptionReason.keyNotDurable,
          ),
        ),
      );
      expect(await file.readAsBytes(), original);
      for (final suffix in ['.encryption-staging', '.encryption-rollback']) {
        expect(await File('${file.path}$suffix').exists(), isFalse);
      }
      expect(
        logs.any(
          (line) =>
              line.contains('event=storage.database_key_durability.failed') &&
              line.contains('reason=key_not_durable') &&
              line.contains('errorCode=database_encryption_failed'),
        ),
        isTrue,
      );
      committed = true;
      expect(await manager.prepare(file, const LocalDataIdentity.guest()), key);
      final encrypted = sqlite.sqlite3.open(file.path);
      try {
        unlockSqlCipherDatabase(encrypted, key);
        expect(encrypted.select('SELECT id FROM proof').single['id'], 1);
      } finally {
        encrypted.close();
      }
      // A headless engine may lack the foreground durability channel. Opening
      // existing ciphertext must not depend on confirming a new key write.
      messenger.setMockMethodCallHandler(durabilityChannel, null);
      expect(
        await DatabaseEncryptionManager(
          durability: DatabaseKeyDurability(isAndroid: true),
        ).prepare(file, const LocalDataIdentity.guest()),
        key,
      );
    },
  );

  test(
    'read-back after commit must still match before database creation',
    () async {
      String? key;
      messenger.setMockMethodCallHandler(storageChannel, (call) async {
        final args = (call.arguments as Map).cast<String, dynamic>();
        if (call.method == 'read') return key;
        if (call.method == 'write') key = args['value'] as String;
        return null;
      });
      messenger.setMockMethodCallHandler(durabilityChannel, (_) async {
        key = null;
        return true;
      });
      final file = File('${root.path}/chatapp.sqlite');
      await expectLater(
        DatabaseEncryptionManager(
          durability: DatabaseKeyDurability(isAndroid: true),
        ).prepare(file, const LocalDataIdentity.guest()),
        throwsA(
          isA<DatabaseEncryptionException>().having(
            (e) => e.reason,
            'reason',
            DatabaseEncryptionReason.keyNotDurable,
          ),
        ),
      );
      expect(await file.exists(), isFalse);
      expect(
        logs.any(
          (line) =>
              line.contains('event=storage.database_key_durability.failed'),
        ),
        isTrue,
      );
    },
  );

  test(
    'a hot rollback journal with the surviving key recovers on startup',
    () async {
      final key = List.filled(64, '1').join();
      messenger.setMockMethodCallHandler(storageChannel, (_) async => key);
      final file = await hotDatabase(key);
      final readOnly = sqlite.sqlite3.open(
        file.path,
        mode: sqlite.OpenMode.readOnly,
      );
      try {
        expect(
          () => unlockSqlCipherDatabase(readOnly, key),
          throwsA(
            isA<sqlite.SqliteException>().having(
              (e) => e.extendedResultCode,
              'hot rollback journal',
              776,
            ),
          ),
        );
      } finally {
        readOnly.close();
      }
      expect(
        await DatabaseEncryptionManager().prepare(
          file,
          const LocalDataIdentity.guest(),
        ),
        key,
      );
      final recovered = sqlite.sqlite3.open(file.path);
      try {
        unlockSqlCipherDatabase(recovered, key);
        expect(recovered.select('SELECT id FROM proof').single['id'], 1);
        expect(recovered.select('PRAGMA quick_check').single.columnAt(0), 'ok');
      } finally {
        recovered.close();
      }
      expect(
        logs.any(
          (line) => line.contains('event=storage.database_journal_recovery.ok'),
        ),
        isTrue,
      );
    },
  );

  for (final survivingKey in [false, true]) {
    test(
      'hot plaintext journal recovers before encryption key=$survivingKey',
      () async {
        final file = await hotDatabase(null);
        String? savedKey = survivingKey ? List.filled(64, '1').join() : null;
        messenger.setMockMethodCallHandler(storageChannel, (call) async {
          if (call.method == 'read') return savedKey;
          if (call.method == 'write') {
            savedKey = (call.arguments as Map)['value'] as String;
          }
          return null;
        });
        final key = await DatabaseEncryptionManager().prepare(
          file,
          const LocalDataIdentity.guest(),
        );
        final opened = sqlite.sqlite3.open(file.path);
        try {
          unlockSqlCipherDatabase(opened, key);
          expect(opened.select('SELECT id FROM proof').single['id'], 1);
        } finally {
          opened.close();
        }
        expect(
          logs.where(
            (line) =>
                line.contains('event=storage.database_journal_recovery.ok'),
          ),
          hasLength(1),
        );
        expect(await File('${file.path}-journal').exists(), false);
      },
    );
  }

  test(
    'a hot journal with a missing key never triggers rollback or replacement',
    () async {
      final file = await hotDatabase(List.filled(64, '1').join());
      final journal = File('${file.path}-journal');
      final before = await file.readAsBytes();
      final journalBefore = await journal.readAsBytes();
      messenger.setMockMethodCallHandler(storageChannel, (_) async => null);
      await expectLater(
        DatabaseEncryptionManager().prepare(
          file,
          const LocalDataIdentity.guest(),
        ),
        throwsA(
          isA<DatabaseEncryptionException>().having(
            (e) => e.reason,
            'reason',
            DatabaseEncryptionReason.missingKey,
          ),
        ),
      );
      expect(await file.readAsBytes(), before);
      expect(await journal.readAsBytes(), journalBefore);
      expect(
        logs.any((line) => line.contains('database_journal_recovery')),
        isFalse,
      );
      expect(
        logs.any(
          (line) =>
              line.contains('reason=missing_key') &&
              line.contains('recoveryDisposition=preserved') &&
              line.contains('emptinessProof=unavailable'),
        ),
        isTrue,
      );
    },
  );

  test(
    'journal recovery with a wrong key never destroys committed data',
    () async {
      final key = List.filled(64, '1').join();
      final file = await hotDatabase(key);
      var activeKey = List.filled(64, '2').join();
      messenger.setMockMethodCallHandler(
        storageChannel,
        (_) async => activeKey,
      );
      await expectLater(
        DatabaseEncryptionManager().prepare(
          file,
          const LocalDataIdentity.guest(),
        ),
        throwsA(isA<DatabaseEncryptionException>()),
      );
      activeKey = key;
      await DatabaseEncryptionManager().prepare(
        file,
        const LocalDataIdentity.guest(),
      );
      final database = sqlite.sqlite3.open(file.path);
      try {
        unlockSqlCipherDatabase(database, key);
        expect(database.select('SELECT id FROM proof').single['id'], 1);
        expect(database.select('PRAGMA quick_check').single.columnAt(0), 'ok');
      } finally {
        database.close();
      }
    },
  );

  if (Platform.isLinux) {
    for (final plaintext in [false, true]) {
      test(
        'failed native journal recovery preserves bytes and reports its outcome plaintext=$plaintext',
        () async {
          final key = plaintext ? null : List.filled(64, '1').join();
          final file = await hotDatabase(key);
          final journal = File('${file.path}-journal');
          final before = await file.readAsBytes();
          final journalBefore = await journal.readAsBytes();
          messenger.setMockMethodCallHandler(storageChannel, (_) async => key);
          expect((await Process.run('chmod', ['400', file.path])).exitCode, 0);
          try {
            await expectLater(
              DatabaseEncryptionManager().prepare(
                file,
                const LocalDataIdentity.guest(),
              ),
              throwsA(
                isA<DatabaseEncryptionException>().having(
                  (e) => e.reason,
                  'reason',
                  DatabaseEncryptionReason.decryptFailed,
                ),
              ),
            );
            expect(await file.readAsBytes(), before);
            expect(await journal.readAsBytes(), journalBefore);
            expect(
              logs.any(
                (line) =>
                    line.contains(
                      'event=storage.database_journal_recovery.failed',
                    ) &&
                    line.contains('reason=journal_recovery_failed') &&
                    line.contains('errorType=') &&
                    line.contains('errorCode=database_encryption_failed'),
              ),
              isTrue,
            );
          } finally {
            expect(
              (await Process.run('chmod', ['600', file.path])).exitCode,
              0,
            );
          }
        },
      );
    }
  }

  for (final mainExists in [false, true]) {
    for (final suffix in [
      '-wal',
      '-journal',
      '-shm',
      for (final generation in ['.encryption-staging', '.encryption-rollback'])
        for (final sidecar in ['-wal', '-journal', '-shm'])
          '$generation$sidecar',
    ]) {
      test(
        'missing key preserves a $suffix sidecar with empty main=$mainExists',
        () async {
          final file = File('${root.path}/chatapp.sqlite');
          if (mainExists) await file.writeAsBytes([], flush: true);
          final sidecar = File('${file.path}$suffix');
          await sidecar.writeAsBytes([3, 1, 4], flush: true);
          var writes = 0;
          messenger.setMockMethodCallHandler(storageChannel, (call) async {
            if (call.method == 'write') writes++;
            return null;
          });
          await expectLater(
            DatabaseEncryptionManager().prepare(
              file,
              const LocalDataIdentity.guest(),
            ),
            throwsA(
              isA<DatabaseEncryptionException>().having(
                (e) => e.reason,
                'reason',
                DatabaseEncryptionReason.missingKey,
              ),
            ),
          );
          expect(writes, 0);
          expect(await file.exists(), mainExists);
          if (mainExists) expect(await file.length(), 0);
          expect(await sidecar.readAsBytes(), [3, 1, 4]);
          expect(
            logs.any(
              (line) =>
                  line.contains('reason=missing_key') &&
                  line.contains('recoveryDisposition=preserved') &&
                  line.contains('errorCode=database_encryption_failed'),
            ),
            isTrue,
          );
          if (suffix.startsWith('.encryption-')) {
            final field = suffix.startsWith('.encryption-staging')
                ? 'stagingPresent=true'
                : 'rollbackPresent=true';
            expect(
              logs.any(
                (line) =>
                    line.contains('reason=missing_key') && line.contains(field),
              ),
              isTrue,
            );
          }
        },
      );
    }
  }

  for (final mainExists in [false, true]) {
    for (final suffixes in [
      ['.encryption-staging'],
      ['.encryption-rollback'],
      ['.encryption-staging', '.encryption-rollback'],
    ]) {
      test(
        'missing key preserves migration artifacts $suffixes main=$mainExists',
        () async {
          final file = File('${root.path}/chatapp.sqlite');
          if (mainExists) await file.writeAsBytes([1, 2, 3], flush: true);
          for (final suffix in suffixes) {
            await File(
              '${file.path}$suffix',
            ).writeAsBytes([3, 1, 4], flush: true);
          }
          var writes = 0;
          messenger.setMockMethodCallHandler(storageChannel, (call) async {
            if (call.method == 'write') writes++;
            return null;
          });
          await expectLater(
            DatabaseEncryptionManager().prepare(
              file,
              const LocalDataIdentity.guest(),
            ),
            throwsA(
              isA<DatabaseEncryptionException>().having(
                (e) => e.reason,
                'reason',
                DatabaseEncryptionReason.missingKey,
              ),
            ),
          );
          expect(writes, 0);
          expect(await file.exists(), mainExists);
          if (mainExists) expect(await file.readAsBytes(), [1, 2, 3]);
          for (final suffix in suffixes) {
            expect(await File('${file.path}$suffix').readAsBytes(), [3, 1, 4]);
          }
          expect(
            logs.any(
              (line) =>
                  line.contains('reason=missing_key') &&
                  line.contains('recoveryDisposition=preserved'),
            ),
            isTrue,
          );
        },
      );
    }
  }

  for (final succeeds in [true, false]) {
    test('new key flush=$succeeds gates real database creation', () async {
      final order = <String>[];
      String? key;
      messenger.setMockMethodCallHandler(storageChannel, (call) async {
        final args = (call.arguments as Map).cast<String, dynamic>();
        if (call.method == 'read') {
          order.add(key == null ? 'initial-read' : 'read-back');
          return key;
        }
        if (call.method == 'write') {
          order.add('write');
          key = args['value'] as String;
        }
        return null;
      });
      messenger.setMockMethodCallHandler(durabilityChannel, (call) async {
        expect(call.method, 'flush');
        order.add('flush');
        return succeeds;
      });
      final manager = DatabaseEncryptionManager(
        durability: DatabaseKeyDurability(isAndroid: true),
      );
      final file = File('${root.path}/chatapp.sqlite');
      Future<void> open() async {
        final key = await manager.prepare(
          file,
          const LocalDataIdentity.guest(),
        );
        order.add('create');
        final database = sqlite.sqlite3.open(file.path);
        try {
          unlockSqlCipherDatabase(database, key);
          database.execute('CREATE TABLE proof (id INTEGER)');
        } finally {
          database.close();
        }
      }

      if (succeeds) {
        await open();
        expect(order, [
          'initial-read',
          'write',
          'read-back',
          'flush',
          'read-back',
          'create',
        ]);
        expect(await file.length(), greaterThan(0));
        order.clear();
        await manager.prepare(file, const LocalDataIdentity.guest());
        expect(order, ['read-back']);
      } else {
        await expectLater(
          open(),
          throwsA(
            isA<DatabaseEncryptionException>().having(
              (e) => e.fields['reason']?.encoded,
              'reason',
              'key_not_durable',
            ),
          ),
        );
        expect(order, ['initial-read', 'write', 'read-back', 'flush']);
        expect(await file.exists(), isFalse);
        expect(
          logs.any(
            (line) =>
                line.contains('event=storage.database_key_durability.failed') &&
                line.contains('reason=key_not_durable') &&
                line.contains('errorCode=database_encryption_failed'),
          ),
          isTrue,
        );
        // A failed flush leaves an in-memory key. Retry must flush it again.
        messenger.setMockMethodCallHandler(durabilityChannel, (call) async {
          order.add('retry-flush');
          return true;
        });
        await open();
        expect(order.sublist(4), [
          'read-back',
          'retry-flush',
          'read-back',
          'create',
        ]);
      }
    });
  }

  test(
    'missing durability channel blocks creation and stays retryable',
    () async {
      String? key;
      messenger.setMockMethodCallHandler(storageChannel, (call) async {
        final args = (call.arguments as Map).cast<String, dynamic>();
        if (call.method == 'read') return key;
        if (call.method == 'write') key = args['value'] as String;
        return null;
      });
      final file = File('${root.path}/chatapp.sqlite');
      final manager = DatabaseEncryptionManager(
        durability: DatabaseKeyDurability(isAndroid: true),
      );
      await expectLater(
        manager.prepare(file, const LocalDataIdentity.guest()),
        throwsA(
          isA<DatabaseEncryptionException>().having(
            (e) => e.reason,
            'reason',
            DatabaseEncryptionReason.keyNotDurable,
          ),
        ),
      );
      expect(await file.exists(), isFalse);
      expect(
        logs.any(
          (line) =>
              line.contains('event=storage.database_key_durability.failed') &&
              line.contains('reason=key_not_durable') &&
              line.contains('causeType=ApplicationError'),
        ),
        isTrue,
      );
      messenger.setMockMethodCallHandler(durabilityChannel, (_) async => true);
      expect(await manager.prepare(file, const LocalDataIdentity.guest()), key);
    },
  );

  test('wrong key keeps native SQLite codes and all file bytes', () async {
    final key = List.filled(64, '1').join();
    final wrongKey = List.filled(64, '2').join();
    messenger.setMockMethodCallHandler(
      storageChannel,
      (call) async => wrongKey,
    );
    final file = File('${root.path}/chatapp.sqlite');
    final database = sqlite.sqlite3.open(file.path);
    unlockSqlCipherDatabase(database, key);
    database.execute('CREATE TABLE proof (id INTEGER)');
    database.close();
    final original = await file.readAsBytes();
    final sidecar = File('${file.path}-shm');
    await sidecar.writeAsBytes([9, 8, 7], flush: true);
    await expectLater(
      DatabaseEncryptionManager().prepare(
        file,
        const LocalDataIdentity.guest(),
      ),
      throwsA(
        isA<DatabaseEncryptionException>()
            .having(
              (e) => e.reason,
              'reason',
              DatabaseEncryptionReason.decryptFailed,
            )
            .having((e) => e.sqliteCode, 'primary SQLite code', 26)
            .having((e) => e.sqliteExtendedCode, 'extended SQLite code', 26),
      ),
    );
    expect(await file.readAsBytes(), original);
    expect(await sidecar.readAsBytes(), [9, 8, 7]);
    final failure = logs.singleWhere(
      (line) => line.contains('event=storage.database_key_prepare.failed'),
    );
    expect(failure, contains('identityKind=guest'));
    expect(failure, contains('reason=decrypt_failed'));
    expect(failure, contains('sqliteCode=26'));
    expect(failure, contains('sqliteExtendedCode=26'));
    expect(failure, contains('databaseExists=true'));
    expect(failure, contains('databaseBytes=${original.length}'));
    expect(failure, contains('shmPresent=true'));
    expect(logs.any((line) => line.contains('keyPresence=present')), isTrue);
  });

  for (final databaseExists in [false, true]) {
    test(
      'unreadable key never resets storage or creates a replacement db=$databaseExists',
      () async {
        var writes = 0;
        var resets = 0;
        messenger.setMockMethodCallHandler(storageChannel, (call) async {
          final args = (call.arguments as Map).cast<String, dynamic>();
          if (call.method == 'read') {
            // Model the installed plugin: resetOnError=true erases and returns
            // missing, whereas false preserves the bytes and reports the fault.
            if ((args['options'] as Map)['resetOnError'] == 'true') {
              resets++;
              return null;
            }
            throw PlatformException(code: 'read_failed');
          }
          if (call.method == 'write') writes++;
          return null;
        });
        final file = File('${root.path}/chatapp.sqlite');
        if (databaseExists) {
          await file.writeAsBytes([1, 2, 3, 4], flush: true);
        }
        final manager = DatabaseEncryptionManager();
        await expectLater(
          manager.prepare(file, const LocalDataIdentity.guest()),
          throwsA(
            isA<DatabaseEncryptionException>().having(
              (e) => e.fields['reason']?.encoded,
              'reason',
              'key_store_unreadable',
            ),
          ),
        );
        expect(resets, 0);
        expect(writes, 0);
        expect(await file.exists(), databaseExists);
        if (databaseExists) {
          expect(await file.readAsBytes(), [1, 2, 3, 4]);
        }
        expect(
          logs.any(
            (line) =>
                line.contains('keyPresence=unreadable') &&
                line.contains('reason=key_store_unreadable') &&
                line.contains('errorCode=database_encryption_failed'),
          ),
          isTrue,
        );
      },
    );
  }
}
