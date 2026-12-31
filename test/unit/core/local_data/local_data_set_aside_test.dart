// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/database/database_key_durability.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_set_aside.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const _guest = LocalDataIdentity.guest();
const _rawMalformed = 'synthetic-malformed-key-fixture';
const _valid =
    '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f';
final _date = DateTime.utc(2026, 10, 25, 12);

class _Keys
    implements DatabaseEncryptionKeyStore, DatabaseEncryptionSetAsideKeyStore {
  String? active;
  final saved = <String, String>{};
  bool refuseCopy = false;
  bool corruptRead = false;
  @override
  Future<String?> read(LocalDataIdentity identity) async => active;
  @override
  Future<void> write(LocalDataIdentity identity, String value) async =>
      active = value;
  @override
  Future<void> delete(LocalDataIdentity identity) async {
    active = null;
  }

  @override
  Future<String?> readSetAside(
    LocalDataIdentity identity,
    String timestamp,
  ) async => corruptRead ? null : saved[timestamp];
  @override
  Future<void> writeSetAside(
    LocalDataIdentity identity,
    String timestamp,
    String value,
  ) async {
    if (refuseCopy) throw StateError('fixture copy refused');
    saved[timestamp] = value;
  }
}

void main() {
  late Directory root;
  late File database;
  late _Keys keys;
  late List<String> logs;
  const names = [
    'chatapp.sqlite',
    'chatapp.sqlite-wal',
    'chatapp.sqlite-shm',
    'chatapp.sqlite-journal',
    'chatapp.sqlite.encryption-staging',
    'chatapp.sqlite.encryption-staging-wal',
    'chatapp.sqlite.encryption-staging-shm',
    'chatapp.sqlite.encryption-staging-journal',
    'chatapp.sqlite.encryption-rollback',
    'chatapp.sqlite.encryption-rollback-wal',
    'chatapp.sqlite.encryption-rollback-shm',
    'chatapp.sqlite.encryption-rollback-journal',
  ];
  setUp(() async {
    root = await Directory('build').createTemp('set-aside-test-');
    database = File('${root.path}/chatapp.sqlite');
    keys = _Keys();
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    for (var i = 0; i < names.length; i++) {
      await File(
        '${root.path}/${names[i]}',
      ).writeAsBytes([i, 10, 20, 30], flush: true);
    }
  });
  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    await root.delete(recursive: true);
  });
  LocalDataSetAside service({
    Future<void> Function(String)? afterStep,
    bool restarted = false,
  }) => LocalDataSetAside(
    encryption: DatabaseEncryptionManager(
      keyStore: keys,
      durability: DatabaseKeyDurability(isAndroid: false),
    ),
    clock: () => restarted ? _date.add(const Duration(days: 1)) : _date,
    afterStep: afterStep,
  );
  Future<List<File>> receipts() => Directory('${root.path}/set-aside')
      .list(recursive: true)
      .where((e) => e is File && e.path.endsWith('/receipt.json'))
      .cast<File>()
      .toList();
  Future<void> assertPreserved() async {
    final receipt = (await receipts()).single;
    final decoded = jsonDecode(await receipt.readAsString()) as Map;
    expect(decoded['appVersion'], '1.5.180+565');
    expect((decoded['files'] as List).length, names.length);
    for (var i = 0; i < names.length; i++) {
      expect(await File('${root.path}/${names[i]}').exists(), isFalse);
      expect(await File('${receipt.parent.path}/${names[i]}').readAsBytes(), [
        i,
        10,
        20,
        30,
      ]);
    }
    expect(await LocalDataSetAside.hasPending(database), isFalse);
  }

  for (final identity in [_guest, LocalDataIdentity.authenticated('first')]) {
    test(
      'plaintext database remains available for ${identity.kind.name}',
      () async {
        const header = 'SQLite format 3\u0000';
        await database.writeAsString(header);
        await expectLater(
          service().run(
            database: database,
            identity: identity,
            reason: 'missing_key',
            appVersion: '1',
          ),
          throwsStateError,
        );
        expect(await database.readAsString(), header);
        expect(await LocalDataSetAside.hasPending(database), isFalse);
        expect(logs, contains(contains('storage.local_data_set_aside.failed')));
      },
    );
  }

  for (final reason in ['missing_key', 'malformed_key', 'decrypt_failed']) {
    test(
      '$reason preserves all bytes and writes a content-free receipt',
      () async {
        keys.active = reason == 'malformed_key'
            ? _rawMalformed
            : reason == 'decrypt_failed'
            ? _valid
            : null;
        await service(restarted: true).run(
          database: database,
          identity: _guest,
          reason: reason,
          appVersion: '1.5.180+565',
        );
        await assertPreserved();
        expect(keys.active, reason == 'decrypt_failed' ? _valid : null);
        expect(
          keys.saved.values.toList(),
          reason == 'malformed_key' ? [_rawMalformed] : isEmpty,
        );
        final receipt = await (await receipts()).single.readAsString();
        expect(receipt, contains('"reason":"$reason"'));
        expect(receipt, isNot(contains(_rawMalformed)));
        expect(
          logs,
          contains(
            allOf(
              contains('storage.local_data_set_aside.ok'),
              contains('filesMoved=12'),
              contains('totalBytes=48'),
            ),
          ),
        );
      },
    );
  }

  test(
    'an unavailable account generation retains its plan for Retry',
    () async {
      final account = LocalDataIdentity.authenticated('first');
      await expectLater(
        service(
          afterStep: (step) async {
            if (step == 'file_moved_chatapp.sqlite') throw StateError('stop');
          },
        ).run(
          database: database,
          identity: account,
          reason: 'missing_key',
          appVersion: '1',
        ),
        throwsStateError,
      );
      final hidden = await Directory(
        '${root.path}/set-aside',
      ).rename('${root.path}/offline');
      Future<void> resume() => service(
        restarted: true,
      ).run(database: database, identity: account, appVersion: '1');
      await expectLater(resume(), throwsStateError);
      expect(await LocalDataSetAside.hasPending(database), isTrue);
      expect(logs.join(), contains('storage.local_data_set_aside.failed'));
      await hidden.rename('${root.path}/set-aside');
      await resume();
      expect(await LocalDataSetAside.hasPending(database), isFalse);
      expect(await receipts(), hasLength(1));
    },
  );

  final steps = [
    'directory_created',
    'plan_written',
    'plan_published',
    'plan_synced',
    for (final name in names) ...['file_moved_$name', 'file_synced_$name'],
    'key_copied',
    'key_verified',
    'active_key_retired',
    'key_retirement_committed',
    'receipt_published',
    'receipt_synced',
  ];
  for (final step in steps) {
    test('interruption after $step completes safely on a new owner', () async {
      keys.active = _rawMalformed;
      var interrupted = false;
      await expectLater(
        service(
          afterStep: (current) async {
            if (current == step) {
              interrupted = true;
              throw StateError('power loss fixture');
            }
          },
        ).run(
          database: database,
          identity: _guest,
          reason: 'malformed_key',
          appVersion: '1.5.180+565',
        ),
        throwsStateError,
      );
      expect(interrupted, isTrue);
      if (await LocalDataSetAside.hasPending(database) ||
          (await receipts()).isEmpty) {
        // A process restart gets a new service, not retained in-memory progress.
        await service(restarted: true).run(
          database: database,
          identity: _guest,
          reason: 'malformed_key',
          appVersion: '1.5.180+565',
        );
      }
      await assertPreserved();
      expect(keys.active, isNull);
      expect(keys.saved.values.single, _rawMalformed);
    });
  }

  test(
    'failed escrow read-back keeps the active value and logs a stable code',
    () async {
      keys.active = _rawMalformed;
      keys.corruptRead = true;
      await expectLater(
        service().run(
          database: database,
          identity: _guest,
          reason: 'malformed_key',
          appVersion: '1.5.180+565',
        ),
        throwsStateError,
      );
      expect(keys.active, _rawMalformed);
      expect(keys.saved.values.single, _rawMalformed);
      expect(await LocalDataSetAside.hasPending(database), isTrue);
      expect(
        logs,
        contains(
          allOf(
            contains('storage.local_data_set_aside.failed'),
            contains('errorCode=local_data_set_aside_failed'),
            contains('errorRuntimeType=StateError'),
          ),
        ),
      );
      keys.corruptRead = false;
      await service().run(
        database: database,
        identity: _guest,
        appVersion: '1.5.180+565',
      );
      await assertPreserved();
    },
  );

  test('an occupied destination never overwrites either generation', () async {
    await expectLater(
      service(
        afterStep: (step) async {
          if (step == 'plan_synced') {
            final dirs = await Directory(
              '${root.path}/set-aside',
            ).list().toList();
            await File(
              '${dirs.single.path}/chatapp.sqlite',
            ).writeAsString('other generation');
          }
        },
      ).run(
        database: database,
        identity: _guest,
        reason: 'missing_key',
        appVersion: '1.5.180+565',
      ),
      throwsStateError,
    );
    expect(await database.readAsBytes(), [0, 10, 20, 30]);
    expect(logs, contains(contains('storage.local_data_set_aside.failed')));
  });

  test('closed-owner failure is logged before any files move', () async {
    await expectLater(
      service().run(
        database: database,
        identity: _guest,
        reason: 'missing_key',
        appVersion: '1.5.180+565',
        withClosedPartition: (_) async {
          throw StateError('fixture close failed');
        },
      ),
      throwsStateError,
    );
    expect(await database.readAsBytes(), [0, 10, 20, 30]);
    expect(
      logs,
      contains(
        allOf(
          contains('storage.local_data_set_aside.failed'),
          contains('errorCode=local_data_set_aside_failed'),
          contains('filesMoved=0'),
        ),
      ),
    );
  });

  test('other encryption reasons cannot authorize a move', () async {
    await expectLater(
      service().run(
        database: database,
        identity: _guest,
        reason: 'key_store_unreadable',
        appVersion: '1.5.180+565',
      ),
      throwsStateError,
    );
    expect(await database.readAsBytes(), [0, 10, 20, 30]);
    expect(logs, contains(contains('storage.local_data_set_aside.failed')));
  });
}
