// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:drift/drift.dart'
    show Variable, ResultSetImplementation, UpdateKind;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/storage/private_file_store.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/storage/private_files/private_file_envelope.dart';
import 'package:unboundchat/services/storage/private_files/private_file_keys.dart';
import 'package:unboundchat/services/storage/private_files/private_file_manifest.dart';
import 'package:unboundchat/services/storage/private_files/private_file_native_io.dart';
import 'package:unboundchat/services/storage/private_files/private_file_operations.dart';
import 'package:unboundchat/services/storage/private_files/private_file_store_impl.dart';
import '../../../helpers/private_file_probe_reason.dart';

const _identity = LocalDataIdentity.guest();
const _key = '1111111111111111111111111111111111111111111111111111111111111111';
const _uuid = '00000000-0000-4000-8000-000000000001';
final _bytes = utf8.encode('synthetic retirement λ𐐀');

final class _Bootstrap extends SecureStorageService {
  String? value;
  bool loseWrite = false;
  @override
  Future<String?> readPrivateFileBootstrap() async => value;
  @override
  Future<void> writePrivateFileBootstrap(String value) async {
    if (!loseWrite) {
      this.value = value;
    }
  }

  @override
  Future<void> deletePrivateFileBootstrap() async {
    value = null;
  }
}

final class _RetirementDb extends AppDatabase {
  _RetirementDb(File file) : super.forTesting(NativeDatabase(file));
  bool failReferenceJournal = false;
  bool loseCommitAck = false;
  int actualLostCommitAcks = 0;
  bool interruptAfterUnlink = false;
  @override
  Future<int> customUpdate(
    String query, {
    List<Variable> variables = const [],
    Set<ResultSetImplementation>? updates,
    UpdateKind? updateKind,
  }) async {
    if (interruptAfterUnlink && query.contains("SET state='deleted'")) {
      interruptAfterUnlink = false;
      throw StateError(
        'Synthetic interruption after unlink before SQL settlement',
      );
    }
    return super.customUpdate(
      query,
      variables: variables,
      updates: updates,
      updateKind: updateKind,
    );
  }

  @override
  Future<void> customStatement(String statement, [List<dynamic>? args]) async {
    await super.customStatement(statement, args);
    if (failReferenceJournal && statement.contains("'referenceRetirement'")) {
      failReferenceJournal = false;
      throw StateError('Synthetic failure after actual logical receipt INSERT');
    }
  }

  @override
  Future<T> transaction<T>(
    Future<T> Function() action, {
    bool requireNew = false,
  }) async {
    final result = await super.transaction(action, requireNew: requireNew);
    if (loseCommitAck) {
      loseCommitAck = false;
      actualLostCommitAcks++;
      throw StateError('Synthetic lost ACK after actual owning SQL COMMIT');
    }
    return result;
  }
}

final class _HeldClose extends PrivateFileNativeCalls {
  _HeldClose(super.handle, this.entered, this.release);
  final Completer<void> entered;
  final Completer<void> release;
  @override
  Future<void> close() async {
    if (!entered.isCompleted) {
      entered.complete();
    }
    await release.future;
    await super.close();
  }
}

final class _UnknownClose extends PrivateFileNativeCalls {
  _UnknownClose(super.handle);
  @override
  Future<void> close() async {
    await super.close();
    throw const FileSystemException('Synthetic unknown original close');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late List<String> logs;
  late AppDatabase db;
  late _Bootstrap bootstrap;
  late PrivateFileOperationOwner owner;
  late LocalDataWorkAdmissionBarrier admission;
  late LocalDataExportOperationBarrier exports;
  late PrivateFileManifest manifest;
  late ManifestPrivateFileStore store;
  var nativeDebt = false;

  PrivateFileBinding binding(String id) => PrivateFileBinding(
    owner: _identity,
    objectId: id,
    revision: 1,
    logicalLength: _bytes.length,
  );
  PrivateFileEnvelope envelope() =>
      PrivateFileEnvelope(keys: PrivateFileKeys(readRoot: (_) async => _key));
  ManifestPrivateFileStore engine({PrivateFileNativeIo? native}) =>
      ManifestPrivateFileStore(
        root: root,
        manifest: manifest,
        envelope: envelope(),
        nativeIo: native,
      );
  File target(String id) => File('${root.path}/guest.$id.1.ucpf');
  PrivateWorkspaceReadSelection selection({
    String path = 'one.txt',
    int? history,
  }) => PrivateWorkspaceReadSelection(
    scope: PrivateWorkspaceScope.home,
    path: path,
    expectedFileUuid: path == 'one.txt'
        ? _uuid
        : '00000000-0000-4000-8000-000000000002',
    historicalRevision: history,
  );

  Future<void> acquire() async {
    owner = await PrivateFileOperationOwner.acquire(
      identity: _identity,
      admission: admission,
      exports: exports,
      lockDirectory: root,
    );
    manifest = PrivateFileManifest(
      database: db,
      bootstrap: bootstrap,
      owner: owner,
    );
    store = engine();
  }

  Future<PrivateWorkspacePublicationReceipt> publish(
    String id, {
    String path = 'one.txt',
  }) async {
    final expected = await store.captureWorkspacePublication(
      PrivateWorkspaceWrite(
        scope: PrivateWorkspaceScope.home,
        fileUuid: path == 'one.txt'
            ? _uuid
            : '00000000-0000-4000-8000-000000000002',
        path: path,
        mimeType: 'text/plain',
        kind: PrivateWorkspaceKind.document,
        actor: PrivateWorkspaceActor.user,
        requiresAbsent: true,
      ),
    );
    final candidate = await store.prepareWorkspacePublication(
      binding(id),
      Stream.value(_bytes),
      expectation: expected,
    );
    try {
      return await candidate.publish();
    } finally {
      await candidate.close();
    }
  }

  Future<List<PrivateFileLogicalRetirement>> retireAll({
    String path = 'one.txt',
  }) async {
    final captures = [
      await manifest.captureWorkspaceRetirement(selection(path: path)),
      await manifest.captureWorkspaceRetirement(
        selection(path: path, history: 1),
      ),
    ];
    return manifest.retireWorkspaceReferences(captures);
  }

  Future<String> state(String id) async =>
      (await db
              .customSelect(
                'SELECT state FROM private_file_objects WHERE object_id=?',
                variables: [Variable.withString(id)],
              )
              .getSingle())
          .read<String>('state');
  Future<String> journalBytes() async => jsonEncode(
    (await db
            .customSelect(
              "SELECT * FROM private_file_operations WHERE kind!='referenceRetirement' AND kind!='objectRetirement' ORDER BY operation_id",
            )
            .get())
        .map((r) => r.data)
        .toList(),
  );
  Future<String> closedLeaseBytes() async => jsonEncode(
    (await db
            .customSelect(
              "SELECT * FROM private_file_leases WHERE state='closed' ORDER BY lease_id",
            )
            .get())
        .map((r) => r.data)
        .toList(),
  );

  test(
    'captured retirement ACK race refuses before feature/reference/receipt CAS',
    () async {
      final published = await publish('ack_race');
      final captured = await manifest.captureWorkspaceRetirement(
        selection(),
        mutation: PrivateWorkspaceDeletion(
          actor: PrivateWorkspaceActor.agent,
          changedAt: DateTime.fromMillisecondsSinceEpoch(123000),
        ),
      );
      await db.customStatement('UPDATE workspace_files SET pending_sync=0');
      await expectLater(
        manifest.retireWorkspaceReference(captured),
        throwsA(isA<PrivateFileException>()),
      );
      final row = await db
          .customSelect(
            'SELECT is_deleted,pending_sync,local_revision FROM workspace_files',
          )
          .getSingle();
      expect(row.read<int>('is_deleted'), 0);
      expect(row.read<int>('pending_sync'), 0);
      expect(row.read<int>('local_revision'), 0);
      expect(
        (await db
                .customSelect(
                  "SELECT COUNT(*) n FROM private_file_operations WHERE kind='referenceRetirement'",
                )
                .getSingle())
            .read<int>('n'),
        0,
      );
      final read = await store.readLocatorVerified(published.headLocator);
      try {
        expect(await read.read().expand((chunk) => chunk).toList(), _bytes);
      } finally {
        await read.close();
      }
    },
  );

  test(
    'v2 logical receipt retains exact mutation through ACK and deleted-history retirement',
    () async {
      await publish('mutation');
      final captured = await manifest.captureWorkspaceRetirement(
        selection(),
        mutation: PrivateWorkspaceDeletion(
          actor: PrivateWorkspaceActor.curator,
          changedAt: DateTime.fromMillisecondsSinceEpoch(123000),
        ),
      );
      await manifest.retireWorkspaceReference(captured);
      final row = await db
          .customSelect(
            "SELECT expected_references_json FROM private_file_operations WHERE kind='referenceRetirement'",
          )
          .getSingle();
      final receipt =
          jsonDecode(row.read<String>('expected_references_json'))
              as Map<String, dynamic>;
      expect(receipt['version'], 2);
      expect(receipt['mutation'], ['curator', 123, 1]);
      await db.customStatement('UPDATE workspace_files SET pending_sync=0');
      await manifest.validateRetiredReferences();
      await manifest.forgetWorkspaceHistory(selection(), null);
      expect(
        (await db
                .customSelect('SELECT COUNT(*) n FROM workspace_file_revisions')
                .getSingle())
            .read<int>('n'),
        0,
      );
      await manifest.validateRetiredReferences();
    },
  );

  test(
    'deleted-history selection requires genuine matching retirement witness',
    () async {
      await publish('foreign_tombstone');
      await db.customStatement('UPDATE workspace_files SET is_deleted=1');
      await expectLater(
        manifest.forgetWorkspaceHistory(selection(), null),
        throwsA(isA<PrivateFileException>()),
      );
      expect(
        (await db
                .customSelect('SELECT COUNT(*) n FROM workspace_file_revisions')
                .getSingle())
            .read<int>('n'),
        1,
      );
      expect(await state('foreign_tombstone'), 'live');
    },
  );

  test(
    'selected history cleanup keeps a globally shared immutable object live',
    () async {
      final published = await publish('shared_selected');
      await db.customStatement(
        'UPDATE workspace_files SET current_revision=2 WHERE id=?',
        [published.fileId],
      );
      await db.customStatement(
        "INSERT INTO workspace_file_revisions(file_id,revision_number,storage_path,size_bytes,content_hash,mime_type,actor) "
        "VALUES(?,2,'private-file:v1:shared_current_history',?,?,'text/plain','user')",
        [
          published.fileId,
          _bytes.length,
          crypto.sha256.convert(_bytes).toString(),
        ],
      );
      await db.customStatement(
        "INSERT INTO private_file_references(owner_namespace,reference_id,owner_kind,entity_id,slot,storage_kind,object_id,revision) "
        "SELECT 'guest','shared_current_history','workspaceRevision',CAST(id AS TEXT),'bytes','private','shared_selected',1 "
        'FROM workspace_file_revisions WHERE file_id=? AND revision_number=2',
        [published.fileId],
      );
      final selected = await manifest.retireWorkspaceHistory(selection(), null);
      expect(selected!.retiredCount, 1);
      await store.cleanupWorkspaceHistory(selected);
      expect(await state('shared_selected'), 'live');
      expect(await target('shared_selected').exists(), isTrue);
      final read = await store.readLocatorVerified(
        'private-file:v1:shared_current_history',
      );
      try {
        expect(await read.read().expand((chunk) => chunk).toList(), _bytes);
      } finally {
        await read.close();
      }
      await manifest.validateRetiredReferences();
    },
  );

  test(
    'foreign opaque history selection cannot adopt original v4 slot or touch native IO',
    () async {
      await publish('unrelated_slot', path: 'two.txt');
      await retireAll(path: 'two.txt');
      await manifest.beginObjectRetirement(
        'unrelated_cleanup',
        binding('unrelated_slot'),
      );
      // Existing unrelated recovery slot remains authoritative; this selection
      // cannot sweep it, use its nonce or report successful physical completion.
      final foreignSlot = bootstrap.value;
      // Capture a separate logically retired history without starting a producer
      // over the occupied slot: a genuine original row/receipt can be selected.
      final rows = await db
          .customSelect(
            "SELECT id,file_uuid,current_revision FROM workspace_files WHERE path='two.txt'",
          )
          .getSingle();
      final selected = await manifest.retireWorkspaceHistory(
        PrivateWorkspaceReadSelection(
          scope: PrivateWorkspaceScope.home,
          path: 'two.txt',
          expectedFileUuid: rows.read<String>('file_uuid'),
        ),
        null,
      );
      // This is actually the slot's own selected target and is allowed; a foreign
      // library capability is what must categorically refuse without native IO.
      final foreignBootstrap = _Bootstrap();
      final foreignManifest = PrivateFileManifest(
        database: db,
        bootstrap: foreignBootstrap,
        owner: owner,
      );
      expect(
        () => foreignManifest.requireHistoryRetirementBinding(selected!),
        throwsA(isA<PrivateFileException>()),
      );
      expect(bootstrap.value, foreignSlot);
      expect(await target('unrelated_slot').exists(), isTrue);
    },
  );

  test(
    'selected physical completion refuses foreign v4 target without adopting or draining it',
    () async {
      await publish('selected_v4');
      await publish('foreign_v4', path: 'two.txt');
      await retireAll(path: 'two.txt');
      await manifest.retireWorkspaceReference(
        await manifest.captureWorkspaceRetirement(selection()),
      );
      await manifest.beginObjectRetirement(
        'foreign_cleanup',
        binding('foreign_v4'),
      );
      final foreignSlot = bootstrap.value;
      final selected = await manifest.retireWorkspaceHistory(selection(), null);
      expect(selected!.retiredCount, 1);
      await expectLater(
        store.cleanupWorkspaceHistory(selected),
        throwsA(isA<PrivateFileException>()),
      );
      expect(bootstrap.value, foreignSlot);
      expect(await target('foreign_v4').exists(), isTrue);
      expect(await target('selected_v4').exists(), isTrue);
      expect(await state('foreign_v4'), 'deletePending');
      expect(await state('selected_v4'), 'deletePending');
      await manifest.validateRetiredReferences();
    },
  );

  setUp(() async {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    root = await Directory.systemTemp.createTemp('private-retirement-');
    db = _RetirementDb(File('${root.path}/manifest.sqlite'));
    bootstrap = _Bootstrap();
    admission = LocalDataWorkAdmissionBarrier(_identity);
    exports = LocalDataExportOperationBarrier();
    nativeDebt = false;
    await acquire();
  });
  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    if (!nativeDebt) {
      await owner.close();
      await db.close();
      await root.delete(recursive: true);
    }
    // Unknown actual close retains original owner/key/lock/debt until the
    // bounded test process retires. Synthetic bytes only; no fake successful
    // close or descriptor retry is used to satisfy teardown.
  });

  test(
    'logical head tombstone retains immutable history and all prior receipts',
    () async {
      final published = await publish('shared');
      final before = await journalBytes();
      final closed = await closedLeaseBytes();
      final capture = await manifest.captureWorkspaceRetirement(selection());
      final result = await manifest.retireWorkspaceReference(capture);
      expect(result.referenceId, published.headLocator.split(':').last);
      expect(result.referenceVersion, published.headReferenceVersion + 1);
      expect(result.physicalRemovalPending, isFalse);
      expect(await state('shared'), 'live');
      expect(await target('shared').exists(), isTrue);
      expect(await journalBytes(), before);
      expect(await closedLeaseBytes(), closed);
      await manifest.validateRetiredReferences();
      await expectLater(
        store.readLocatorVerified(published.headLocator),
        throwsA(isA<PrivateFileException>()),
      );
      final read = await store.readLocatorVerified(published.revisionLocator);
      try {
        expect(await read.read().expand((b) => b).toList(), _bytes);
      } finally {
        await read.close();
      }
    },
  );

  test(
    'head and history retire atomically and physical cleanup retains terminal FK witnesses',
    () async {
      await publish('one');
      final before = await journalBytes();
      final closed = await closedLeaseBytes();
      final results = await retireAll();
      expect(results, everyElement(isA<PrivateFileLogicalRetirement>()));
      expect(results.map((r) => r.physicalRemovalPending), [true, true]);
      expect(await state('one'), 'deletePending');
      expect(await target('one').exists(), isTrue);
      expect(await manifest.hasUnsettledPrivateWork(), isTrue);
      await manifest.validateRetiredReferences();
      await store.cleanupRetiredObjects();
      expect(await target('one').exists(), isFalse);
      expect(await state('one'), 'deleted');
      expect(bootstrap.value, isNull);
      expect(await manifest.hasUnsettledPrivateWork(), isFalse);
      expect(await journalBytes(), before);
      // The cleaner adds its own closed producer without changing old leases.
      final afterClosed =
          (await db
                  .customSelect(
                    "SELECT * FROM private_file_leases WHERE state='closed' AND operation_id NOT IN (SELECT operation_id FROM private_file_operations WHERE kind='objectRetirement') ORDER BY lease_id",
                  )
                  .get())
              .map((r) => r.data)
              .toList();
      expect(jsonEncode(afterClosed), closed);
      await manifest.validateRetiredReferences();
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    },
  );

  test('stale head CAS rolls back whole selected history and references', () async {
    await publish('one');
    final head = await manifest.captureWorkspaceRetirement(selection());
    final history = await manifest.captureWorkspaceRetirement(
      selection(history: 1),
    );
    await db.customStatement(
      'UPDATE workspace_files SET local_revision=local_revision+1 WHERE path=?',
      ['one.txt'],
    );
    await expectLater(
      manifest.retireWorkspaceReferences([history, head]),
      throwsA(isA<PrivateFileException>()),
    );
    expect(
      (await db
              .customSelect('SELECT COUNT(*) n FROM workspace_file_revisions')
              .getSingle())
          .read<int>('n'),
      1,
    );
    expect(
      (await db
              .customSelect(
                "SELECT COUNT(*) n FROM private_file_references WHERE storage_kind='private'",
              )
              .getSingle())
          .read<int>('n'),
      2,
    );
    expect(await state('one'), 'live');
    expect(await target('one').exists(), isTrue);
  });

  test('duplicate and oversized batches grant no mutation', () async {
    await publish('one');
    final capture = await manifest.captureWorkspaceRetirement(selection());
    await expectLater(
      manifest.retireWorkspaceReferences([capture, capture]),
      throwsA(isA<PrivateFileException>()),
    );
    expect(
      () => manifest.retireWorkspaceReferences(List.filled(129, capture)),
      throwsA(isA<PrivateFileException>()),
    );
    expect(await state('one'), 'live');
  });

  for (final corrupt in ['missing', 'digest', 'version', 'feature', 'object']) {
    test('retired $corrupt witness refuses readiness without unlink', () async {
      await publish('one');
      await retireAll();
      switch (corrupt) {
        case 'missing':
          await db.customStatement(
            "DELETE FROM private_file_operations WHERE kind='referenceRetirement'",
          );
        case 'digest':
          await db.customStatement(
            "UPDATE private_file_references SET source_fingerprint=? WHERE storage_kind='retired'",
            ['0' * 64],
          );
        case 'version':
          await db.customStatement(
            "UPDATE private_file_references SET reference_version=reference_version+1 WHERE storage_kind='retired'",
          );
        case 'feature':
          await db.customStatement(
            "UPDATE workspace_files SET local_revision=local_revision+1 WHERE path='one.txt'",
          );
        case 'object':
          await db.customStatement(
            "UPDATE private_file_objects SET logical_sha256=? WHERE object_id='one'",
            ['0' * 64],
          );
      }
      await expectLater(
        manifest.validateRetiredReferences(),
        throwsA(isA<PrivateFileException>()),
      );
      await expectLater(
        store.cleanupRetiredObjects(),
        throwsA(isA<PrivateFileException>()),
      );
      expect(await target('one').exists(), isTrue);
      expect(await state('one'), 'deletePending');
    });
  }

  test(
    'unrelated real consumer survives target cleanup and original v2 pool is retained',
    () async {
      await publish('one');
      await publish('two', path: 'two.txt');
      final unrelated = await store.readVerified(binding('two'));
      try {
        await retireAll();
        await manifest.beginObjectRetirement('cleanup_one', binding('one'));
        final composite = jsonDecode(bootstrap.value!) as Map;
        expect(composite['version'], 4);
        expect((composite['operations'] as List).length, 2);
        await store.cleanupRetiredObjects();
        expect(await state('one'), 'deleted');
        expect(await target('one').exists(), isFalse);
        expect(await state('two'), 'live');
        expect((jsonDecode(bootstrap.value!) as Map)['version'], 2);
        expect(await unrelated.read().expand((b) => b).toList(), _bytes);
      } finally {
        await unrelated.close();
      }
      expect(bootstrap.value, isNull);
    },
  );

  test('last unrelated consumer close preserves sole cleanup in v4', () async {
    await publish('one');
    await publish('two', path: 'two.txt');
    final unrelated = await store.readVerified(binding('two'));
    await retireAll();
    await manifest.beginObjectRetirement('cleanup_one', binding('one'));
    await unrelated.close();
    expect(jsonDecode(bootstrap.value!), {
      'version': 4,
      'owner': 'guest',
      'operations': ['cleanup_one'],
    });
    expect(await target('one').exists(), isTrue);
    await store.cleanupRetiredObjects();
    expect(bootstrap.value, isNull);
  });

  test(
    'composite keeps exactly eight consumer slots and rejects ninth',
    () async {
      await publish('one');
      await publish('two', path: 'two.txt');
      await retireAll();
      await manifest.beginObjectRetirement('cleanup_one', binding('one'));
      final reads = <PrivateFileVerifiedRead>[];
      try {
        for (var i = 0; i < 8; i++) {
          reads.add(await store.readVerified(binding('two')));
        }
        expect(
          (jsonDecode(bootstrap.value!) as Map)['operations'],
          hasLength(9),
        );
        await expectLater(
          store.readVerified(binding('two')),
          throwsA(isA<PrivateFileException>()),
        );
        expect(await manifest.pendingConsumers(), hasLength(8));
      } finally {
        for (final read in reads) {
          await read.close();
        }
      }
      expect((jsonDecode(bootstrap.value!) as Map)['operations'], [
        'cleanup_one',
      ]);
      await store.cleanupRetiredObjects();
    },
  );

  for (final fault in [
    'lostSql',
    'future',
    'foreign',
    'duplicate',
    'wrongKind',
    'forgedProof',
    'missingTargetLostSql',
    'missingTargetForgedProof',
  ]) {
    test('composite $fault retains ciphertext and refuses marker cleanup', () async {
      await publish('one');
      await retireAll();
      await manifest.beginObjectRetirement('cleanup_one', binding('one'));
      if (fault.startsWith('missingTarget')) await target('one').delete();
      switch (fault) {
        case 'lostSql':
        case 'missingTargetLostSql':
          await db.customStatement(
            "DELETE FROM private_file_leases WHERE operation_id='cleanup_one'",
          );
          await db.customStatement(
            "DELETE FROM private_file_operations WHERE operation_id='cleanup_one'",
          );
        case 'future':
          final d = jsonDecode(bootstrap.value!) as Map<String, dynamic>;
          d['version'] = 5;
          bootstrap.value = jsonEncode(d);
        case 'foreign':
          final d = jsonDecode(bootstrap.value!) as Map<String, dynamic>;
          d['owner'] = 'foreign';
          bootstrap.value = jsonEncode(d);
        case 'duplicate':
          final d = jsonDecode(bootstrap.value!) as Map<String, dynamic>;
          d['operations'] = ['cleanup_one', 'cleanup_one'];
          bootstrap.value = jsonEncode(d);
        case 'wrongKind':
          await db.customStatement(
            "UPDATE private_file_operations SET kind='put' WHERE operation_id='cleanup_one'",
          );
        case 'forgedProof':
        case 'missingTargetForgedProof':
          await db.customStatement(
            "UPDATE private_file_operations SET source_fingerprint=? WHERE operation_id='cleanup_one'",
            ['0' * 64],
          );
      }
      final debt = bootstrap.value;
      await expectLater(
        store.cleanupRetiredObjects(),
        throwsA(isA<PrivateFileException>()),
      );
      await expectLater(
        manifest.clearBootstrap(),
        throwsA(isA<PrivateFileException>()),
      );
      expect(bootstrap.value, debt);
      expect(await target('one').exists(), !fault.startsWith('missingTarget'));
      expect(await state('one'), 'deletePending');
    });
  }

  test(
    'failed secure prewrite retains old unrelated pool and object debt',
    () async {
      await publish('one');
      await publish('two', path: 'two.txt');
      final unrelated = await store.readVerified(binding('two'));
      try {
        await retireAll();
        final old = bootstrap.value;
        bootstrap.loseWrite = true;
        await expectLater(
          manifest.beginObjectRetirement('cleanup_one', binding('one')),
          throwsA(isA<PrivateFileException>()),
        );
        expect(bootstrap.value, old);
        expect(await target('one').exists(), isTrue);
        expect(await state('one'), 'deletePending');
        bootstrap.loseWrite = false;
        expect(await unrelated.read().expand((b) => b).toList(), _bytes);
      } finally {
        bootstrap.loseWrite = false;
        await unrelated.close();
      }
      await store.cleanupRetiredObjects();
    },
  );

  test(
    'held original descriptor close cannot publish delete or drop bootstrap',
    () async {
      await publish('one');
      await retireAll();
      final entered = Completer<void>();
      final release = Completer<void>();
      var closes = 0;
      final native = PrivateFileNativeIo(
        open: (f, mode) async {
          closes++;
          return _HeldClose(await f.open(mode: mode), entered, release);
        },
      );
      var completed = false;
      final cleaning = engine(
        native: native,
      ).cleanupRetiredObjects().then((_) => completed = true);
      final observed = cleaning.then<Object?>(
        (_) => null,
        onError: (Object e) => e,
      );
      try {
        await entered.future;
        expect(completed, isFalse);
        expect(await state('one'), 'deletePending');
        expect(await target('one').exists(), isTrue);
        expect((jsonDecode(bootstrap.value!) as Map)['version'], 4);
        release.complete();
        await cleaning;
        expect(completed, isTrue);
        expect(closes, 2);
        expect(await state('one'), 'deleted');
      } finally {
        if (!release.isCompleted) {
          release.complete();
        }
        await observed;
      }
    },
  );

  test(
    'unknown native close retains exact original debt key and ciphertext',
    () async {
      await publish('one');
      await retireAll();
      nativeDebt = true;
      final native = PrivateFileNativeIo(
        open: (f, mode) async => _UnknownClose(await f.open(mode: mode)),
      );
      await expectLater(
        engine(native: native).cleanupRetiredObjects(),
        throwsA(isA<PrivateFileNativeSettlementUnknown>()),
      );
      expect(await target('one').exists(), isTrue);
      expect(bootstrap.value, isNotNull);
      expect(owner.hasRetainedNativeHandles, isTrue);
      await expectLater(
        owner.close(),
        throwsA(isA<PrivateFileNativeSettlementUnknown>()),
      );
      await expectLater(
        owner.runOperation(() async {}),
        throwsA(isA<PrivateFileException>()),
      );
    },
  );

  test(
    'prepared capability refuses replaced ciphertext and keeps logical debt',
    () async {
      await publish('one');
      await retireAll();
      final capture = await manifest.beginObjectRetirement(
        'cleanup_one',
        binding('one'),
      );
      await owner.runOperation(() async {
        final native = await PrivateFileNativeIo().prepareUnlink(
          target: target('one'),
          binding: binding('one'),
          proof: capture.target.proof!,
          owner: owner,
          operationId: 'cleanup_one',
          envelope: envelope(),
        );
        // Replace the same canonical target after preparation. Authentication at
        // dispatch, not pathname equality, must refuse this newer byte sequence.
        final chunks = <List<int>>[];
        await envelope().write(
          binding: binding('one'),
          source: Stream.value(_bytes),
          append: (b) async {
            chunks.add(List<int>.from(b));
          },
        );
        await target('one').writeAsBytes(chunks.expand((b) => b).toList());
        await expectLater(
          manifest.finishObjectRetirement(capture, native),
          throwsA(isA<PrivateFileException>()),
        );
        await expectLater(native.close(), throwsA(isA<PrivateFileException>()));
        expect(await target('one').exists(), isTrue);
        expect(await state('one'), 'deletePending');
        expect(bootstrap.value, isNotNull);
      });
    },
  );

  test(
    'restart settles exact unlink debt after deletion and SQL rollback',
    () async {
      await publish('one');
      await retireAll();
      (db as _RetirementDb).interruptAfterUnlink = true;
      await expectLater(
        store.cleanupRetiredObjects(),
        throwsA(isA<PrivateFileException>()),
      );
      expect(await target('one').exists(), isFalse);
      expect(await state('one'), 'deletePending');
      final failure = logs.singleWhere(
        (line) => line.contains('origin=private_file_retirement_store'),
      );
      expect(
        failure,
        allOf(
          contains('event=storage.database_journal_recovery.failed'),
          contains('errorCode=private_file_manifest_invalid'),
          contains('failureCategory='),
          contains('operationId='),
        ),
      );
      final debt = bootstrap.value;
      expect(debt, isNotNull);
      await owner.close();
      await db.close();
      db = _RetirementDb(File('${root.path}/manifest.sqlite'));
      await acquire();
      expect(bootstrap.value, debt);
      await store.recover(_identity);
      final operationId = RegExp(
        r'operationId=([a-z0-9_]+)',
      ).firstMatch(failure)!.group(1)!;
      expect(
        logs,
        contains(
          allOf(
            contains('event=storage.database_journal_recovery.ok'),
            contains('operationId=$operationId'),
          ),
        ),
      );
      expect(await state('one'), 'deleted');
      expect(await target('one').exists(), isFalse);
      expect(bootstrap.value, isNull);
      expect(await manifest.hasUnsettledPrivateWork(), isFalse);
      await manifest.validateRetiredReferences();
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    },
  );

  test(
    'restart adopts exact cleanup only after real guard authentication and close',
    () async {
      await publish('one');
      await retireAll();
      await manifest.beginObjectRetirement('cleanup_one', binding('one'));
      final original = bootstrap.value;
      final oldNonce = owner.processNonce;
      await owner.close();
      await db.close();
      db = _RetirementDb(File('${root.path}/manifest.sqlite'));
      await acquire();
      expect(owner.processNonce, isNot(oldNonce));
      expect(bootstrap.value, original);
      await store.recover(_identity);
      expect(await target('one').exists(), isFalse);
      expect(await state('one'), 'deleted');
      expect(bootstrap.value, isNull);
      await manifest.validateRetiredReferences();
    },
  );
  test(
    '10k real history aliases retire in bounded128 PK order',
    () async {
      final published = await publish('one');
      final digest = crypto.sha256.convert(_bytes).toString();
      await db.transaction(() async {
        await db.customStatement(
          "UPDATE workspace_files SET current_revision=10001,local_revision=10001 WHERE id=?",
          [published.fileId],
        );
        await db.customStatement(
          "WITH RECURSIVE n(x) AS (SELECT 2 UNION ALL SELECT x+1 FROM n WHERE x<10001) "
          "INSERT INTO workspace_file_revisions(id,file_id,revision_number,storage_path,size_bytes,content_hash,mime_type,actor) "
          "SELECT x,?,x,'private-file:v1:history_'||x,?,?,'text/plain','user' FROM n",
          [published.fileId, _bytes.length, digest],
        );
        await db.customStatement(
          "INSERT INTO private_file_references(owner_namespace,reference_id,owner_kind,entity_id,slot,storage_kind,object_id,revision) "
          "SELECT 'guest','history_'||id,'workspaceRevision',CAST(id AS TEXT),'bytes','private','one',1 "
          'FROM workspace_file_revisions WHERE id>=2',
        );
      });
      final cursor = await manifest.captureWorkspaceHistoryRetirement(
        selection(),
        keepLast: 1,
      );
      var retired = 0;
      var pages = 0;
      while (true) {
        final page = await manifest.retireWorkspaceHistoryPage(cursor);
        expect(page.retired.length, lessThanOrEqualTo(128));
        expect(page.retired.every((r) => !r.physicalRemovalPending), isTrue);
        expect(page.retired.map((r) => r.referenceId), [
          for (var i = retired + 1; i <= retired + page.retired.length; i++)
            i == 1 ? published.revisionLocator.split(':').last : 'history_$i',
        ]);
        retired += page.retired.length;
        pages++;
        if (page.complete) {
          break;
        }
      }
      expect(retired, 10000);
      expect(pages, 79);
      expect(
        (await db
                .customSelect('SELECT COUNT(*) n FROM workspace_file_revisions')
                .getSingle())
            .read<int>('n'),
        1,
      );
      expect(
        (await db
                .customSelect(
                  "SELECT COUNT(*) n FROM private_file_references WHERE storage_kind='retired'",
                )
                .getSingle())
            .read<int>('n'),
        10000,
      );
      expect(await state('one'), 'live');
      expect(await target('one').exists(), isTrue);
      await manifest.validateRetiredReferences();
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    },
    // Three-file load exhausted 30s during all-row witness validation. Query
    // counts scale with rows; keep every proof and allow scheduling headroom.
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'history watermark excludes a later inserted low revision and fences changed head',
    () async {
      final published = await publish('one');
      await db.customStatement(
        'UPDATE workspace_files SET current_revision=3 WHERE id=?',
        [published.fileId],
      );
      final cursor = await manifest.captureWorkspaceHistoryRetirement(
        selection(),
        keepLast: 1,
      );
      // This revision is below the cutoff but its generated PK is newer than the
      // original watermark. It belongs to another admitted operation, not ours.
      await db.customStatement(
        "INSERT INTO workspace_file_revisions(file_id,revision_number,storage_path,size_bytes,content_hash,mime_type,actor) VALUES(?,2,?,?,?,'text/plain','user')",
        [
          published.fileId,
          'private-file:v1:late_history',
          _bytes.length,
          crypto.sha256.convert(_bytes).toString(),
        ],
      );
      await db.customStatement(
        "INSERT INTO private_file_references(owner_namespace,reference_id,owner_kind,entity_id,slot,storage_kind,object_id,revision) SELECT 'guest','late_history','workspaceRevision',CAST(id AS TEXT),'bytes','private','one',1 FROM workspace_file_revisions WHERE file_id=? AND revision_number=2",
        [published.fileId],
      );
      final page = await manifest.retireWorkspaceHistoryPage(cursor);
      expect(page.retired, hasLength(1));
      expect(page.complete, isTrue);
      expect(
        (await db
                .customSelect(
                  'SELECT revision_number FROM workspace_file_revisions',
                )
                .getSingle())
            .read<int>('revision_number'),
        2,
      );
      final next = await manifest.captureWorkspaceHistoryRetirement(
        selection(),
        keepLast: 1,
      );
      await db.customStatement(
        'UPDATE workspace_files SET local_revision=local_revision+1 WHERE id=?',
        [published.fileId],
      );
      await expectLater(
        manifest.retireWorkspaceHistoryPage(next),
        throwsA(isA<PrivateFileException>()),
      );
      expect(
        (await db
                .customSelect('SELECT COUNT(*) n FROM workspace_file_revisions')
                .getSingle())
            .read<int>('n'),
        1,
      );
    },
  );

  test(
    'logical tombstone settles while an actual target close is held; physical debt waits',
    () async {
      await publish('one');
      final entered = Completer<void>();
      final release = Completer<void>();
      var hold = false;
      final reader = engine(
        native: PrivateFileNativeIo(
          open: (f, mode) async {
            final handle = await f.open(mode: mode);
            return hold
                ? _HeldClose(handle, entered, release)
                : PrivateFileNativeCalls(handle);
          },
        ),
      );
      hold = true;
      final read = await reader.readVerified(binding('one'));
      await retireAll();
      expect(await state('one'), 'deletePending');
      expect(await target('one').exists(), isTrue);
      var completed = false;
      final cleaning = store.cleanupRetiredObjects().then(
        (_) => completed = true,
      );
      final outcome = cleaning.then<Object?>(
        (_) => null,
        onError: (Object e) => e,
      );
      try {
        await entered.future;
        expect(completed, isFalse);
        expect(await target('one').exists(), isTrue);
        release.complete();
        await cleaning;
        expect(await target('one').exists(), isFalse);
        expect(await state('one'), 'deleted');
      } finally {
        if (!release.isCompleted) {
          release.complete();
        }
        await outcome;
        await read.close();
      }
    },
  );

  test(
    'actual logical receipt INSERT failure rolls back feature reference and object together',
    () async {
      await publish('one');
      final before = await journalBytes();
      final captures = [
        await manifest.captureWorkspaceRetirement(selection()),
        await manifest.captureWorkspaceRetirement(selection(history: 1)),
      ];
      (db as _RetirementDb).failReferenceJournal = true;
      await expectLater(
        manifest.retireWorkspaceReferences(captures),
        throwsA(isA<PrivateFileException>()),
      );
      expect(await journalBytes(), before);
      expect(
        (await db
                .customSelect('SELECT is_deleted FROM workspace_files')
                .getSingle())
            .read<int>('is_deleted'),
        0,
      );
      expect(
        (await db
                .customSelect('SELECT COUNT(*) n FROM workspace_file_revisions')
                .getSingle())
            .read<int>('n'),
        1,
      );
      expect(
        (await db
                .customSelect(
                  "SELECT COUNT(*) n FROM private_file_references WHERE storage_kind='private'",
                )
                .getSingle())
            .read<int>('n'),
        2,
      );
      expect(await state('one'), 'live');
      expect(await target('one').exists(), isTrue);
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    },
  );

  test(
    'lost actual SQL commit ACK resolves only exact native result and original durable tuple',
    () async {
      await publish('one');
      await retireAll();
      final captured = await manifest.beginObjectRetirement(
        'cleanup_one',
        binding('one'),
      );
      await owner.runOperation(() async {
        final native = await PrivateFileNativeIo().prepareUnlink(
          target: target('one'),
          binding: binding('one'),
          proof: captured.target.proof!,
          owner: owner,
          operationId: 'cleanup_one',
          envelope: envelope(),
        );
        (db as _RetirementDb).loseCommitAck = true;
        try {
          await manifest.finishObjectRetirement(captured, native);
        } finally {
          await native.close();
        }
      });
      expect((db as _RetirementDb).actualLostCommitAcks, 1);
      expect(await target('one').exists(), isFalse);
      expect(await state('one'), 'deleted');
      expect(bootstrap.value, isNull);
      expect(await manifest.hasUnsettledPrivateWork(), isFalse);
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    },
  );

  test(
    'closing original generation during held descriptor close cannot publish retirement',
    () async {
      await publish('one');
      await retireAll();
      final entered = Completer<void>();
      final release = Completer<void>();
      final native = PrivateFileNativeIo(
        open: (f, mode) async =>
            _HeldClose(await f.open(mode: mode), entered, release),
      );
      final cleaning = engine(native: native).cleanupRetiredObjects();
      final observed = cleaning.then<Object?>(
        (_) => null,
        onError: (Object e) => e,
      );
      await entered.future;
      final closing = admission.closeAndWait();
      var closed = false;
      final joined = closing.then((_) => closed = true);
      try {
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        expect(await target('one').exists(), isTrue);
        expect(
          () => admission.open(_identity),
          throwsA(isA<LocalDataWorkAdmissionCloseException>()),
        );
        release.complete();
        expect(await observed, isA<PrivateFileException>());
        await joined;
        expect(await target('one').exists(), isTrue);
        expect(await state('one'), 'deletePending');
        expect(bootstrap.value, isNotNull);
      } finally {
        if (!release.isCompleted) {
          release.complete();
        }
        await observed;
        await joined;
      }
    },
  );

  test(
    'same namespace foreign original owner capability cannot dispatch local retirement',
    () async {
      await publish('one');
      await retireAll();
      final captured = await manifest.beginObjectRetirement(
        'cleanup_one',
        binding('one'),
      );
      final foreignRoot = await Directory.systemTemp.createTemp(
        'private-retirement-foreign-',
      );
      final foreignOwner = await PrivateFileOperationOwner.acquire(
        identity: _identity,
        admission: LocalDataWorkAdmissionBarrier(_identity),
        exports: LocalDataExportOperationBarrier(),
        lockDirectory: foreignRoot,
      );
      try {
        final foreignFile = File('${foreignRoot.path}/guest.one.1.ucpf');
        await foreignFile.writeAsBytes(await target('one').readAsBytes());
        await foreignOwner.runOperation(() async {
          final native = await PrivateFileNativeIo().prepareUnlink(
            target: foreignFile,
            binding: binding('one'),
            proof: captured.target.proof!,
            owner: foreignOwner,
            operationId: 'cleanup_one',
            envelope: envelope(),
          );
          try {
            await expectLater(
              manifest.finishObjectRetirement(captured, native),
              throwsA(isA<PrivateFileException>()),
            );
            expect(await foreignFile.exists(), isTrue);
            expect(await target('one').exists(), isTrue);
            expect(await state('one'), 'deletePending');
          } finally {
            await native.close();
          }
        });
      } finally {
        await foreignOwner.close();
        await foreignRoot.delete(recursive: true);
      }
      await store.cleanupRetiredObjects();
    },
  );

  test(
    'absent target capability cannot settle while a global alias exists',
    () async {
      await publish('one');
      await retireAll();
      final captured = await manifest.beginObjectRetirement(
        'cleanup_one',
        binding('one'),
      );
      await target('one').delete();
      final debt = bootstrap.value;
      await owner.runOperation(() async {
        final native = await PrivateFileNativeIo().prepareUnlink(
          target: target('one'),
          binding: binding('one'),
          proof: captured.target.proof!,
          owner: owner,
          operationId: 'cleanup_one',
          envelope: envelope(),
        );
        try {
          await db.customStatement(
            'INSERT INTO private_file_references(owner_namespace,reference_id,owner_kind,entity_id,slot,storage_kind,object_id,revision) '
            "VALUES('guest','competing_alias','projectHead','99','bytes','private','one',1)",
          );
          await expectLater(
            manifest.finishObjectRetirement(captured, native),
            throwsA(isA<PrivateFileException>()),
          );
          expect(await state('one'), 'deletePending');
          expect(bootstrap.value, debt);
        } finally {
          await native.close();
        }
      });
      await db.customStatement(
        "DELETE FROM private_file_references WHERE reference_id='competing_alias'",
      );
      await store.cleanupRetiredObjects();
      expect(await state('one'), 'deleted');
    },
  );

  test(
    'unused native capability owns one exact permanent guard and close physically releases it',
    () async {
      await publish('one');
      await retireAll();
      final captured = await manifest.beginObjectRetirement(
        'cleanup_one',
        binding('one'),
      );
      await owner.runOperation(() async {
        final native = await PrivateFileNativeIo().prepareUnlink(
          target: target('one'),
          binding: binding('one'),
          proof: captured.target.proof!,
          owner: owner,
          operationId: 'cleanup_one',
          envelope: envelope(),
        );
        final path = '${root.path}/.private-guest-retirement.lock';
        try {
          final held = await Process.run('dart', [
            'test/fixtures/private_file_lock_child.dart',
            'probe',
            path,
          ]);
          expect(held.exitCode, 73, reason: probeReason(held));
          expect(await target('one').exists(), isTrue);
        } finally {
          await native.close();
        }
        final free = await Process.run('dart', [
          'test/fixtures/private_file_lock_child.dart',
          'probe',
          path,
        ]);
        expect(free.exitCode, 0, reason: probeReason(free));
        await expectLater(
          manifest.finishObjectRetirement(captured, native),
          throwsA(isA<PrivateFileException>()),
        );
        expect(await target('one').exists(), isTrue);
      });
      await store.cleanupRetiredObjects();
    },
  );
}
