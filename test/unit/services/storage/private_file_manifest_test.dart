// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart' show NativeDatabase, SqliteException;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/storage/private_file_store.dart';
import 'package:unboundchat/services/storage/private_files/private_file_manifest.dart';
import 'package:unboundchat/services/storage/private_files/private_file_operations.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

class _Bootstrap extends SecureStorageService {
  String? value;
  bool failAfterWrite = false;
  bool failDelete = false;
  @override
  Future<String?> readPrivateFileBootstrap() async => value;
  @override
  Future<void> writePrivateFileBootstrap(String text) async {
    value = text;
    if (failAfterWrite) throw StateError('synthetic bootstrap interruption');
  }

  @override
  Future<void> deletePrivateFileBootstrap() async {
    if (failDelete) throw StateError('synthetic bootstrap cleanup failure');
    value = null;
  }
}

void main() {
  const guest = LocalDataIdentity.guest();
  final hash = 'a' * 64;
  late Directory root;
  late File file;
  late AppDatabase db;
  late _Bootstrap bootstrap;
  late LocalDataWorkAdmissionBarrier admission;
  late LocalDataExportOperationBarrier exports;
  late PrivateFileOperationOwner owner;
  late PrivateFileManifest manifest;
  Future<void> open() async {
    db = AppDatabase.forTesting(NativeDatabase(file));
    admission = LocalDataWorkAdmissionBarrier(guest);
    exports = LocalDataExportOperationBarrier();
    owner = await PrivateFileOperationOwner.acquire(
      identity: guest,
      admission: admission,
      exports: exports,
      lockDirectory: root,
    );
    manifest = PrivateFileManifest(
      database: db,
      owner: owner,
      bootstrap: bootstrap,
    );
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('private-manifest-');
    file = File('${root.path}/manifest.sqlite');
    bootstrap = _Bootstrap();
    await open();
  });
  tearDown(() async {
    await owner.close();
    await db.close();
    await root.delete(recursive: true);
  });
  Future<void> alias(String id) => manifest.registerLegacyReference(
    referenceId: id,
    kind: 'attachment',
    entityId: id,
    slot: 'original',
    locator: '/synthetic/file',
    fingerprint: 'synthetic-source-v1',
  );
  Future<void> plan() => manifest.plan(
    operationId: 'op',
    objectId: 'object',
    revision: 1,
    logicalLength: 3,
    referenceId: 'one',
  );
  Future<void> verify() => manifest.markVerified(
    'op',
    logicalSha256: hash,
    ciphertextSha256: hash,
    ciphertextLength: 163,
  );
  Future<String> phase() async =>
      (await db
              .customSelect(
                "SELECT phase FROM private_file_operations WHERE operation_id = 'op'",
              )
              .getSingle())
          .read<String>('phase');
  Matcher constraint(int code) => isA<SqliteException>().having(
    (error) => error.extendedResultCode,
    'extendedResultCode',
    code,
  );

  test(
    'SQL segment joins an unawaited reentrant child before independent work',
    () async {
      await manifest.plan(
        operationId: 'joined',
        objectId: 'joined',
        revision: 1,
        logicalLength: 3,
      );
      final started = Completer<void>();
      final release = Completer<void>();
      late Future<void> child;
      late Future<Object?> childSettlement;
      final parent = owner.runJournal(() async {
        child = owner.runJournal(() async {
          await db.customStatement(
            "UPDATE private_file_objects SET logical_length = 4 WHERE object_id = 'joined'",
          );
          started.complete();
          await release.future;
          await owner.runJournal(
            () => db.customStatement(
              "UPDATE private_file_objects SET logical_length = 5 WHERE object_id = 'joined'",
            ),
          );
        });
        childSettlement = child.then<Object?>(
          (_) => null,
          onError: (Object error) => error,
        );
        await started.future;
      });
      await started.future;
      await Future<void>.delayed(Duration.zero);
      var independentRan = false;
      final independent = owner.runJournal(() async {
        independentRan = true;
        final row = await db
            .customSelect(
              "SELECT logical_length FROM private_file_objects WHERE object_id = 'joined'",
            )
            .getSingle();
        return row.read<int>('logical_length');
      });
      try {
        await Future<void>.delayed(Duration.zero);
        expect(independentRan, isFalse);
        release.complete();
        await child;
        await parent;
        expect(await independent, 5);
      } finally {
        if (!release.isCompleted) release.complete();
        await childSettlement;
        await parent;
        await independent;
      }
    },
  );

  for (final stop in [
    'planned',
    'written',
    'verified',
    'committed',
    'deletePending',
    'done',
  ]) {
    test(
      'restart preserves operation at $stop and rotates authority',
      () async {
        await alias('one');
        await alias('two');
        await plan();
        if (stop != 'planned') await manifest.markWritten('op');
        if (['verified', 'committed', 'deletePending', 'done'].contains(stop)) {
          await verify();
        }
        if (['committed', 'deletePending', 'done'].contains(stop)) {
          await manifest.commitReferences('op');
        }
        if (['deletePending', 'done'].contains(stop)) {
          await manifest.markDeletePending('op');
        }
        if (stop == 'done') {
          bootstrap.failDelete = true;
          await expectLater(
            manifest.finish('op'),
            throwsA(isA<PrivateFileException>()),
          );
        }
        final oldNonce = owner.processNonce;
        await owner.close();
        await db.close();
        await open();
        expect(owner.processNonce, isNot(oldNonce));
        final recovered = await manifest.recoverPending();
        expect(recovered!.operationId, 'op');
        expect(recovered.phase, stop);
        expect(await phase(), stop);
        final rows = await db
            .customSelect('SELECT storage_kind FROM private_file_references')
            .get();
        expect(
          rows.map((row) => row.read<String>('storage_kind')),
          everyElement(
            ['committed', 'deletePending', 'done'].contains(stop)
                ? 'private'
                : 'legacy',
          ),
        );
        if (stop == 'done') {
          bootstrap.failDelete = false;
          await manifest.finish('op');
          expect(bootstrap.value, isNull);
        }
      },
    );
  }

  test('bootstrap write interruption can be recovered and retried', () async {
    await alias('one');
    bootstrap.failAfterWrite = true;
    await expectLater(plan(), throwsA(isA<PrivateFileException>()));
    expect(
      await db.customSelect('SELECT * FROM private_file_operations').get(),
      isEmpty,
    );
    await owner.close();
    await db.close();
    await open();
    expect(await manifest.recoverPending(), isNull);
    bootstrap.failAfterWrite = false;
    expect(bootstrap.value, isNull);
    await plan();
    expect(await phase(), 'planned');
  });

  test('orphan SQL row after restore can be rolled back', () async {
    await alias('one');
    await plan();
    bootstrap.value = null;
    await owner.close();
    await db.close();
    await open();
    final pending = await manifest.recoverPending();
    expect(pending?.operationId, 'op');
    expect(pending?.phase, 'planned');
    await manifest.rollBack('op');
    await plan();
    expect(await phase(), 'planned');
  });

  test(
    'restart finishes an interrupted abort and clears its bootstrap',
    () async {
      await alias('one');
      await plan();
      await manifest.markAbortPending(
        'op',
        AppErrorCode.privateFileAuthenticationFailed,
      );
      expect(await phase(), 'abortPending');
      await owner.close();
      await db.close();
      await open();
      final pending = await manifest.recoverPending();
      expect(pending?.phase, 'abortPending');
      await manifest.finishAbort('op');
      expect(await phase(), 'aborted');
      expect(bootstrap.value, isNull);
      expect(await manifest.recoverPending(), isNull);
      await plan();
      expect(await phase(), 'planned');
    },
  );

  test('plan rejects a logical length above the format limit', () async {
    await expectLater(
      manifest.plan(
        operationId: 'op',
        objectId: 'object',
        revision: 1,
        logicalLength: PrivateFileBinding.maximumLength + 1,
      ),
      throwsA(
        isA<PrivateFileException>().having(
          (error) => error.errorCode,
          'errorCode',
          AppErrorCode.privateFileBindingInvalid,
        ),
      ),
    );
    expect(bootstrap.value, isNull);
  });

  test('all aliases switch atomically only after full proof', () async {
    await alias('one');
    await alias('two');
    await plan();
    await expectLater(
      manifest.commitReferences('op'),
      throwsA(isA<PrivateFileException>()),
    );
    expect(await phase(), 'planned');
    await manifest.markWritten('op');
    await verify();
    await manifest.commitReferences('op');
    final rows = await db
        .customSelect('SELECT * FROM private_file_references')
        .get();
    for (final row in rows) {
      expect(row.read<String>('storage_kind'), 'private');
      expect(row.readNullable<String>('legacy_locator'), isNull);
      expect(row.read<int>('reference_version'), 1);
      expect(row.read<String>('object_id'), 'object');
    }
  });

  for (final mutation in ['added', 'edited']) {
    test(
      '$mutation alias prevents publication without a partial switch',
      () async {
        await alias('one');
        await alias('two');
        await plan();
        await manifest.markWritten('op');
        await verify();
        if (mutation == 'added') {
          await alias('three');
        } else {
          await db.customStatement(
            "UPDATE private_file_references SET reference_version = 1 WHERE reference_id = 'two'",
          );
        }
        await expectLater(
          manifest.commitReferences('op'),
          throwsA(isA<PrivateFileException>()),
        );
        expect(await phase(), 'verified');
        final rows = await db
            .customSelect('SELECT storage_kind FROM private_file_references')
            .get();
        expect(
          rows.map((row) => row.read<String>('storage_kind')),
          everyElement('legacy'),
        );
      },
    );
  }

  test(
    'stale graph cannot advance a journal or release export ownership',
    () async {
      await alias('one');
      await plan();
      await admission.closeAndWait();
      admission.open(LocalDataIdentity.authenticated('B'));
      await admission.closeAndWait();
      admission.open(guest);
      await expectLater(
        manifest.markWritten('op'),
        throwsA(isA<PrivateFileException>()),
      );
      expect(await phase(), 'planned');
    },
  );

  test('failed SQL plan rolls back bootstrap and can retry', () async {
    await expectLater(plan(), throwsA(isA<PrivateFileException>()));
    expect(bootstrap.value, isNull);
    expect(
      await db.customSelect('SELECT * FROM private_file_operations').get(),
      isEmpty,
    );
    await alias('one');
    await plan();
    expect(await phase(), 'planned');
  });

  test('crash before SQL row leaves a recoverable bootstrap', () async {
    bootstrap.value = jsonEncode({
      'version': 1,
      'owner': 'guest',
      'operation': 'op',
    });
    await owner.close();
    await db.close();
    await open();
    final pending = await manifest.recoverPending();
    expect(pending?.operationId, 'op');
    expect(pending?.phase, isNull);
    await manifest.clearBootstrap();
    await alias('one');
    await plan();
    expect(await phase(), 'planned');
  });

  test('database constraints reject cross-owner and unverified objects', () async {
    await expectLater(
      db.customStatement(
        "INSERT INTO private_file_references (owner_namespace,reference_id,owner_kind,entity_id,slot,legacy_locator) VALUES ('guest','missing','attachment','missing','original','/synthetic')",
      ),
      throwsA(constraint(275)),
    );
    await alias('one');
    await plan();
    await expectLater(
      db.customStatement("UPDATE private_file_objects SET state = 'verified'"),
      throwsA(constraint(275)),
    );
    await expectLater(
      db.customStatement(
        "INSERT INTO private_file_references (owner_namespace,reference_id,owner_kind,entity_id,slot,storage_kind,object_id,revision) VALUES (?, 'bad','attachment','bad','original','private','object',1)",
        ['b' * 64],
      ),
      throwsA(constraint(787)),
    );
    await expectLater(
      db.customStatement(
        "UPDATE private_file_operations SET graph_generation = -1",
      ),
      throwsA(constraint(275)),
    );
    await expectLater(
      db.customStatement(
        "UPDATE private_file_operations SET phase = 'expired'",
      ),
      throwsA(constraint(275)),
    );
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
  });

  test('abort phases and bounded future object tags are stored', () async {
    await alias('one');
    await plan();
    await db.customStatement(
      "UPDATE private_file_operations SET phase = 'abortPending' WHERE operation_id = 'op'",
    );
    expect(await phase(), 'abortPending');
    await db.customStatement(
      "UPDATE private_file_operations SET phase = 'aborted' WHERE operation_id = 'op'",
    );
    expect(await phase(), 'aborted');
    await db.customStatement(
      "UPDATE private_file_objects SET format_version = 2, key_id = 2 WHERE object_id = 'object'",
    );
    final object = await db
        .customSelect(
          "SELECT format_version, key_id FROM private_file_objects WHERE object_id = 'object'",
        )
        .getSingle();
    expect(object.read<int>('format_version'), 2);
    expect(object.read<int>('key_id'), 2);
    await expectLater(
      db.customStatement(
        "UPDATE private_file_objects SET format_version = 256 WHERE object_id = 'object'",
      ),
      throwsA(constraint(275)),
    );
    await expectLater(
      db.customStatement(
        "UPDATE private_file_objects SET key_id = 0 WHERE object_id = 'object'",
      ),
      throwsA(constraint(275)),
    );
  });

  test(
    'malformed or cross-owner bootstrap cannot claim journal authority',
    () async {
      await alias('one');
      await plan();
      final original = bootstrap.value;
      for (final invalid in [
        '{}',
        '{"version":1,"owner":"wrong","operation":"op"}',
        '{"version":2,"owner":"guest","operation":"op"}',
      ]) {
        bootstrap.value = invalid;
        await expectLater(
          manifest.recoverPending(),
          throwsA(isA<PrivateFileException>()),
        );
        expect(await phase(), 'planned');
      }
      bootstrap.value = original;
    },
  );

  test('lease target must belong to the exact journal operation', () async {
    await alias('one');
    await plan();
    await db.customStatement(
      "INSERT INTO private_file_objects (owner_namespace,object_id,revision,logical_length) VALUES ('guest','other',1,3)",
    );
    await expectLater(
      db.customStatement(
        "INSERT INTO private_file_leases (owner_namespace,lease_id,operation_id,object_id,revision,process_nonce,graph_generation,kind) VALUES ('guest','lease','op','other',1,?,?,'producer')",
        [owner.processNonce, owner.generation],
      ),
      throwsA(constraint(787)),
    );
  });

  test('active durable lease prevents marking cleanup finished', () async {
    await alias('one');
    await plan();
    await manifest.markWritten('op');
    await verify();
    await manifest.commitReferences('op');
    await manifest.markDeletePending('op');
    await db.customStatement(
      "INSERT INTO private_file_leases (owner_namespace,lease_id,operation_id,object_id,revision,process_nonce,graph_generation,kind,state) VALUES ('guest','lease','op','object',1,?,?,'consumer','active')",
      [owner.processNonce, owner.generation],
    );
    await expectLater(
      manifest.finish('op'),
      throwsA(isA<PrivateFileException>()),
    );
    expect(await phase(), 'deletePending');
    expect(bootstrap.value, isNotNull);
  });
}
