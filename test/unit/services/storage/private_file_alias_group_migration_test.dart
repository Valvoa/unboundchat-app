// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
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

final class _Hooks implements LocalDataPartitionHooks {
  @override
  Future<void> cancelAgentRunsIfActive() async {}
  @override
  Future<void> cancelChatStreamingIfActive() async {}
  @override
  Future<void> closeDatabaseIfActive() async {}
  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async {}
  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async {}
  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity identity) async {}
  @override
  Future<void> quiesceBackupsIfActive() async {}
  @override
  Future<void> quiesceSyncIfActive() async {}
}

final class _HeldClose extends PrivateFileNativeCalls {
  _HeldClose(super.handle, this.entered, this.release);
  final Completer<void> entered;
  final Completer<void> release;
  @override
  Future<void> close() async {
    entered.complete();
    await release.future;
    await super.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const guest = LocalDataIdentity.guest();
  const key =
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  final hash = crypto.sha256.convert([1, 2, 3]).toString();
  late Directory root;
  late File source;
  late AppDatabase db;
  late SecureStorageService storage;
  late ProviderContainer container;
  late LocalDataPartitionController controller;
  late LocalDataWorkAdmissionBarrier admission;
  late LocalDataExportOperationBarrier exports;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('private-group-');
    source = File('${root.path}/original.bin');
    await source.writeAsBytes([1, 2, 3], flush: true);
    db = AppDatabase.forTesting(
      NativeDatabase(File('${root.path}/manifest.sqlite')),
    );
    storage = SecureStorageService();
    container = ProviderContainer(
      overrides: [localDataPartitionHooksProvider.overrideWithValue(_Hooks())],
    );
    controller = container.read(localDataPartitionControllerProvider.notifier);
    admission = container.read(localDataWorkAdmissionBarrierProvider);
    exports = container.read(localDataExportOperationBarrierProvider);
  });
  tearDown(() async {
    container.dispose();
    await db.close();
    await root.delete(recursive: true);
  });

  Future<int> count(String sql) async =>
      (await db.customSelect(sql).getSingle()).read<int>('n');
  Future<void> seed(int aliases) async {
    await db.transaction(() async {
      await db.customStatement(
        "INSERT INTO projects(id,name) VALUES(999,'Synthetic aliases')",
      );
      await db.customStatement(
        'WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL '
        'SELECT x+1 FROM n WHERE x<?) INSERT INTO project_files '
        '(id,project_id,file_path,file_name,kind,file_size,content_hash) '
        "SELECT x,999,?,printf('synthetic-%d',x),'document',3,? FROM n",
        [aliases, source.path, hash],
      );
      await db.customStatement(
        'INSERT INTO private_file_references '
        '(owner_namespace,reference_id,owner_kind,entity_id,slot,legacy_locator,source_fingerprint) '
        "SELECT 'guest',printf('alias_%05d',id),'projectHead',CAST(id AS TEXT),'bytes',file_path,? "
        'FROM project_files',
        [hash],
      );
    });
  }

  Future<LocalDataMaintenanceResult> owned(
    Future<void> Function(
      PrivateFileManifest,
      ManifestPrivateFileStore,
      PrivateFileOperationOwner,
    )
    work, {
    PrivateFileNativeIo? nativeIo,
    void Function(PrivateFileWriteStep)? onWriteStep,
  }) => controller.runQuiescentMaintenance(
    expectedIdentity: guest,
    isCurrent: () => true,
    mutate: () async {
      final owner = await PrivateFileOperationOwner.acquireClosedMaintenance(
        identity: guest,
        database: db,
        storage: storage,
        admission: admission,
        exports: exports,
        lockDirectory: root,
      );
      try {
        final manifest = PrivateFileManifest(
          database: db,
          bootstrap: storage,
          owner: owner,
        );
        final store = ManifestPrivateFileStore(
          root: root,
          manifest: manifest,
          envelope: PrivateFileEnvelope(
            keys: PrivateFileKeys(readRoot: (_) async => key),
          ),
          nativeIo: nativeIo,
          onWriteStep: onWriteStep,
        );
        await work(manifest, store, owner);
      } finally {
        await owner.close();
      }
    },
    finalize: () async {},
  );

  Future<void> begin(PrivateFileManifest manifest) => manifest.beginLegacyGroup(
    groupId: 'group',
    binding: PrivateFileBinding(
      owner: guest,
      objectId: 'object',
      revision: 1,
      logicalLength: 3,
    ),
    sourceLocator: source.path,
    logicalSha256: hash,
  );
  Future<int> capture(PrivateFileManifest manifest) async {
    String? cursor;
    var total = 0;
    while (true) {
      final page = await manifest.captureLegacyGroupPage(
        'group',
        afterReferenceId: cursor,
      );
      expect(page.captured, lessThanOrEqualTo(128));
      total += page.captured;
      cursor = page.cursor;
      if (page.complete) break;
    }
    return total;
  }

  test(
    '10000 actual aliases publish atomically with bounded capture and one bootstrap',
    () async {
      await seed(10000);
      final result = await owned((manifest, store, _) async {
        await begin(manifest);
        expect(await capture(manifest), 10000);
        expect(
          (await storage.readPrivateFileBootstrap())!.length,
          lessThan(128),
        );
        expect(
          await count(
            "SELECT COUNT(*) n FROM private_file_operations WHERE kind='migrationAlias'",
          ),
          10000,
        );
        await manifest.sealCapturedGroup('group');
        await store.prepareVerifiedGroupObject('group', source);
        expect(
          await count(
            "SELECT COUNT(*) n FROM project_files WHERE file_path LIKE 'private-file:v1:%'",
          ),
          0,
        );
        await store.publishAndRetireLegacyGroup('group');
        expect(
          await count(
            "SELECT COUNT(*) n FROM project_files p JOIN private_file_references r ON r.owner_namespace='guest' AND r.owner_kind='projectHead' AND r.entity_id=CAST(p.id AS TEXT) AND r.slot='bytes' WHERE p.file_path=('private-file:v1:' || r.reference_id)",
          ),
          10000,
        );
        expect(
          await count(
            "SELECT COUNT(*) n FROM private_file_references WHERE storage_kind='private' AND reference_version=1",
          ),
          10000,
        );
        expect(
          await count(
            "SELECT COUNT(*) n FROM private_file_operations WHERE phase='done'",
          ),
          10001,
        );
        expect(await storage.readPrivateFileBootstrap(), isNull);
        expect(await source.exists(), isFalse);
      });
      expect(result.success, isTrue);
    },
    // This real 10,000-row transactional fixture proves bounded capture and
    // atomic publication, not throughput. Its default 30s guard expires on VM.
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('ambiguous decimal journal entities cannot acquire an INTEGER row', () async {
    await seed(1);
    final result = await owned((manifest, store, _) async {
      await begin(manifest);
      await capture(manifest);
      final original =
          (await db
                  .customSelect(
                    "SELECT expected_references_json FROM private_file_operations WHERE kind='migrationAlias'",
                  )
                  .getSingle())
              .read<String>('expected_references_json');
      for (final entity in ['01', '+1', '1x', '-0', '9223372036854775808']) {
        final changed = jsonDecode(original) as Map<String, dynamic>;
        changed['entity'] = entity;
        await db.customStatement(
          "UPDATE private_file_operations SET expected_references_json=? WHERE kind='migrationAlias'",
          [jsonEncode(changed)],
        );
        await db.customStatement(
          'UPDATE private_file_references SET entity_id=?',
          [entity],
        );
        await expectLater(
          manifest.sealCapturedGroup('group'),
          throwsA(isA<PrivateFileException>()),
        );
        expect(await source.readAsBytes(), [1, 2, 3]);
        expect(
          await count(
            "SELECT COUNT(*) n FROM project_files WHERE file_path LIKE 'private-file:v1:%'",
          ),
          0,
        );
      }
      await db.customStatement(
        "UPDATE private_file_operations SET expected_references_json=? WHERE kind='migrationAlias'",
        [original],
      );
      await db.customStatement(
        "UPDATE private_file_references SET entity_id='1'",
      );
      await manifest.sealCapturedGroup('group');
      await store.prepareVerifiedGroupObject('group', source);
      await store.publishAndRetireLegacyGroup('group');
      expect(
        await count(
          "SELECT COUNT(*) n FROM project_files WHERE id=1 AND file_path='private-file:v1:alias_00001'",
        ),
        1,
      );
      expect(await source.exists(), isFalse);
    });
    expect(result.success, isTrue);
  });

  test('NULL thumbnail size and hash remain exact through feature CAS', () async {
    await db.customStatement(
      "INSERT INTO conversations(id,title) VALUES(1,'Synthetic thumbnail')",
    );
    await db.customStatement(
      "INSERT INTO messages(id,conversation_id,content,role,status) VALUES(1,1,'','user','completed')",
    );
    await db.customStatement(
      "INSERT INTO attachments(id,message_id,file_path,file_name,type,file_size,thumbnail_path) VALUES(1,1,'','synthetic','image',3,?)",
      [source.path],
    );
    final result = await owned((manifest, store, _) async {
      await manifest.registerLegacyReference(
        referenceId: 'thumbnail_1',
        kind: 'attachmentThumbnail',
        entityId: '1',
        slot: 'bytes',
        locator: source.path,
        fingerprint: hash,
      );
      await begin(manifest);
      expect(await capture(manifest), 1);
      await manifest.sealCapturedGroup('group');
      await store.prepareVerifiedGroupObject('group', source);
      await store.publishAndRetireLegacyGroup('group');
      expect(
        await count(
          "SELECT COUNT(*) n FROM attachments WHERE id=1 AND thumbnail_path='private-file:v1:thumbnail_1' AND file_path='' AND file_size=3",
        ),
        1,
      );
      expect(await source.exists(), isFalse);
      expect(await storage.readPrivateFileBootstrap(), isNull);
    });
    expect(result.success, isTrue);
  });

  test(
    'unresolved canonical-looking feature retains original and cleanup debt',
    () async {
      await seed(1);
      await db.customStatement(
        "INSERT INTO project_files(id,project_id,file_path,file_name,kind,file_size) VALUES(2,999,'private-file:v1:forged','unresolved','document',3)",
      );
      final result = await owned((manifest, store, _) async {
        await begin(manifest);
        await capture(manifest);
        await manifest.sealCapturedGroup('group');
        await store.prepareVerifiedGroupObject('group', source);
        await expectLater(
          store.publishAndRetireLegacyGroup('group'),
          throwsA(isA<PrivateFileException>()),
        );
        expect(await source.readAsBytes(), [1, 2, 3]);
        expect(await storage.readPrivateFileBootstrap(), isNotNull);
        expect(
          await count(
            "SELECT COUNT(*) n FROM private_file_operations WHERE phase='deletePending'",
          ),
          2,
        );
        expect(
          await count(
            "SELECT COUNT(*) n FROM project_files WHERE id=1 AND file_path='private-file:v1:alias_00001'",
          ),
          1,
        );
      });
      expect(result.success, isTrue);
    },
  );

  test(
    'changed actual feature after verification rolls all aliases back',
    () async {
      await seed(3);
      final result = await owned((manifest, store, _) async {
        await begin(manifest);
        await capture(manifest);
        await manifest.sealCapturedGroup('group');
        await store.prepareVerifiedGroupObject('group', source);
        await db.customStatement(
          'UPDATE project_files SET file_size=4 WHERE id=2',
        );
        await expectLater(
          store.publishAndRetireLegacyGroup('group'),
          throwsA(isA<PrivateFileException>()),
        );
        expect(
          await count(
            "SELECT COUNT(*) n FROM private_file_references WHERE storage_kind='legacy'",
          ),
          3,
        );
        expect(
          await count(
            "SELECT COUNT(*) n FROM project_files WHERE file_path LIKE 'private-file:v1:%'",
          ),
          0,
        );
        expect(await source.readAsBytes(), [1, 2, 3]);
        expect(await storage.readPrivateFileBootstrap(), isNotNull);
      });
      expect(result.success, isTrue);
    },
  );

  test(
    'earlier-key added alias cannot hide behind a completed cursor',
    () async {
      await seed(130);
      final result = await owned((manifest, _, owner) async {
        await begin(manifest);
        final page = await manifest.captureLegacyGroupPage('group');
        expect(page.captured, 128);
        await db.customStatement(
          'INSERT INTO project_files '
          '(id,project_id,file_path,file_name,kind,file_size,content_hash) '
          "VALUES(131,999,?,'synthetic-extra','document',3,?)",
          [source.path, hash],
        );
        await manifest.registerLegacyReference(
          referenceId: 'alias_00000',
          kind: 'projectHead',
          entityId: '131',
          slot: 'bytes',
          locator: source.path,
          fingerprint: hash,
        );
        final last = await manifest.captureLegacyGroupPage(
          'group',
          afterReferenceId: page.cursor,
        );
        expect(last.captured, 2);
        await expectLater(
          manifest.sealCapturedGroup('group'),
          throwsA(isA<PrivateFileException>()),
        );
        expect(await source.exists(), isTrue);
        owner.requireClosedMaintenance();
      });
      expect(result.success, isTrue);
    },
  );

  test(
    'unregistered actual feature sharing original prevents sealing',
    () async {
      await seed(2);
      await db.customStatement(
        "DELETE FROM private_file_references WHERE reference_id='alias_00002'",
      );
      final result = await owned((manifest, _, _) async {
        await begin(manifest);
        expect(await capture(manifest), 1);
        await expectLater(
          manifest.sealCapturedGroup('group'),
          throwsA(isA<PrivateFileException>()),
        );
        expect(await source.exists(), isTrue);
      });
      expect(result.success, isTrue);
    },
  );

  test(
    'unrelated legacy locator retains source and committed journal debt',
    () async {
      await seed(1);
      await db.customStatement(
        "INSERT INTO project_files(id,project_id,file_path,file_name,kind,file_size) "
        "VALUES(2,999,'relative/unknown-alias.bin','unqualified','document',3)",
      );
      final result = await owned((manifest, store, _) async {
        await begin(manifest);
        await capture(manifest);
        await manifest.sealCapturedGroup('group');
        await store.prepareVerifiedGroupObject('group', source);
        await expectLater(
          store.publishAndRetireLegacyGroup('group'),
          throwsA(isA<PrivateFileException>()),
        );
        expect(
          await count(
            "SELECT COUNT(*) n FROM private_file_operations WHERE phase='deletePending'",
          ),
          2,
        );
        expect(await source.readAsBytes(), [1, 2, 3]);
        expect(await storage.readPrivateFileBootstrap(), isNotNull);
        expect(
          await count(
            "SELECT COUNT(*) n FROM project_files WHERE id=1 AND file_path LIKE 'private-file:v1:%'",
          ),
          1,
        );
      });
      expect(result.success, isTrue);
    },
  );

  test(
    'held original close prevents owner return and feature publication',
    () async {
      await seed(1);
      final entered = Completer<void>();
      final release = Completer<void>();
      final refused = Completer<void>();
      var finished = false;
      final work =
          owned(
            (manifest, store, _) async {
              await begin(manifest);
              await capture(manifest);
              await manifest.sealCapturedGroup('group');
              final preparation = store.prepareVerifiedGroupObject(
                'group',
                source,
              );
              await entered.future;
              await expectLater(
                manifest.commitExactFeatureAliases('group'),
                throwsA(isA<PrivateFileException>()),
              );
              refused.complete();
              await preparation;
            },
            nativeIo: PrivateFileNativeIo(
              open: (file, mode) async {
                final handle = await file.open(mode: mode);
                return file.path == source.path
                    ? _HeldClose(handle, entered, release)
                    : PrivateFileNativeCalls(handle);
              },
            ),
          ).then((value) {
            finished = true;
            return value;
          });
      await refused.future;
      await Future<void>.delayed(Duration.zero);
      expect(finished, isFalse);
      expect(
        await count(
          "SELECT COUNT(*) n FROM project_files WHERE file_path LIKE 'private-file:v1:%'",
        ),
        0,
      );
      expect(
        admission.isCurrentGeneration(guest, admission.graphGeneration),
        isFalse,
      );
      release.complete();
      expect((await work).success, isTrue);
      expect(await source.exists(), isTrue);
      expect(await storage.readPrivateFileBootstrap(), isNotNull);
    },
  );

  test(
    'restart after actual rename uses exact original group and publishes once',
    () async {
      await seed(3);
      final first = await owned(
        (manifest, store, _) async {
          await begin(manifest);
          await capture(manifest);
          await manifest.sealCapturedGroup('group');
          await expectLater(
            store.prepareVerifiedGroupObject('group', source),
            throwsA(isA<PrivateFileSimulatedCrash>()),
          );
        },
        onWriteStep: (step) {
          if (step == PrivateFileWriteStep.afterRename) {
            throw const PrivateFileSimulatedCrash();
          }
        },
      );
      expect(first.success, isTrue);
      await db.close();
      db = AppDatabase.forTesting(
        NativeDatabase(File('${root.path}/manifest.sqlite')),
      );
      final second = await owned((manifest, store, _) async {
        await store.recover(guest);
        expect(await source.exists(), isFalse);
        expect(await storage.readPrivateFileBootstrap(), isNull);
        expect(
          await count(
            "SELECT COUNT(*) n FROM private_file_references WHERE storage_kind='private'",
          ),
          3,
        );
        expect(await manifest.hasUnsettledPrivateWork(), isFalse);
      });
      expect(second.success, isTrue);
    },
  );

  test(
    'restart resumes exact bounded capture and rejects a stale cursor',
    () async {
      await seed(130);
      String? cursor;
      final first = await owned((manifest, _, _) async {
        await begin(manifest);
        final page = await manifest.captureLegacyGroupPage('group');
        cursor = page.cursor;
        expect(page.captured, 128);
      });
      expect(first.success, isTrue);
      await db.close();
      db = AppDatabase.forTesting(
        NativeDatabase(File('${root.path}/manifest.sqlite')),
      );
      final second = await owned((manifest, store, _) async {
        final roots = await manifest.recoverMigrationGroups();
        expect(roots.map((root) => root.operationId), ['group']);
        await expectLater(
          manifest.captureLegacyGroupPage('group'),
          throwsA(isA<PrivateFileException>()),
        );
        await expectLater(
          manifest.captureLegacyGroupPage(
            'group',
            afterReferenceId: cursor,
            limit: 129,
          ),
          throwsA(isA<PrivateFileException>()),
        );
        final page = await manifest.captureLegacyGroupPage(
          'group',
          afterReferenceId: cursor,
        );
        expect(page.captured, 2);
        expect(page.complete, isTrue);
        await manifest.sealCapturedGroup('group');
        await store.prepareVerifiedGroupObject('group', source);
        await store.publishAndRetireLegacyGroup('group');
        expect(
          await count(
            "SELECT COUNT(*) n FROM private_file_references WHERE storage_kind='private'",
          ),
          130,
        );
      });
      expect(second.success, isTrue);
    },
  );

  test('malformed bounded root document cannot authorize recovery', () async {
    await seed(1);
    final first = await owned((manifest, _, _) async {
      await begin(manifest);
      await capture(manifest);
      await db.customStatement(
        "UPDATE private_file_operations SET expected_references_json=? "
        "WHERE kind='migrationGroup'",
        ['{"version":1,"cursor":null,"count":1,"sealed":true,"unknown":0}'],
      );
    });
    expect(first.success, isTrue);
    final record = await storage.readPrivateFileBootstrap();
    final second = await owned((manifest, store, _) async {
      await expectLater(
        store.recover(guest),
        throwsA(isA<PrivateFileException>()),
      );
      expect(await storage.readPrivateFileBootstrap(), record);
      expect(await source.readAsBytes(), [1, 2, 3]);
      expect(
        await count(
          "SELECT COUNT(*) n FROM project_files WHERE file_path LIKE 'private-file:v1:%'",
        ),
        0,
      );
    });
    expect(second.success, isTrue);
  });

  test(
    'orphan alias is refused on restart without erasing bootstrap or source',
    () async {
      await seed(1);
      final first = await owned((manifest, _, _) async {
        await begin(manifest);
        await capture(manifest);
        await db.customStatement(
          "UPDATE private_file_operations SET operation_id='forged' WHERE kind='migrationAlias'",
        );
      });
      expect(first.success, isTrue);
      final record = await storage.readPrivateFileBootstrap();
      final second = await owned((manifest, store, _) async {
        await expectLater(
          store.recover(guest),
          throwsA(isA<PrivateFileException>()),
        );
        expect(await storage.readPrivateFileBootstrap(), record);
        expect(await source.readAsBytes(), [1, 2, 3]);
        expect(
          await count(
            "SELECT COUNT(*) n FROM private_file_references WHERE storage_kind='legacy'",
          ),
          1,
        );
      });
      expect(second.success, isTrue);
    },
  );
}
