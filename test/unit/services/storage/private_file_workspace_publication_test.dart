// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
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

const _identity = LocalDataIdentity.guest();
const _key = '1111111111111111111111111111111111111111111111111111111111111111';
const _uuid = '00000000-0000-4000-8000-000000000001';
const _otherUuid = '00000000-0000-4000-8000-000000000002';
final _bytes = utf8.encode('synthetic authenticated workspace λ𐐀');

final class _Bootstrap extends SecureStorageService {
  String? value;
  @override
  Future<String?> readPrivateFileBootstrap() async => value;
  @override
  Future<void> writePrivateFileBootstrap(String value) async {
    this.value = value;
  }

  @override
  Future<void> deletePrivateFileBootstrap() async {
    value = null;
  }
}

final class _ForeignExpectation
    implements PrivateWorkspacePublicationExpectation {
  @override
  String get headLocator => 'private-file:v1:foreign_head';
  @override
  String get revisionLocator => 'private-file:v1:foreign_revision';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late AppDatabase db;
  late _Bootstrap bootstrap;
  late LocalDataWorkAdmissionBarrier admission;
  late LocalDataExportOperationBarrier exports;
  late PrivateFileOperationOwner owner;
  late PrivateFileManifest manifest;
  late ManifestPrivateFileStore store;

  PrivateWorkspaceWrite request({
    PrivateWorkspaceScope scope = PrivateWorkspaceScope.home,
    String uuid = _uuid,
    String path = 'synthetic.txt',
    bool absent = false,
    int? revision,
    String? expectedUuid,
  }) => PrivateWorkspaceWrite(
    scope: scope,
    scopeId: scope == PrivateWorkspaceScope.home ? null : 1,
    fileUuid: uuid,
    path: path,
    mimeType: 'text/plain',
    kind: PrivateWorkspaceKind.document,
    actor: PrivateWorkspaceActor.user,
    requiresAbsent: absent,
    expectedRevision: revision,
    expectedFileUuid: expectedUuid,
  );
  PrivateFileBinding binding(String object, [List<int>? bytes]) =>
      PrivateFileBinding(
        owner: _identity,
        objectId: object,
        revision: 1,
        logicalLength: (bytes ?? _bytes).length,
      );
  ManifestPrivateFileStore engine({
    PrivateFileNativeIo? native,
    PrivateFileRootKeyReader? readKey,
    void Function(PrivateFileWriteStep)? step,
  }) => ManifestPrivateFileStore(
    root: root,
    manifest: manifest,
    envelope: PrivateFileEnvelope(
      keys: PrivateFileKeys(readRoot: readKey ?? (_) async => _key),
    ),
    nativeIo: native,
    onWriteStep: step,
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

  Future<void> restart() async {
    await owner.close();
    await db.close();
    db = AppDatabase.forTesting(
      NativeDatabase(File('${root.path}/manifest.sqlite')),
    );
    await acquire();
  }

  Future<int> count(String table) async =>
      (await db.customSelect('SELECT COUNT(*) n FROM $table').getSingle())
          .read<int>('n');
  Future<void> checkCommittedJournal(
    String object,
    PrivateWorkspacePublicationReceipt receipt,
  ) async {
    final operation = await db
        .customSelect(
          'SELECT reference_id,expected_reference_version,phase FROM private_file_operations WHERE target_object_id=?',
          variables: [Variable.withString(object)],
        )
        .getSingle();
    expect(operation.read<String>('phase'), 'done');
    expect(
      operation.read<String>('reference_id'),
      receipt.headLocator.split(':').last,
    );
    expect(
      operation.read<int>('expected_reference_version'),
      receipt.headReferenceVersion,
    );
  }

  Future<List<int>> read(String locator) async {
    final lease = await store.readLocatorVerified(locator);
    try {
      return await lease.read().expand((chunk) => chunk).toList();
    } finally {
      await lease.close();
    }
  }

  Future<PrivateWorkspacePreparedPublication> prepare(
    String object, {
    PrivateWorkspaceWrite? write,
    ManifestPrivateFileStore? writer,
    String? text,
    void Function()? guard,
  }) async {
    final selected = writer ?? store;
    final expected = await selected.captureWorkspacePublication(
      write ?? request(),
    );
    return selected.prepareWorkspacePublication(
      binding(object),
      Stream.value(_bytes),
      expectation: expected,
      authoredText: text,
      checkCurrent: guard,
    );
  }

  Future<void> seedHead({
    String uuid = _uuid,
    String locator = 'legacy/synthetic.bin',
    String path = 'synthetic.txt',
    bool revision = false,
  }) async {
    await db.customStatement(
      'INSERT INTO workspace_files '
      '(id,file_uuid,scope,path,name,kind,size_bytes,storage_path,content_hash,mime_type,origin) '
      "VALUES(1,?,'home',?,'synthetic.txt','document',?,?,?,'text/plain','user')",
      [
        uuid,
        path,
        _bytes.length,
        locator,
        crypto.sha256.convert(_bytes).toString(),
      ],
    );
    if (revision) {
      await db.customStatement(
        'INSERT INTO workspace_file_revisions '
        '(id,file_id,revision_number,storage_path,size_bytes,content_hash,mime_type,actor) '
        "VALUES(1,1,1,?, ?,?,'text/plain','user')",
        [locator, _bytes.length, crypto.sha256.convert(_bytes).toString()],
      );
    }
  }

  test(
    'queued workspace edits retain one pending local version with v2 receipt',
    () async {
      final first = await (await prepare('queued_first')).publish();
      final second = await (await prepare(
        'queued_second',
        write: request(revision: 1, expectedUuid: _uuid),
      )).publish();
      expect(second.localRevision, first.localRevision);
      final rows = await db
          .customSelect(
            "SELECT expected_references_json FROM private_file_operations WHERE kind='preparedWorkspacePublication' AND target_object_id='queued_second'",
          )
          .get();
      expect(rows.length, 1);
      final receipt =
          jsonDecode(rows.single.read<String>('expected_references_json'))
              as Map<String, dynamic>;
      expect(receipt['version'], 2);
      expect((receipt['head'] as List).last, 1);
      await store.recover(_identity);
      expect(await read(second.headLocator), _bytes);
    },
  );

  test(
    'acknowledged workspace edit increments local version in same original TX',
    () async {
      final first = await (await prepare('ack_first')).publish();
      await db.customStatement(
        'UPDATE workspace_files SET pending_sync=0 WHERE id=?',
        [first.fileId],
      );
      final second = await (await prepare(
        'ack_second',
        write: request(revision: 1, expectedUuid: _uuid),
      )).publish();
      expect(second.localRevision, first.localRevision + 1);
      final row = await db
          .customSelect(
            'SELECT pending_sync,sync_disposition FROM workspace_files',
          )
          .getSingle();
      expect(row.read<int>('pending_sync'), 1);
      expect(row.read<String>('sync_disposition'), 'eligible');
    },
  );

  test(
    'sync acknowledgement between capture and publish refuses without overwriting original',
    () async {
      final first = await (await prepare('race_first')).publish();
      final next = await prepare(
        'race_second',
        write: request(revision: 1, expectedUuid: _uuid),
      );
      await db.customStatement(
        'UPDATE workspace_files SET pending_sync=0 WHERE id=?',
        [first.fileId],
      );
      try {
        await expectLater(next.publish(), throwsA(isA<PrivateFileException>()));
      } finally {
        await next.close();
      }
      final head = await db
          .customSelect(
            'SELECT current_revision,pending_sync FROM workspace_files',
          )
          .getSingle();
      expect(head.read<int>('current_revision'), 1);
      expect(head.read<int>('pending_sync'), 0);
      expect(await read(first.headLocator), _bytes);
      expect(await count('workspace_file_revisions'), 1);
    },
  );

  // These opt-in finite phases use the exact archived old production part,
  // then current production against its native DB/ciphertext. No fixture edits
  // a version field or synthesizes an old operation witness.
  final compatibilityMode = Platform.environment['WORKSPACE_V1_COMPAT_MODE'];
  final compatibilityRoot = Platform.environment['WORKSPACE_V1_COMPAT_ROOT'];
  if (compatibilityMode == 'produce' && compatibilityRoot != null) {
    test(
      'genuine old publisher exports verified and committed v1 native journals',
      () async {
        Future<void> archive(String phase) async {
          final destination = await Directory(
            '$compatibilityRoot/$phase',
          ).create(recursive: true);
          await db.customStatement('VACUUM INTO ?', [
            '${destination.path}/manifest.sqlite',
          ]);
          await for (final file in root.list()) {
            if (file is File && file.path.endsWith('.ucpf')) {
              await file.copy(
                '${destination.path}/${file.uri.pathSegments.last}',
              );
            }
          }
          await File(
            '${destination.path}/bootstrap.json',
          ).writeAsString(jsonEncode({'record': bootstrap.value}));
        }

        await (await prepare('old_first')).publish();
        var committedSnapshot = false;
        store = engine(
          step: (step) {
            if (step != PrivateFileWriteStep.afterManifestCommit) return;
            final destination = Directory('$compatibilityRoot/committed')
              ..createSync(recursive: true);
            final observation = sqlite.sqlite3.open(
              '${root.path}/manifest.sqlite',
            );
            try {
              final rows = observation.select(
                "SELECT phase FROM private_file_operations WHERE target_object_id='old_second'",
              );
              expect(rows.single['phase'], 'committed');
              expect(bootstrap.value, isNotNull);
              observation.execute('VACUUM INTO ?', [
                '${destination.path}/manifest.sqlite',
              ]);
            } finally {
              observation.close();
            }
            for (final file in root.listSync()) {
              if (file is File && file.path.endsWith('.ucpf')) {
                file.copySync(
                  '${destination.path}/${file.uri.pathSegments.last}',
                );
              }
            }
            File(
              '${destination.path}/bootstrap.json',
            ).writeAsStringSync(jsonEncode({'record': bootstrap.value}));
            committedSnapshot = true;
          },
        );
        final next = await prepare(
          'old_second',
          write: request(revision: 1, expectedUuid: _uuid),
        );
        final pending = await db
            .customSelect(
              "SELECT expected_references_json FROM private_file_operations WHERE target_object_id='old_second'",
            )
            .getSingle();
        expect(
          (jsonDecode(pending.read<String>('expected_references_json'))
              as Map)['version'],
          1,
        );
        await archive('verified');
        final receipt = await next.publish();
        expect(receipt.localRevision, 1);
        final committed = await db
            .customSelect(
              "SELECT expected_references_json FROM private_file_operations WHERE target_object_id='old_second'",
            )
            .getSingle();
        expect(
          (jsonDecode(committed.read<String>('expected_references_json'))
              as Map)['version'],
          1,
        );
        expect(committedSnapshot, isTrue);
        // Public publish returns only after actual close and terminal journal.
        // Preserve that distinct terminal evidence as well as the earlier hook.
        await archive('done');
        await next.close();
      },
    );
  }
  if (compatibilityMode == 'consume' && compatibilityRoot != null) {
    test(
      'current reader recovers genuine old v1 native journals without witness rewriting',
      () async {
        for (final phase in ['verified', 'committed']) {
          await owner.close();
          await db.close();
          await for (final file in root.list()) {
            if (file is File &&
                (file.path.endsWith('.ucpf') ||
                    file.path.contains('manifest.sqlite'))) {
              await file.delete();
            }
          }
          final archive = Directory('$compatibilityRoot/$phase');
          await for (final file in archive.list()) {
            if (file is File &&
                (file.path.endsWith('.ucpf') ||
                    file.path.endsWith('manifest.sqlite'))) {
              await file.copy('${root.path}/${file.uri.pathSegments.last}');
            }
          }
          bootstrap.value =
              (jsonDecode(
                        await File(
                          '${archive.path}/bootstrap.json',
                        ).readAsString(),
                      )
                      as Map)['record']
                  as String?;
          db = AppDatabase.forTesting(
            NativeDatabase(File('${root.path}/manifest.sqlite')),
          );
          await acquire();
          if (phase == 'verified') {
            await store.recover(_identity);
            final head = await db
                .customSelect('SELECT current_revision FROM workspace_files')
                .getSingle();
            expect(head.read<int>('current_revision'), 1);
            expect(await count('workspace_file_revisions'), 1);
            expect(
              await File('${root.path}/guest.old_second.1.ucpf').exists(),
              isFalse,
            );
          } else {
            // Inspect the existing immutable committed witness through its exact
            // manifest verifier. This callback asserts no unlink/native success.
            final operation = await db
                .customSelect(
                  "SELECT operation_id FROM private_file_operations WHERE target_object_id='old_second'",
                )
                .getSingle();
            final pending = await manifest.recoverPending();
            expect(pending, isNotNull);
            expect(
              pending!.operationId,
              operation.read<String>('operation_id'),
            );
            expect(pending.phase, 'committed');
            final disposition = await manifest.retireWorkspaceBytes(
              operation.read<String>('operation_id'),
              (kind, target) async {
                expect(kind, PrivateFilePreparedDisposition.committed);
                expect(target.binding.objectId, 'old_second');
              },
            );
            expect(disposition, PrivateFilePreparedDisposition.committed);
            await store.recover(_identity);
            expect(await manifest.recoverPending(), isNull);
            expect(
              await manifest.preparedPhase(
                operation.read<String>('operation_id'),
              ),
              'done',
            );
            final head = await db
                .customSelect(
                  'SELECT storage_path,local_revision FROM workspace_files',
                )
                .getSingle();
            expect(head.read<int>('local_revision'), 1);
            expect(await read(head.read<String>('storage_path')), _bytes);
            expect(await count('workspace_file_revisions'), 2);
          }
        }
      },
    );
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp(
      'private-workspace-publication-',
    );
    db = AppDatabase.forTesting(
      NativeDatabase(File('${root.path}/manifest.sqlite')),
    );
    bootstrap = _Bootstrap();
    admission = LocalDataWorkAdmissionBarrier(_identity);
    exports = LocalDataExportOperationBarrier();
    await acquire();
    await db.customStatement(
      "INSERT INTO projects(id,name) VALUES(1,'Synthetic')",
    );
    await db.customStatement(
      "INSERT INTO conversations(id,title) VALUES(1,'Synthetic')",
    );
  });
  tearDown(() async {
    await owner.close();
    await db.close();
    await root.delete(recursive: true);
  });

  for (final scope in PrivateWorkspaceScope.values) {
    test(
      'atomic new ${scope.name} head and generated immutable revision share verified target',
      () async {
        final expected = await store.captureWorkspacePublication(
          request(scope: scope, absent: true),
        );
        final prepared = await store.prepareWorkspacePublication(
          binding('new_${scope.name}'),
          Stream.value(_bytes),
          expectation: expected,
          authoredText: utf8.decode(_bytes),
        );
        expect(await count('workspace_files'), 0);
        expect(await count('workspace_file_revisions'), 0);
        expect(await count('private_file_references'), 0);
        final receipt = await prepared.publish();
        expect(receipt.fileId, greaterThan(0));
        expect(receipt.revisionId, greaterThan(0));
        expect(receipt.revision, 1);
        expect(receipt.localRevision, 0);
        expect(receipt.headReferenceVersion, 0);
        await checkCommittedJournal('new_${scope.name}', receipt);
        expect(receipt.headLocator, isNot(receipt.revisionLocator));
        expect(receipt.headLocator, expected.headLocator);
        expect(await count('private_file_references'), 2);
        final row = await db
            .customSelect('SELECT * FROM workspace_files')
            .getSingle();
        expect(row.read<String>('scope'), scope.name);
        expect(
          row.readNullable<int>('project_id'),
          scope == PrivateWorkspaceScope.project ? 1 : null,
        );
        expect(
          row.readNullable<int>('conversation_id'),
          scope == PrivateWorkspaceScope.chat ? 1 : null,
        );
        expect(row.read<String>('extracted_text'), utf8.decode(_bytes));
        expect(row.read<int>('pending_sync'), 1);
        expect(row.read<String>('sync_disposition'), 'eligible');
        expect(row.read<String>('sync_id'), _uuid);
        expect(bootstrap.value, isNull);
        expect(await read(receipt.headLocator), _bytes);
        expect(await read(receipt.revisionLocator), _bytes);
        expect(
          (await db.customSelect('PRAGMA foreign_key_check').get()),
          isEmpty,
        );
      },
    );
  }

  test(
    'replacement keeps immutable original revision while moving current head',
    () async {
      final first = await (await prepare('first')).publish();
      final nextBytes = utf8.encode('synthetic second revision');
      final expected = await store.captureWorkspacePublication(
        request(revision: 1, expectedUuid: _uuid),
      );
      final next = await store.prepareWorkspacePublication(
        binding('second', nextBytes),
        Stream.value(nextBytes),
        expectation: expected,
        authoredText: utf8.decode(nextBytes),
      );
      final second = await next.publish();
      expect(second.fileId, first.fileId);
      expect(second.revisionId, isNot(first.revisionId));
      expect(second.revision, 2);
      expect(second.localRevision, 0);
      expect(second.headReferenceVersion, 1);
      await checkCommittedJournal('second', second);
      expect(second.headLocator, first.headLocator);
      expect(second.revisionLocator, isNot(first.revisionLocator));
      expect(await count('workspace_files'), 1);
      expect(await count('workspace_file_revisions'), 2);
      expect(await count('private_file_references'), 3);
      expect(await read(first.revisionLocator), _bytes);
      expect(await read(second.headLocator), nextBytes);
    },
  );

  test(
    'admitted legacy replacement preserves original bytes and revision alias',
    () async {
      final original = File('${root.path}/original.txt');
      await original.writeAsBytes(_bytes, flush: true);
      await seedHead(locator: original.path, revision: true);
      final hash = crypto.sha256.convert(_bytes).toString();
      await manifest.registerLegacyReference(
        referenceId: 'legacy_head',
        kind: 'workspaceHead',
        entityId: '1',
        slot: 'bytes',
        locator: original.path,
        fingerprint: hash,
      );
      await manifest.registerLegacyReference(
        referenceId: 'legacy_revision',
        kind: 'workspaceRevision',
        entityId: '1',
        slot: 'bytes',
        locator: original.path,
        fingerprint: hash,
      );
      final receipt = await (await prepare('replacement')).publish();
      expect(receipt.revision, 2);
      expect(receipt.headLocator, 'private-file:v1:legacy_head');
      expect(await original.readAsBytes(), _bytes);
      final old = await db
          .customSelect(
            'SELECT storage_path FROM workspace_file_revisions WHERE id=1',
          )
          .getSingle();
      expect(old.read<String>('storage_path'), original.path);
      expect(
        (await db
                .customSelect(
                  "SELECT storage_kind FROM private_file_references WHERE reference_id='legacy_revision'",
                )
                .getSingle())
            .read<String>('storage_kind'),
        'legacy',
      );
    },
  );

  test(
    'held ciphertext preparation exposes no feature row or revision',
    () async {
      final entered = Completer<void>();
      final release = Completer<String?>();
      final held = engine(
        readKey: (_) {
          if (!entered.isCompleted) {
            entered.complete();
          }
          return release.future;
        },
      );
      final future = prepare('held', writer: held);
      final observed = expectLater(
        future,
        completion(isA<PrivateWorkspacePreparedPublication>()),
      );
      await entered.future;
      try {
        expect(await count('workspace_files'), 0);
        expect(await count('workspace_file_revisions'), 0);
        expect(await count('private_file_references'), 0);
      } finally {
        release.complete(_key);
      }
      final candidate = await future;
      await observed;
      await candidate.close();
      expect(await count('workspace_files'), 0);
      expect(bootstrap.value, isNull);
    },
  );

  test(
    'concurrent absent insertion preserves competitor and retires only candidate',
    () async {
      final candidate = await prepare('race', write: request(absent: true));
      await seedHead(uuid: _otherUuid);
      await expectLater(
        candidate.publish(),
        throwsA(isA<PrivateFileException>()),
      );
      expect(
        (await db
                .customSelect('SELECT file_uuid FROM workspace_files')
                .getSingle())
            .read<String>('file_uuid'),
        _otherUuid,
      );
      expect(await count('workspace_file_revisions'), 0);
      expect(await count('private_file_references'), 0);
      expect(await File('${root.path}/guest.race.1.ucpf').exists(), isFalse);
      expect(bootstrap.value, isNull);
    },
  );

  test(
    'same UUID inserted at another logical key rejects actual unique-index race',
    () async {
      final candidate = await prepare(
        'uuid_race',
        write: request(absent: true),
      );
      await seedHead(path: 'other.txt');
      await expectLater(candidate.publish(), throwsA(anything));
      expect(
        (await db.customSelect('SELECT path FROM workspace_files').getSingle())
            .read<String>('path'),
        'other.txt',
      );
      expect(await count('workspace_file_revisions'), 0);
      expect(await count('private_file_references'), 0);
      expect(
        await File('${root.path}/guest.uuid_race.1.ucpf').exists(),
        isFalse,
      );
      expect(bootstrap.value, isNull);
    },
  );

  test(
    'head scope changed after preparation refuses publication and retains foreign scope',
    () async {
      await seedHead();
      final candidate = await prepare('scope_race');
      await db.customStatement(
        "UPDATE workspace_files SET scope='chat',conversation_id=1 WHERE id=1",
      );
      await expectLater(
        candidate.publish(),
        throwsA(isA<PrivateFileException>()),
      );
      final row = await db
          .customSelect('SELECT scope,conversation_id FROM workspace_files')
          .getSingle();
      expect(row.read<String>('scope'), 'chat');
      expect(row.read<int>('conversation_id'), 1);
      expect(await count('workspace_file_revisions'), 0);
      expect(bootstrap.value, isNull);
    },
  );

  for (final field in [
    'storage_path',
    'size_bytes',
    'content_hash',
    'current_revision',
    'local_revision',
    'updated_at',
    'path',
    'is_deleted',
    'file_uuid',
  ]) {
    test(
      'actual head $field change rejects old prepared CAS without overwrite',
      () async {
        await seedHead();
        final candidate = await prepare('changed_$field');
        final values = <String, Object>{
          'storage_path': 'legacy/changed.bin',
          'size_bytes': 1,
          'content_hash': crypto.sha256.convert([1]).toString(),
          'current_revision': 2,
          'local_revision': 1,
          'updated_at': 0,
          'path': 'changed.txt',
          'is_deleted': 1,
          'file_uuid': _otherUuid,
        };
        await db.customStatement(
          'UPDATE workspace_files SET $field=? WHERE id=1',
          [values[field]],
        );
        await expectLater(
          candidate.publish(),
          throwsA(isA<PrivateFileException>()),
        );
        final row = await db
            .customSelect('SELECT $field FROM workspace_files WHERE id=1')
            .getSingle();
        expect(row.data[field], values[field]);
        expect(await count('workspace_file_revisions'), 0);
        expect(
          await File('${root.path}/guest.changed_$field.1.ucpf').exists(),
          isFalse,
        );
        expect(bootstrap.value, isNull);
      },
    );
  }

  for (final stage in ['revision', 'reference', 'object', 'journal']) {
    test(
      'actual $stage transaction failure rolls back new head and every alias',
      () async {
        final candidate = await prepare('rollback_$stage');
        final sql = <String, String>{
          'revision':
              "CREATE TRIGGER reject_revision BEFORE INSERT ON workspace_file_revisions BEGIN SELECT RAISE(ABORT,'synthetic'); END",
          'reference':
              "CREATE TRIGGER reject_reference BEFORE INSERT ON private_file_references WHEN NEW.owner_kind='workspaceRevision' BEGIN SELECT RAISE(ABORT,'synthetic'); END",
          'object':
              "CREATE TRIGGER reject_object BEFORE UPDATE ON private_file_objects WHEN NEW.state='live' BEGIN SELECT RAISE(ABORT,'synthetic'); END",
          'journal':
              "CREATE TRIGGER reject_journal BEFORE UPDATE ON private_file_operations WHEN NEW.phase='committed' BEGIN SELECT RAISE(ABORT,'synthetic'); END",
        };
        await db.customStatement(sql[stage]!);
        await expectLater(candidate.publish(), throwsA(anything));
        expect(await count('workspace_files'), 0);
        expect(await count('workspace_file_revisions'), 0);
        expect(await count('private_file_references'), 0);
        expect(
          await File('${root.path}/guest.rollback_$stage.1.ucpf').exists(),
          isFalse,
        );
        expect(bootstrap.value, isNull);
      },
    );
  }

  test(
    'revision insertion failure restores original private head and immutable history',
    () async {
      final first = await (await prepare('original')).publish();
      final candidate = await prepare('replace_failure');
      await db.customStatement(
        "CREATE TRIGGER reject_revision BEFORE INSERT ON workspace_file_revisions BEGIN SELECT RAISE(ABORT,'synthetic'); END",
      );
      await expectLater(candidate.publish(), throwsA(anything));
      expect(await count('workspace_files'), 1);
      expect(await count('workspace_file_revisions'), 1);
      expect(await count('private_file_references'), 2);
      expect(await read(first.headLocator), _bytes);
      expect(await read(first.revisionLocator), _bytes);
      expect(bootstrap.value, isNull);
    },
  );

  for (final text in ['wrong synthetic text', 'λ']) {
    test(
      'authored UTF8 cache mismatch ${text.length} cannot publish',
      () async {
        final candidate = await prepare('cache_${text.length}', text: text);
        await expectLater(
          candidate.publish(),
          throwsA(
            isA<PrivateFileException>().having(
              (e) => e.errorCode,
              'code',
              AppErrorCode.privateFileAuthenticationFailed,
            ),
          ),
        );
        expect(await count('workspace_files'), 0);
        expect(bootstrap.value, isNull);
      },
    );
  }

  test('oversized authored cache refuses before journal and bytes', () async {
    final expected = await store.captureWorkspacePublication(request());
    await expectLater(
      store.prepareWorkspacePublication(
        binding('oversize_cache'),
        Stream.value(_bytes),
        expectation: expected,
        authoredText: 'x' * (25 * 1024 * 1024 + 1),
      ),
      throwsA(isA<PrivateFileException>()),
    );
    expect(await count('private_file_operations'), 0);
    expect(await count('workspace_files'), 0);
    expect(bootstrap.value, isNull);
  });

  test(
    'corrupt verified candidate refuses publication before any feature bytes escape',
    () async {
      final candidate = await prepare('corrupt');
      final file = File('${root.path}/guest.corrupt.1.ucpf');
      final bytes = await file.readAsBytes();
      bytes[bytes.length - 1] ^= 1;
      await file.writeAsBytes(bytes, flush: true);
      await expectLater(
        candidate.publish(),
        throwsA(isA<PrivateFileException>()),
      );
      expect(await count('workspace_files'), 0);
      expect(await count('workspace_file_revisions'), 0);
      expect(bootstrap.value, isNull);
    },
  );

  test('repeated publish and close cannot insert another revision', () async {
    final candidate = await prepare('once');
    await candidate.publish();
    await expectLater(
      candidate.publish(),
      throwsA(isA<PrivateFileException>()),
    );
    await candidate.close();
    await candidate.close();
    expect(await count('workspace_file_revisions'), 1);
    expect(await count('private_file_references'), 2);
  });

  test(
    'caller-created workspace expectation refuses without changing bootstrap',
    () async {
      await expectLater(
        store.prepareWorkspacePublication(
          binding('foreign'),
          Stream.value(_bytes),
          expectation: _ForeignExpectation(),
        ),
        throwsA(isA<PrivateFileException>()),
      );
      expect(await count('workspace_files'), 0);
      expect(await count('private_file_operations'), 0);
      expect(bootstrap.value, isNull);
    },
  );

  test(
    'expectation from another actual manifest instance cannot authorize publication',
    () async {
      final expected = await store.captureWorkspacePublication(request());
      final foreign = ManifestPrivateFileStore(
        root: root,
        manifest: PrivateFileManifest(
          database: db,
          bootstrap: bootstrap,
          owner: owner,
        ),
        envelope: PrivateFileEnvelope(
          keys: PrivateFileKeys(readRoot: (_) async => _key),
        ),
      );
      await expectLater(
        foreign.prepareWorkspacePublication(
          binding('foreign_manifest'),
          Stream.value(_bytes),
          expectation: expected,
        ),
        throwsA(isA<PrivateFileException>()),
      );
      expect(bootstrap.value, isNull);
      expect(await count('workspace_files'), 0);
    },
  );

  test(
    'unsettled native close holds owner and blocks prepared receipt',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final native = PrivateFileNativeIo(
        open: (file, mode) async =>
            _HeldClose(await file.open(mode: mode), entered, release),
      );
      var completed = false;
      final work = prepare('held_close', writer: engine(native: native)).then((
        value,
      ) {
        completed = true;
        return value;
      });
      final observed = expectLater(
        work,
        completion(isA<PrivateWorkspacePreparedPublication>()),
      );
      await entered.future;
      try {
        expect(completed, isFalse);
        expect(owner.hasRetainedNativeHandles, isTrue);
        expect(await count('workspace_files'), 0);
      } finally {
        release.complete();
      }
      final candidate = await work;
      await observed;
      await candidate.close();
      expect(owner.hasRetainedNativeHandles, isFalse);
    },
  );

  test(
    'retired caller guard after held key read cannot append or publish',
    () async {
      final entered = Completer<void>();
      final release = Completer<String?>();
      var current = true;
      final held = engine(
        readKey: (_) {
          if (!entered.isCompleted) {
            entered.complete();
          }
          return release.future;
        },
      );
      final future = prepare(
        'guard',
        writer: held,
        guard: () {
          if (!current) {
            throw StateError('synthetic retired caller');
          }
        },
      );
      final observed = expectLater(future, throwsA(isA<StateError>()));
      await entered.future;
      current = false;
      release.complete(_key);
      await observed;
      expect(await count('workspace_files'), 0);
      expect(await File('${root.path}/guest.guard.1.ucpf').exists(), isFalse);
      expect(bootstrap.value, isNull);
    },
  );

  test(
    'closed then reopened A-to-B-to-A generation refuses prepared publication',
    () async {
      final candidate = await prepare('old_generation');
      await admission.closeAndWait();
      admission.open(
        LocalDataIdentity.authenticated('synthetic-other-account'),
      );
      await admission.closeAndWait();
      admission.open(_identity);
      await expectLater(
        candidate.publish(),
        throwsA(isA<PrivateFileException>()),
      );
      expect(await count('workspace_files'), 0);
      expect(bootstrap.value, isNull);
    },
  );

  for (final step in [
    PrivateFileWriteStep.afterTempWrite,
    PrivateFileWriteStep.afterRename,
  ]) {
    test(
      'restart after ${step.name} aborts authenticated candidate without new row',
      () async {
        final crashing = engine(
          step: (current) {
            if (current == step) {
              throw const PrivateFileSimulatedCrash();
            }
          },
        );
        await expectLater(
          prepare('crash_${step.name}', writer: crashing),
          throwsA(isA<PrivateFileSimulatedCrash>()),
        );
        expect(await count('workspace_files'), 0);
        expect(bootstrap.value, isNotNull);
        await restart();
        await store.recover(_identity);
        expect(await count('workspace_files'), 0);
        expect(await count('workspace_file_revisions'), 0);
        expect(
          await File('${root.path}/guest.crash_${step.name}.1.ucpf').exists(),
          isFalse,
        );
        expect(bootstrap.value, isNull);
      },
    );
  }

  test(
    'unknown commit ACK and rewritten head preserve immutable committed ciphertext',
    () async {
      final futureBytes = utf8.encode('synthetic future head bytes');
      final futureBinding = binding('future_head', futureBytes);
      final futureProof = await store.put(
        futureBinding,
        Stream.value(futureBytes),
      );
      final crashing = engine(
        step: (step) {
          if (step == PrivateFileWriteStep.afterManifestCommit) {
            throw const PrivateFileSimulatedCrash();
          }
        },
      );
      final candidate = await prepare('unknown_ack', writer: crashing);
      await expectLater(
        candidate.publish(),
        throwsA(isA<PrivateFileSimulatedCrash>()),
      );
      final revision =
          (await db
                  .customSelect(
                    'SELECT storage_path FROM workspace_file_revisions',
                  )
                  .getSingle())
              .read<String>('storage_path');
      final head =
          (await db
                  .customSelect('SELECT storage_path FROM workspace_files')
                  .getSingle())
              .read<String>('storage_path');
      await db.transaction(() async {
        await db.customStatement(
          'UPDATE workspace_files SET size_bytes=?,content_hash=?,current_revision=2,local_revision=1,extracted_text=NULL WHERE id=1',
          [futureBytes.length, futureProof.logicalSha256],
        );
        await db.customStatement(
          'UPDATE private_file_references SET object_id=?,revision=1,reference_version=reference_version+1 '
          "WHERE owner_namespace='guest' AND owner_kind='workspaceHead'",
          ['future_head'],
        );
      });
      expect(bootstrap.value, isNotNull);
      await restart();
      await store.recover(_identity);
      expect(bootstrap.value, isNull);
      expect(await read(head), futureBytes);
      expect(await read(revision), _bytes);
      expect(
        await File('${root.path}/guest.unknown_ack.1.ucpf').exists(),
        isTrue,
      );
    },
  );

  for (final phase in ['precommit', 'committed-new', 'committed-replacement']) {
    test('restart rejects forged $phase journal reference version', () async {
      final replacing = phase != 'committed-new';
      if (replacing) {
        await (await prepare('version_original')).publish();
      }
      final crashStep = phase == 'precommit'
          ? PrivateFileWriteStep.afterRename
          : PrivateFileWriteStep.afterManifestCommit;
      final crashing = engine(
        step: (step) {
          if (step == crashStep) {
            throw const PrivateFileSimulatedCrash();
          }
        },
      );
      final object = 'forged_${phase.replaceAll('-', '_')}';
      if (phase == 'precommit') {
        await expectLater(
          prepare(object, writer: crashing),
          throwsA(isA<PrivateFileSimulatedCrash>()),
        );
      } else {
        final candidate = await prepare(object, writer: crashing);
        await expectLater(
          candidate.publish(),
          throwsA(isA<PrivateFileSimulatedCrash>()),
        );
      }
      final operation = await db
          .customSelect(
            'SELECT phase,expected_reference_version FROM private_file_operations WHERE target_object_id=?',
            variables: [Variable.withString(object)],
          )
          .getSingle();
      expect(
        operation.read<String>('phase'),
        phase == 'precommit' ? 'planned' : 'committed',
      );
      expect(
        operation.read<int>('expected_reference_version'),
        phase == 'committed-replacement' ? 1 : 0,
      );
      await db.customStatement(
        'UPDATE private_file_operations SET expected_reference_version=expected_reference_version+1 WHERE target_object_id=?',
        [object],
      );
      final headCount = await count('workspace_files');
      final revisionCount = await count('workspace_file_revisions');
      final aliasCount = await count('private_file_references');
      await restart();
      await expectLater(
        store.recover(_identity),
        throwsA(isA<PrivateFileException>()),
      );
      expect(bootstrap.value, isNotNull);
      expect(await File('${root.path}/guest.$object.1.ucpf').exists(), isTrue);
      expect(await count('workspace_files'), headCount);
      expect(await count('workspace_file_revisions'), revisionCount);
      expect(await count('private_file_references'), aliasCount);
      if (replacing) {
        expect(
          await File('${root.path}/guest.version_original.1.ucpf').exists(),
          isTrue,
        );
      }
    });
  }

  for (final mutation in ['missing', 'kind', 'future', 'foreign']) {
    test(
      'restart $mutation prepared journal retains ciphertext and bootstrap debt',
      () async {
        final crashing = engine(
          step: (step) {
            if (step == PrivateFileWriteStep.afterRename) {
              throw const PrivateFileSimulatedCrash();
            }
          },
        );
        await expectLater(
          prepare('debt_$mutation', writer: crashing),
          throwsA(isA<PrivateFileSimulatedCrash>()),
        );
        final operation = (await db
            .customSelect(
              'SELECT operation_id,expected_references_json FROM private_file_operations',
            )
            .getSingle());
        final id = operation.read<String>('operation_id');
        if (mutation == 'missing') {
          await db.customStatement('DELETE FROM private_file_leases');
          await db.customStatement('DELETE FROM private_file_operations');
        } else if (mutation == 'kind') {
          await db.customStatement(
            "UPDATE private_file_operations SET kind='put'",
          );
        } else if (mutation == 'future') {
          final json =
              jsonDecode(operation.read<String>('expected_references_json'))
                  as Map<String, dynamic>;
          json['version'] = 3;
          await db.customStatement(
            'UPDATE private_file_operations SET expected_references_json=?',
            [jsonEncode(json)],
          );
        } else {
          bootstrap.value = jsonEncode({
            'version': 3,
            'owner': 'foreign',
            'operation': id,
          });
        }
        await restart();
        await expectLater(
          store.recover(_identity),
          throwsA(isA<PrivateFileException>()),
        );
        expect(bootstrap.value, isNotNull);
        expect(
          await File('${root.path}/guest.debt_$mutation.1.ucpf').exists(),
          isTrue,
        );
        expect(await count('workspace_files'), 0);
      },
    );
  }

  for (final policy in ['absent', 'revision', 'uuid']) {
    test(
      'capture enforces explicit $policy expectation before prewriting any journal',
      () async {
        await seedHead();
        final write = switch (policy) {
          'absent' => request(absent: true),
          'revision' => request(revision: 2),
          _ => request(expectedUuid: _otherUuid),
        };
        await expectLater(
          store.captureWorkspacePublication(write),
          throwsA(isA<PrivateFileException>()),
        );
        expect(await count('private_file_operations'), 0);
        expect(bootstrap.value, isNull);
      },
    );
  }

  for (final column in [
    'legacy_project_file_id',
    'legacy_agent_workspace_file_id',
  ]) {
    test(
      'legacy-associated $column refuses ordinary workspace publication',
      () async {
        await seedHead();
        await db.customStatement('UPDATE workspace_files SET $column=1');
        await expectLater(
          store.captureWorkspacePublication(request()),
          throwsA(isA<PrivateFileException>()),
        );
        expect(await count('private_file_operations'), 0);
        expect(bootstrap.value, isNull);
      },
    );
  }

  test(
    'missing root key refuses and joins unpublished native cleanup',
    () async {
      await expectLater(
        prepare('missing_key', writer: engine(readKey: (_) async => null)),
        throwsA(
          isA<PrivateFileException>().having(
            (e) => e.errorCode,
            'code',
            AppErrorCode.privateFileKeyUnavailable,
          ),
        ),
      );
      expect(await count('workspace_files'), 0);
      expect(owner.hasRetainedNativeHandles, isFalse);
      expect(bootstrap.value, isNull);
    },
  );

  test(
    'invalid Unicode component and control character refuse before capture',
    () {
      for (final path in [
        'λ' * 128,
        'synthetic\nname',
        '../escape',
        'dir//name',
      ]) {
        expect(() => request(path: path), throwsA(isA<PrivateFileException>()));
      }
    },
  );

  test(
    'generic commitReferences cannot publish prepared workspace journal',
    () async {
      final candidate = await prepare('generic');
      final id =
          (await db
                  .customSelect(
                    'SELECT operation_id FROM private_file_operations',
                  )
                  .getSingle())
              .read<String>('operation_id');
      await expectLater(
        manifest.commitReferences(id),
        throwsA(isA<PrivateFileException>()),
      );
      expect(await count('workspace_files'), 0);
      expect(await count('private_file_references'), 0);
      await candidate.close();
      expect(bootstrap.value, isNull);
    },
  );

  test('bounded two-alias journal contains no authored plaintext', () async {
    final candidate = await prepare('bounded', text: utf8.decode(_bytes));
    final raw =
        (await db
                .customSelect(
                  'SELECT expected_references_json FROM private_file_operations',
                )
                .getSingle())
            .read<String>('expected_references_json');
    expect(utf8.encode(raw).length, lessThanOrEqualTo(8192));
    expect(raw, contains('revisionReference'));
    expect(raw, isNot(contains('synthetic authenticated workspace')));
    await candidate.publish();
  });
}
