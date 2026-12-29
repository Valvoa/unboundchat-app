// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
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

const _guest = LocalDataIdentity.guest();
const _key = '1111111111111111111111111111111111111111111111111111111111111111';
final _original = utf8.encode(
  'synthetic original kept until separately qualified retirement',
);
final _content = utf8.encode(
  'synthetic prepared publication authenticated marker',
);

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

final class _PublicationDb extends AppDatabase {
  _PublicationDb(File file) : super.forTesting(NativeDatabase(file));
  bool losePlanningAck = false;
  Future<void> Function()? afterPlanningCommit;

  @override
  Future<T> transaction<T>(
    Future<T> Function() action, {
    bool requireNew = false,
  }) async {
    final result = await super.transaction(action, requireNew: requireNew);
    if (losePlanningAck) {
      losePlanningAck = false;
      await afterPlanningCommit?.call();
      throw StateError('Synthetic lost planning COMMIT acknowledgement');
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late List<String> logs;
  late File original;
  late AppDatabase db;
  late _Bootstrap bootstrap;
  late LocalDataWorkAdmissionBarrier admission;
  late LocalDataExportOperationBarrier exports;
  late PrivateFileOperationOwner owner;
  late PrivateFileManifest manifest;
  late ManifestPrivateFileStore store;

  PrivateFileBinding binding([String object = 'candidate']) =>
      PrivateFileBinding(
        owner: _guest,
        objectId: object,
        revision: 1,
        logicalLength: _content.length,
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
  Future<int> count(String sql) async =>
      (await db.customSelect(sql).getSingle()).read<int>('n');
  Future<void> acquire() async {
    owner = await PrivateFileOperationOwner.acquire(
      identity: _guest,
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
    db = _PublicationDb(File('${root.path}/manifest.sqlite'));
    await acquire();
  }

  Future<PrivateFilePublicationExpectation> capture() =>
      store.capturePublication(
        referenceId: 'project_1_head',
        feature: PrivateFileLegacyFeature.projectHead,
        entityId: 1,
      );
  Future<void> legacyReference() => manifest.registerLegacyReference(
    referenceId: 'project_1_head',
    kind: 'projectHead',
    entityId: '1',
    slot: 'bytes',
    locator: original.path,
    fingerprint: crypto.sha256.convert(_original).toString(),
  );
  Future<List<int>> read(ManifestPrivateFileStore reader) async {
    final lease = await reader.readLocatorVerified(
      'private-file:v1:project_1_head',
    );
    try {
      return await lease.read().expand((chunk) => chunk).toList();
    } finally {
      await lease.close();
    }
  }

  setUp(() async {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    root = await Directory.systemTemp.createTemp('private-publication-');
    original = File('${root.path}/original.bin');
    await original.writeAsBytes(_original, flush: true);
    db = _PublicationDb(File('${root.path}/manifest.sqlite'));
    bootstrap = _Bootstrap();
    admission = LocalDataWorkAdmissionBarrier(_guest);
    exports = LocalDataExportOperationBarrier();
    await acquire();
    await db.customStatement(
      "INSERT INTO projects(id,name) VALUES(1,'Synthetic project')",
    );
    await db.customStatement(
      'INSERT INTO project_files(id,project_id,file_path,file_name,kind,file_size,content_hash) '
      "VALUES(1,1,?,'synthetic','document',?,?)",
      [
        original.path,
        _original.length,
        crypto.sha256.convert(_original).toString(),
      ],
    );
  });
  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    await owner.close();
    await db.close();
    await root.delete(recursive: true);
  });

  test(
    'stale capture planning retires only its proven SQL-free bootstrap',
    () async {
      await legacyReference();
      final expected = await capture();
      await db.customStatement(
        'UPDATE project_files SET local_revision=9 WHERE id=1',
      );
      await expectLater(
        store.preparePublication(
          binding(),
          Stream.value(_content),
          expectation: expected,
        ),
        throwsA(isA<PrivateFileException>()),
      );
      expect(bootstrap.value, isNull);
      expect(
        logs,
        contains(
          allOf(
            contains('event=storage.database_journal_recovery.failed'),
            contains('origin=private_file_publication'),
            contains('errorCode=private_file_manifest_invalid'),
            contains('failureCategory='),
            contains('operationId='),
          ),
        ),
      );
      expect(await count('SELECT COUNT(*) n FROM private_file_objects'), 0);
      expect(await count('SELECT COUNT(*) n FROM private_file_operations'), 0);
      expect(await count('SELECT COUNT(*) n FROM private_file_leases'), 0);
      expect(
        await count(
          'SELECT COUNT(*) n FROM project_files WHERE local_revision=9',
        ),
        1,
      );
      expect(
        await count(
          "SELECT COUNT(*) n FROM private_file_references WHERE storage_kind='legacy' AND reference_version=0",
        ),
        1,
      );
      expect(await original.readAsBytes(), _original);
      await restart();
      await store.recover(_guest);
      final fresh = await store.preparePublication(
        binding('fresh'),
        Stream.value(_content),
        expectation: await capture(),
      );
      await fresh.close();
      expect(bootstrap.value, isNull);
    },
  );

  test(
    'planning SQL rollback retires the exact bootstrap and permits retry',
    () async {
      await db.customStatement(
        'CREATE TEMP TRIGGER synthetic_plan_refusal BEFORE INSERT ON private_file_operations '
        "WHEN NEW.kind='preparedPublication' BEGIN SELECT RAISE(ABORT,'synthetic plan refusal'); END",
      );
      await expectLater(
        store.preparePublication(
          binding(),
          Stream.value(_content),
          expectation: await capture(),
        ),
        throwsA(anything),
      );
      expect(bootstrap.value, isNull);
      expect(await count('SELECT COUNT(*) n FROM private_file_objects'), 0);
      expect(await count('SELECT COUNT(*) n FROM private_file_operations'), 0);
      await db.customStatement('DROP TRIGGER synthetic_plan_refusal');
      final fresh = await store.preparePublication(
        binding(),
        Stream.value(_content),
        expectation: await capture(),
      );
      await fresh.close();
      expect(bootstrap.value, isNull);
    },
  );

  test(
    'lost planning ACK reconciles the actual committed journal before retirement',
    () async {
      final expected = await capture();
      (db as _PublicationDb).losePlanningAck = true;
      await expectLater(
        store.preparePublication(
          binding(),
          Stream.value(_content),
          expectation: expected,
        ),
        throwsA(isA<PrivateFileException>()),
      );
      expect(bootstrap.value, isNull);
      expect(
        await count(
          "SELECT COUNT(*) n FROM private_file_operations WHERE phase='aborted'",
        ),
        1,
      );
      expect(
        await File('${root.path}/guest.candidate.1.ucpf').exists(),
        isFalse,
      );
      expect(await original.readAsBytes(), _original);
      await restart();
      await store.recover(_guest);
      expect(await manifest.hasUnsettledPrivateWork(), isFalse);
    },
  );

  test(
    'uncertain planning ownership retains the exact SQL and bootstrap debt',
    () async {
      final expected = await capture();
      final database = db as _PublicationDb;
      database.losePlanningAck = true;
      database.afterPlanningCommit = () => db.customStatement(
        "UPDATE private_file_objects SET logical_length=logical_length+1 WHERE object_id='candidate'",
      );
      await expectLater(
        store.preparePublication(
          binding(),
          Stream.value(_content),
          expectation: expected,
        ),
        throwsA(isA<PrivateFileException>()),
      );
      final debt = bootstrap.value;
      expect(debt, isNotNull);
      expect(
        await count(
          "SELECT COUNT(*) n FROM private_file_operations WHERE phase='planned'",
        ),
        1,
      );
      await restart();
      await expectLater(
        store.recover(_guest),
        throwsA(isA<PrivateFileException>()),
      );
      expect(bootstrap.value, debt);
      expect(await original.readAsBytes(), _original);
    },
  );

  test(
    'foreign bootstrap replacement survives failed planning reconciliation',
    () async {
      final expected = await capture();
      final database = db as _PublicationDb;
      database.losePlanningAck = true;
      database.afterPlanningCommit = () async {
        final data = jsonDecode(bootstrap.value!) as Map<String, dynamic>;
        data['owner'] = 'synthetic_foreign';
        bootstrap.value = jsonEncode(data);
      };
      await expectLater(
        store.preparePublication(
          binding(),
          Stream.value(_content),
          expectation: expected,
        ),
        throwsA(isA<PrivateFileException>()),
      );
      expect(
        (jsonDecode(bootstrap.value!) as Map)['owner'],
        'synthetic_foreign',
      );
      expect(
        await count(
          "SELECT COUNT(*) n FROM private_file_operations WHERE phase='planned'",
        ),
        1,
      );
      expect(await original.readAsBytes(), _original);
    },
  );

  test(
    'prepared candidate stays unpublished until actual typed feature/ref transaction',
    () async {
      await legacyReference();
      final expected = await capture();
      final prepared = await store.preparePublication(
        binding(),
        Stream.value(_content),
        expectation: expected,
      );
      expect(bootstrap.value, isNotNull);
      expect(
        await count(
          "SELECT COUNT(*) n FROM private_file_objects WHERE state='live'",
        ),
        0,
      );
      expect(
        await count(
          "SELECT COUNT(*) n FROM project_files WHERE file_path LIKE 'private-file:%'",
        ),
        0,
      );
      expect(
        await count(
          "SELECT COUNT(*) n FROM private_file_operations WHERE kind='preparedPublication' AND phase='verified'",
        ),
        1,
      );
      expect(
        prepared.proof.logicalSha256,
        crypto.sha256.convert(_content).toString(),
      );
      expect(await original.readAsBytes(), _original);
      final receipt = await prepared.publish(
        featureVersion: 1,
        revision: 1,
        deleted: false,
      );
      expect(receipt.locator, 'private-file:v1:project_1_head');
      expect(receipt.referenceVersion, 1);
      expect(receipt.featureVersion, 1);
      expect(receipt.revision, 1);
      expect(
        await count(
          "SELECT COUNT(*) n FROM project_files WHERE file_path='private-file:v1:project_1_head' AND local_revision=1 AND current_revision=1",
        ),
        1,
      );
      expect(await read(store), _content);
      expect(bootstrap.value, isNull);
      expect(await original.readAsBytes(), _original);
      await expectLater(
        prepared.publish(featureVersion: 2, revision: 2, deleted: false),
        throwsA(isA<PrivateFileException>()),
      );
    },
  );

  test(
    'new reference insertion joins actual feature CAS and live object in same transaction',
    () async {
      final prepared = await store.preparePublication(
        binding(),
        Stream.value(_content),
        expectation: await capture(),
      );
      expect(await count('SELECT COUNT(*) n FROM private_file_references'), 0);
      final receipt = await prepared.publish(
        featureVersion: 1,
        revision: 1,
        deleted: false,
      );
      expect(receipt.referenceVersion, 0);
      expect(
        await count(
          "SELECT COUNT(*) n FROM private_file_references WHERE reference_id='project_1_head' AND storage_kind='private' AND reference_version=0",
        ),
        1,
      );
      expect(await read(store), _content);
      expect(await original.readAsBytes(), _original);
    },
  );

  test('private replacement CAS preserves the original immutable object', () async {
    final first = await store.preparePublication(
      binding('first'),
      Stream.value(_content),
      expectation: await capture(),
    );
    await first.publish(featureVersion: 1, revision: 1, deleted: false);
    final oldCipher = File('${root.path}/guest.first.1.ucpf');
    final oldBytes = await oldCipher.readAsBytes();
    final second = await store.preparePublication(
      binding('second'),
      Stream.value(_content),
      expectation: await capture(),
    );
    // A prepared candidate cannot change the old alias. The immutable old
    // object remains live until the separately qualified retirement lane.
    expect(
      await count(
        "SELECT COUNT(*) n FROM private_file_references WHERE object_id='first' AND reference_version=0",
      ),
      1,
    );
    final receipt = await second.publish(
      featureVersion: 2,
      revision: 2,
      deleted: false,
    );
    expect(receipt.referenceVersion, 1);
    expect(
      await count(
        "SELECT COUNT(*) n FROM private_file_references WHERE object_id='second' AND reference_version=1",
      ),
      1,
    );
    expect(
      await count(
        "SELECT COUNT(*) n FROM project_files WHERE local_revision=2 AND current_revision=2",
      ),
      1,
    );
    expect(
      await count(
        "SELECT COUNT(*) n FROM private_file_objects WHERE object_id='first' AND state='live'",
      ),
      1,
    );
    expect(await oldCipher.readAsBytes(), oldBytes);
    expect(await read(store), _content);
    expect(await original.readAsBytes(), _original);
    expect(bootstrap.value, isNull);
  });

  test(
    'changed original immutable object proof refuses replacement without overwriting it',
    () async {
      final first = await store.preparePublication(
        binding('first'),
        Stream.value(_content),
        expectation: await capture(),
      );
      await first.publish(featureVersion: 1, revision: 1, deleted: false);
      final second = await store.preparePublication(
        binding('second'),
        Stream.value(_content),
        expectation: await capture(),
      );
      final changedDigest = '3' * 64;
      // Simulate a competing coherent row publication. The exact old object
      // digest must participate in CAS, even if locator/ref/version stayed equal.
      await db.customStatement(
        "UPDATE private_file_objects SET logical_sha256=? WHERE object_id='first'",
        [changedDigest],
      );
      await db.customStatement(
        'UPDATE project_files SET content_hash=? WHERE id=1',
        [changedDigest],
      );
      await expectLater(
        second.publish(featureVersion: 2, revision: 2, deleted: false),
        throwsA(isA<PrivateFileException>()),
      );
      expect(
        await count(
          "SELECT COUNT(*) n FROM private_file_references WHERE object_id='first' AND reference_version=0",
        ),
        1,
      );
      expect(
        await count(
          "SELECT COUNT(*) n FROM project_files WHERE local_revision=1 AND current_revision=1",
        ),
        1,
      );
      expect(
        (await db
                .customSelect(
                  'SELECT content_hash FROM project_files WHERE id=1',
                )
                .getSingle())
            .read<String>('content_hash'),
        changedDigest,
      );
      expect(await File('${root.path}/guest.first.1.ucpf').exists(), isTrue);
      expect(await File('${root.path}/guest.second.1.ucpf').exists(), isFalse);
      expect(bootstrap.value, isNull);
    },
  );

  test(
    'same-identity foreign manifest cannot reuse an opaque captured expectation',
    () async {
      final expected = await capture();
      final other = ManifestPrivateFileStore(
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
        other.preparePublication(
          binding(),
          Stream.value(_content),
          expectation: expected,
        ),
        throwsA(isA<PrivateFileException>()),
      );
      expect(await count('SELECT COUNT(*) n FROM private_file_operations'), 0);
      expect(await count('SELECT COUNT(*) n FROM private_file_objects'), 0);
      expect(await original.readAsBytes(), _original);
      expect(bootstrap.value, isNull);
    },
  );

  test(
    'real reference SQL refusal rolls feature and object back then retires candidate',
    () async {
      final prepared = await store.preparePublication(
        binding(),
        Stream.value(_content),
        expectation: await capture(),
      );
      await db.customStatement(
        "CREATE TEMP TRIGGER synthetic_reference_refusal BEFORE INSERT ON private_file_references "
        "BEGIN SELECT RAISE(ABORT,'synthetic fixture refusal'); END",
      );
      await expectLater(
        prepared.publish(featureVersion: 1, revision: 1, deleted: false),
        throwsA(anything),
      );
      expect(
        await count(
          "SELECT COUNT(*) n FROM project_files WHERE local_revision=0 AND file_path NOT LIKE 'private-file:%'",
        ),
        1,
      );
      expect(
        await count(
          "SELECT COUNT(*) n FROM private_file_objects WHERE state='live'",
        ),
        0,
      );
      expect(
        await count(
          "SELECT COUNT(*) n FROM private_file_operations WHERE phase='aborted'",
        ),
        1,
      );
      expect(
        await File('${root.path}/guest.candidate.1.ucpf').exists(),
        isFalse,
      );
      expect(bootstrap.value, isNull);
      expect(await original.readAsBytes(), _original);
    },
  );

  test(
    'competing feature version survives stale prepared CAS and proven candidate cleanup',
    () async {
      await legacyReference();
      final prepared = await store.preparePublication(
        binding(),
        Stream.value(_content),
        expectation: await capture(),
      );
      await db.customStatement(
        'UPDATE project_files SET local_revision=9 WHERE id=1',
      );
      await expectLater(
        prepared.publish(featureVersion: 1, revision: 1, deleted: false),
        throwsA(isA<PrivateFileException>()),
      );
      expect(
        await count(
          'SELECT COUNT(*) n FROM project_files WHERE local_revision=9',
        ),
        1,
      );
      expect(
        await count(
          "SELECT COUNT(*) n FROM private_file_references WHERE storage_kind='legacy' AND reference_version=0",
        ),
        1,
      );
      expect(
        await File('${root.path}/guest.candidate.1.ucpf').exists(),
        isFalse,
      );
      expect(bootstrap.value, isNull);
      expect(await original.readAsBytes(), _original);
    },
  );

  test(
    'abandonment joins authentication then cleans only unpublished ciphertext',
    () async {
      final prepared = await store.preparePublication(
        binding(),
        Stream.value(_content),
        expectation: await capture(),
      );
      await prepared.close();
      await prepared.close();
      expect(
        await File('${root.path}/guest.candidate.1.ucpf').exists(),
        isFalse,
      );
      expect(
        await count(
          "SELECT COUNT(*) n FROM private_file_operations WHERE phase='aborted'",
        ),
        1,
      );
      expect(await original.readAsBytes(), _original);
      expect(bootstrap.value, isNull);
    },
  );

  test(
    'candidate corruption refuses feature publication and preserves original',
    () async {
      final prepared = await store.preparePublication(
        binding(),
        Stream.value(_content),
        expectation: await capture(),
      );
      final file = File('${root.path}/guest.candidate.1.ucpf');
      final bytes = await file.readAsBytes();
      bytes[bytes.length - 1] ^= 1;
      await file.writeAsBytes(bytes, flush: true);
      await expectLater(
        prepared.publish(featureVersion: 1, revision: 1, deleted: false),
        throwsA(isA<PrivateFileException>()),
      );
      expect(
        await count(
          "SELECT COUNT(*) n FROM project_files WHERE file_path LIKE 'private-file:%'",
        ),
        0,
      );
      expect(await original.readAsBytes(), _original);
      expect(bootstrap.value, isNull);
      expect(await file.exists(), isFalse);
    },
  );

  test(
    'held actual native close prevents prepared receipt and any feature switch',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final held = engine(
        native: PrivateFileNativeIo(
          open: (file, mode) async => mode == FileMode.writeOnly
              ? _HeldClose(await file.open(mode: mode), entered, release)
              : PrivateFileNativeCalls(await file.open(mode: mode)),
        ),
      );
      var returned = false;
      final work = held
          .preparePublication(
            binding(),
            Stream.value(_content),
            expectation: await capture(),
          )
          .then((value) {
            returned = true;
            return value;
          });
      try {
        await entered.future;
        await Future<void>.delayed(Duration.zero);
        expect(returned, isFalse);
        expect(
          await count(
            "SELECT COUNT(*) n FROM project_files WHERE file_path LIKE 'private-file:%'",
          ),
          0,
        );
        expect(
          await count(
            "SELECT COUNT(*) n FROM private_file_leases WHERE state='active'",
          ),
          1,
        );
      } finally {
        release.complete();
      }
      final prepared = await work;
      await prepared.close();
      expect(bootstrap.value, isNull);
      expect(await original.readAsBytes(), _original);
    },
  );

  test(
    'held key close then A-to-B-to-A cannot publish through retained old generation',
    () async {
      final entered = Completer<void>();
      final key = Completer<String?>();
      final expected = await capture();
      var physicalAppends = 0;
      final held = engine(
        readKey: (_) {
          if (!entered.isCompleted) {
            entered.complete();
          }
          return key.future;
        },
        native: PrivateFileNativeIo(
          open: (file, mode) async => PrivateFileNativeCalls(
            await file.open(mode: mode),
            appendCiphertext: (handle, bytes) async {
              physicalAppends++;
              await handle.writeFrom(bytes);
            },
          ),
        ),
      );
      final work = held.preparePublication(
        binding(),
        Stream.value(_content),
        expectation: expected,
      );
      final observed = work.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      Future<void>? closing;
      var closed = false;
      try {
        await entered.future;
        closing = admission.closeAndWait().then((_) {
          closed = true;
        });
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        expect(
          await count(
            "SELECT COUNT(*) n FROM project_files WHERE file_path LIKE 'private-file:%'",
          ),
          0,
        );
      } finally {
        key.complete(_key);
      }
      expect(await observed, isNot(isA<PrivateFilePreparedPublication>()));
      await closing;
      expect(closed, isTrue);
      expect(physicalAppends, 0);
      admission.open(LocalDataIdentity.authenticated('synthetic-foreign'));
      await admission.closeAndWait();
      admission.open(_guest);
      await acquire();
      await expectLater(
        store.preparePublication(
          binding('fresh'),
          Stream.value(_content),
          expectation: expected,
        ),
        throwsA(isA<PrivateFileException>()),
      );
      expect(
        await count(
          "SELECT COUNT(*) n FROM private_file_objects WHERE state='live'",
        ),
        0,
      );
      expect(await original.readAsBytes(), _original);
      expect(bootstrap.value, isNull);
    },
  );

  test(
    'postcommit simulated crash retains live bytes and exact restart finishes debt',
    () async {
      final crashing = engine(
        step: (step) {
          if (step == PrivateFileWriteStep.afterManifestCommit) {
            throw const PrivateFileSimulatedCrash();
          }
        },
      );
      final prepared = await crashing.preparePublication(
        binding(),
        Stream.value(_content),
        expectation: await capture(),
      );
      await expectLater(
        prepared.publish(featureVersion: 1, revision: 1, deleted: false),
        throwsA(isA<PrivateFileSimulatedCrash>()),
      );
      expect(bootstrap.value, isNotNull);
      expect(
        await count(
          "SELECT COUNT(*) n FROM private_file_operations WHERE phase='committed'",
        ),
        1,
      );
      expect(
        await File('${root.path}/guest.candidate.1.ucpf').exists(),
        isTrue,
      );
      final closedProducerNonce =
          (await db
                  .customSelect(
                    "SELECT process_nonce FROM private_file_leases WHERE kind='producer' AND state='closed'",
                  )
                  .getSingle())
              .read<String>('process_nonce');
      await restart();
      expect(owner.processNonce, isNot(closedProducerNonce));
      await store.recover(_guest);
      expect(
        (await db
                .customSelect(
                  "SELECT process_nonce FROM private_file_leases WHERE kind='producer' AND state='closed'",
                )
                .getSingle())
            .read<String>('process_nonce'),
        closedProducerNonce,
      );
      expect(bootstrap.value, isNull);
      expect(await read(store), _content);
      expect(await original.readAsBytes(), _original);
    },
  );

  test(
    'failure after actual commit preserves published bytes and joins the exact receipt cleanup',
    () async {
      final failing = engine(
        step: (step) {
          if (step == PrivateFileWriteStep.afterManifestCommit) {
            throw StateError(
              'synthetic lost acknowledgement after actual SQL commit',
            );
          }
        },
      );
      final prepared = await failing.preparePublication(
        binding(),
        Stream.value(_content),
        expectation: await capture(),
      );
      await expectLater(
        prepared.publish(featureVersion: 1, revision: 1, deleted: false),
        throwsA(isA<StateError>()),
      );
      expect(
        await count(
          "SELECT COUNT(*) n FROM private_file_operations WHERE phase='done'",
        ),
        1,
      );
      expect(
        await count(
          "SELECT COUNT(*) n FROM project_files WHERE file_path='private-file:v1:project_1_head' AND local_revision=1",
        ),
        1,
      );
      expect(
        await File('${root.path}/guest.candidate.1.ucpf').exists(),
        isTrue,
      );
      expect(await read(store), _content);
      expect(bootstrap.value, isNull);
      expect(await original.readAsBytes(), _original);
    },
  );

  test(
    'verified precommit simulated crash never auto-publishes on restart',
    () async {
      final crashing = engine(
        step: (step) {
          if (step == PrivateFileWriteStep.afterRename) {
            throw const PrivateFileSimulatedCrash();
          }
        },
      );
      await expectLater(
        crashing.preparePublication(
          binding(),
          Stream.value(_content),
          expectation: await capture(),
        ),
        throwsA(isA<PrivateFileSimulatedCrash>()),
      );
      expect(bootstrap.value, isNotNull);
      final closedProducerNonce =
          (await db
                  .customSelect(
                    "SELECT process_nonce FROM private_file_leases WHERE kind='producer' AND state='closed'",
                  )
                  .getSingle())
              .read<String>('process_nonce');
      await restart();
      expect(owner.processNonce, isNot(closedProducerNonce));
      await store.recover(_guest);
      expect(
        (await db
                .customSelect(
                  "SELECT process_nonce FROM private_file_leases WHERE kind='producer' AND state='closed'",
                )
                .getSingle())
            .read<String>('process_nonce'),
        closedProducerNonce,
      );
      expect(
        await count(
          "SELECT COUNT(*) n FROM project_files WHERE file_path LIKE 'private-file:%'",
        ),
        0,
      );
      expect(
        await File('${root.path}/guest.candidate.1.ucpf').exists(),
        isFalse,
      );
      expect(bootstrap.value, isNull);
      expect(await original.readAsBytes(), _original);
    },
  );

  test(
    'malformed prepared journal refuses recovery and retains exact bytes/bootstrap',
    () async {
      final crashing = engine(
        step: (step) {
          if (step == PrivateFileWriteStep.afterRename) {
            throw const PrivateFileSimulatedCrash();
          }
        },
      );
      await expectLater(
        crashing.preparePublication(
          binding(),
          Stream.value(_content),
          expectation: await capture(),
        ),
        throwsA(isA<PrivateFileSimulatedCrash>()),
      );
      final before = bootstrap.value;
      final file = File('${root.path}/guest.candidate.1.ucpf');
      final bytes = await file.readAsBytes();
      await db.customStatement(
        "UPDATE private_file_operations SET expected_references_json='{\"version\":2}'",
      );
      await restart();
      await expectLater(
        store.recover(_guest),
        throwsA(isA<PrivateFileException>()),
      );
      expect(bootstrap.value, before);
      expect(await file.readAsBytes(), bytes);
      expect(await original.readAsBytes(), _original);
    },
  );

  test(
    'changed immutable target metadata refuses recovery unlink and retains bytes',
    () async {
      final crashing = engine(
        step: (step) {
          if (step == PrivateFileWriteStep.afterRename) {
            throw const PrivateFileSimulatedCrash();
          }
        },
      );
      await expectLater(
        crashing.preparePublication(
          binding(),
          Stream.value(_content),
          expectation: await capture(),
        ),
        throwsA(isA<PrivateFileSimulatedCrash>()),
      );
      final before = bootstrap.value;
      final file = File('${root.path}/guest.candidate.1.ucpf');
      final bytes = await file.readAsBytes();
      await db.customStatement(
        "UPDATE private_file_objects SET logical_length=logical_length+1 WHERE object_id='candidate'",
      );
      await restart();
      await expectLater(
        store.recover(_guest),
        throwsA(isA<PrivateFileException>()),
      );
      expect(bootstrap.value, before);
      expect(await file.readAsBytes(), bytes);
      expect(await original.readAsBytes(), _original);
      expect(
        await count(
          "SELECT COUNT(*) n FROM project_files WHERE file_path LIKE 'private-file:%'",
        ),
        0,
      );
    },
  );

  test(
    'lost prepared SQL journal refuses v3 orphan cleanup and retains ciphertext/bootstrap',
    () async {
      final crashing = engine(
        step: (step) {
          if (step == PrivateFileWriteStep.afterRename) {
            throw const PrivateFileSimulatedCrash();
          }
        },
      );
      await expectLater(
        crashing.preparePublication(
          binding(),
          Stream.value(_content),
          expectation: await capture(),
        ),
        throwsA(isA<PrivateFileSimulatedCrash>()),
      );
      final before = bootstrap.value;
      expect((jsonDecode(before!) as Map)['version'], 3);
      final file = File('${root.path}/guest.candidate.1.ucpf');
      final bytes = await file.readAsBytes();
      await db.customStatement('DELETE FROM private_file_leases');
      await db.customStatement('DELETE FROM private_file_operations');
      await restart();
      await expectLater(
        store.recover(_guest),
        throwsA(isA<PrivateFileException>()),
      );
      expect(bootstrap.value, before);
      expect(await file.readAsBytes(), bytes);
      expect(await original.readAsBytes(), _original);
      expect(
        await count(
          "SELECT COUNT(*) n FROM project_files WHERE file_path LIKE 'private-file:%'",
        ),
        0,
      );
    },
  );

  test(
    'foreign prepared SQL cannot borrow the guest bootstrap or authorize cleanup',
    () async {
      final crashing = engine(
        step: (step) {
          if (step == PrivateFileWriteStep.afterRename) {
            throw const PrivateFileSimulatedCrash();
          }
        },
      );
      await expectLater(
        crashing.preparePublication(
          binding(),
          Stream.value(_content),
          expectation: await capture(),
        ),
        throwsA(isA<PrivateFileSimulatedCrash>()),
      );
      final before = bootstrap.value;
      final file = File('${root.path}/guest.candidate.1.ucpf');
      final bytes = await file.readAsBytes();
      final foreign = '4' * 64;
      expect(
        await count(
          "SELECT COUNT(*) n FROM private_file_leases WHERE state!='closed'",
        ),
        0,
      );
      await db.customStatement(
        'INSERT INTO private_file_objects(owner_namespace,object_id,revision,logical_length) '
        "SELECT ?,object_id,revision,logical_length FROM private_file_objects WHERE owner_namespace='guest'",
        [foreign],
      );
      await db.customStatement('DELETE FROM private_file_leases');
      await db.customStatement(
        "UPDATE private_file_operations SET owner_namespace=? WHERE owner_namespace='guest'",
        [foreign],
      );
      await restart();
      await expectLater(
        store.recover(_guest),
        throwsA(isA<PrivateFileException>()),
      );
      expect(bootstrap.value, before);
      expect(await file.readAsBytes(), bytes);
      expect(
        await count(
          "SELECT COUNT(*) n FROM private_file_operations WHERE owner_namespace!='guest' AND phase='planned'",
        ),
        1,
      );
      expect(await original.readAsBytes(), _original);
    },
  );

  for (final bootstrapFault in ['future', 'foreign', 'malformed']) {
    test(
      'prepared $bootstrapFault bootstrap refuses without altering ciphertext or journal',
      () async {
        final crashing = engine(
          step: (step) {
            if (step == PrivateFileWriteStep.afterRename) {
              throw const PrivateFileSimulatedCrash();
            }
          },
        );
        await expectLater(
          crashing.preparePublication(
            binding(),
            Stream.value(_content),
            expectation: await capture(),
          ),
          throwsA(isA<PrivateFileSimulatedCrash>()),
        );
        final parsed = Map<String, Object?>.from(
          jsonDecode(bootstrap.value!) as Map,
        );
        if (bootstrapFault == 'future') {
          parsed['version'] = 4;
        } else if (bootstrapFault == 'foreign') {
          parsed['owner'] = 'account_synthetic_foreign';
        } else {
          parsed['operation'] = '${parsed['operation']}\n';
        }
        bootstrap.value = jsonEncode(parsed);
        final before = bootstrap.value;
        final file = File('${root.path}/guest.candidate.1.ucpf');
        final bytes = await file.readAsBytes();
        await restart();
        await expectLater(
          store.recover(_guest),
          throwsA(isA<PrivateFileException>()),
        );
        expect(bootstrap.value, before);
        expect(await file.readAsBytes(), bytes);
        expect(
          await count(
            "SELECT COUNT(*) n FROM private_file_operations WHERE phase='planned'",
          ),
          1,
        );
        expect(await original.readAsBytes(), _original);
      },
    );
  }

  test('missing key cannot publish or replace existing original bytes', () async {
    final missing = engine(readKey: (_) async => null);
    await expectLater(
      missing.preparePublication(
        binding(),
        Stream.value(_content),
        expectation: await capture(),
      ),
      throwsA(
        isA<PrivateFileException>().having(
          (error) => error.errorCode,
          'missing key category',
          AppErrorCode.privateFileKeyUnavailable,
        ),
      ),
    );
    expect(
      await count(
        "SELECT COUNT(*) n FROM project_files WHERE file_path LIKE 'private-file:%'",
      ),
      0,
    );
    expect(await File('${root.path}/guest.candidate.1.ucpf').exists(), isFalse);
    expect(await original.readAsBytes(), _original);
    expect(bootstrap.value, isNull);
  });

  test(
    'malformed or missing locator refuses before native file open',
    () async {
      var opened = 0;
      final observed = engine(
        native: PrivateFileNativeIo(
          open: (file, mode) async {
            opened++;
            return PrivateFileNativeCalls(await file.open(mode: mode));
          },
        ),
      );
      for (final locator in [
        'private-file:v2:project_1_head',
        ' PRIVATE-FILE:v1:project_1_head',
        'private-file:v1:missing',
      ]) {
        await expectLater(
          observed.readLocatorVerified(locator),
          throwsA(isA<PrivateFileException>()),
        );
      }
      expect(opened, 0);
      expect(bootstrap.value, isNull);
    },
  );

  test('deleted actual feature refuses fresh locator read admission', () async {
    final prepared = await store.preparePublication(
      binding(),
      Stream.value(_content),
      expectation: await capture(),
    );
    await prepared.publish(featureVersion: 1, revision: 1, deleted: false);
    await db.customStatement(
      'UPDATE project_files SET is_deleted=1 WHERE id=1',
    );
    await expectLater(
      store.readLocatorVerified('private-file:v1:project_1_head'),
      throwsA(isA<PrivateFileException>()),
    );
    expect(bootstrap.value, isNull);
    expect(
      await count(
        "SELECT COUNT(*) n FROM private_file_leases WHERE kind='consumer'",
      ),
      0,
    );
    expect(await File('${root.path}/guest.candidate.1.ucpf').exists(), isTrue);
  });

  test(
    'reference authority and wrong key both refuse before plaintext delivery',
    () async {
      final prepared = await store.preparePublication(
        binding(),
        Stream.value(_content),
        expectation: await capture(),
      );
      await prepared.publish(featureVersion: 1, revision: 1, deleted: false);
      final wrong = engine(
        readKey: (_) async =>
            '2222222222222222222222222222222222222222222222222222222222222222',
      );
      await expectLater(
        wrong.readLocatorVerified('private-file:v1:project_1_head'),
        throwsA(isA<PrivateFileException>()),
      );
      expect(await read(store), _content);
      await db.customStatement(
        "UPDATE private_file_references SET entity_id='01' WHERE reference_id='project_1_head'",
      );
      await expectLater(
        store.readLocatorVerified('private-file:v1:project_1_head'),
        throwsA(isA<PrivateFileException>()),
      );
      expect(bootstrap.value, isNull);
    },
  );

  test(
    'workspace-kind discriminator cannot adopt a replacement-only prepared journal',
    () async {
      final crashing = engine(
        step: (step) {
          if (step == PrivateFileWriteStep.afterRename) {
            throw const PrivateFileSimulatedCrash();
          }
        },
      );
      await expectLater(
        crashing.preparePublication(
          binding('kind_mismatch'),
          Stream.value(_content),
          expectation: await capture(),
        ),
        throwsA(isA<PrivateFileSimulatedCrash>()),
      );
      await db.customStatement(
        "UPDATE private_file_operations SET kind='preparedWorkspacePublication'",
      );
      await restart();
      await expectLater(
        store.recover(_guest),
        throwsA(isA<PrivateFileException>()),
      );
      expect(bootstrap.value, isNotNull);
      expect(
        await File('${root.path}/guest.kind_mismatch.1.ucpf').exists(),
        isTrue,
      );
      expect(await original.readAsBytes(), _original);
      expect(
        await count(
          "SELECT COUNT(*) n FROM project_files WHERE file_path LIKE 'private-file:%'",
        ),
        0,
      );
    },
  );
}
