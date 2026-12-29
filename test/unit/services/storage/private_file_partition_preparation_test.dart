// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/storage/private_file_store.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/storage/private_files/private_file_operations.dart';
import 'package:unboundchat/services/storage/private_files/private_file_partition_preparation.dart';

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const guest = LocalDataIdentity.guest();
  late Directory root;
  late AppDatabase db;
  late SecureStorageService storage;
  late ProviderContainer container;
  late LocalDataWorkAdmissionBarrier admission;
  late LocalDataExportOperationBarrier exports;
  late LocalDataPartitionController controller;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('private-preparation-');
    db = AppDatabase.forTesting(NativeDatabase.memory());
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

  Future<PrivateFileOperationOwner> acquire() =>
      PrivateFileOperationOwner.acquireClosedMaintenance(
        identity: guest,
        database: db,
        storage: storage,
        admission: admission,
        exports: exports,
        lockDirectory: root,
      );
  Future<LocalDataMaintenanceResult> maintenance(
    Future<void> Function() work,
  ) => controller.runQuiescentMaintenance(
    expectedIdentity: guest,
    isCurrent: () => true,
    mutate: work,
    finalize: () async {},
  );

  test(
    'open and merely closed barriers cannot mint a maintenance owner',
    () async {
      await expectLater(acquire(), throwsA(isA<PrivateFileException>()));
      await admission.closeAndWait();
      await expectLater(acquire(), throwsA(isA<PrivateFileException>()));
    },
  );

  test(
    'real closed controller recovers an empty graph without creating a key',
    () async {
      var keyReads = 0;
      PrivateFilePartitionReadiness? receipt;
      final result = await maintenance(() async {
        receipt = await preparePrivateFilePartition(
          database: db,
          storage: storage,
          identity: guest,
          admission: admission,
          exports: exports,
          canonicalPrivateRoot: root,
          readRootKey: (_) async {
            keyReads++;
            return null;
          },
        );
        expect(
          admission.isCurrentGeneration(guest, admission.graphGeneration),
          isFalse,
        );
        await exports.waitForIdle();
      });
      expect(result.success, isTrue);
      expect(keyReads, 1);
      expect(receipt!.identity, guest);
      expect(await storage.readPrivateFileBootstrap(), isNull);
      expect(
        admission.isCurrentGeneration(guest, admission.graphGeneration),
        isTrue,
      );
    },
  );

  test(
    'held existing-key read retains lock and drain until actual settlement',
    () async {
      final entered = Completer<void>();
      final key = Completer<String?>();
      var finished = false;
      final work =
          maintenance(() async {
            await preparePrivateFilePartition(
              database: db,
              storage: storage,
              identity: guest,
              admission: admission,
              exports: exports,
              canonicalPrivateRoot: root,
              readRootKey: (_) {
                entered.complete();
                return key.future;
              },
            );
          }).then((result) {
            finished = true;
            return result;
          });
      await entered.future;
      var drained = false;
      final drain = exports.waitForIdle().then((_) {
        drained = true;
      });
      await Future<void>.delayed(Duration.zero);
      expect(finished, isFalse);
      expect(drained, isFalse);
      expect(
        admission.isCurrentGeneration(guest, admission.graphGeneration),
        isFalse,
      );
      key.complete(null);
      expect((await work).success, isTrue);
      await drain;
      expect(drained, isTrue);
    },
  );

  test(
    'foreign reopen during actual held key read is not closed authority',
    () async {
      final entered = Completer<void>();
      final key = Completer<String?>();
      final work = maintenance(() async {
        await preparePrivateFilePartition(
          database: db,
          storage: storage,
          identity: guest,
          admission: admission,
          exports: exports,
          canonicalPrivateRoot: root,
          readRootKey: (_) {
            entered.complete();
            return key.future;
          },
        );
      });
      await entered.future;
      final generation = admission.graphGeneration;
      expect(admission.isClosedGeneration(generation), isTrue);
      admission.open(LocalDataIdentity.authenticated('synthetic-reopen'));
      expect(admission.graphGeneration, generation);
      expect(admission.isCurrentGeneration(guest, generation), isFalse);
      expect(admission.isClosedGeneration(generation), isFalse);
      key.complete(null);
      final result = await work;
      expect(result.success, isFalse);
      expect(result.errorCode, AppErrorCode.privateFileOwnerUnavailable);
      await exports.waitForIdle();
      expect(await storage.readPrivateFileBootstrap(), isNull);
    },
  );

  test(
    'pending or failed close cannot report debt-free closed generation',
    () async {
      final pending = LocalDataWorkAdmissionBarrier(guest);
      final gate = Completer<void>();
      pending.addCloseHook(() => gate.future);
      final close = pending.closeAndWait();
      final generation = pending.graphGeneration;
      expect(pending.isClosedGeneration(generation), isFalse);
      gate.complete();
      await close;
      expect(pending.isClosedGeneration(generation), isTrue);
      expect(pending.isClosedGeneration(generation - 1), isFalse);
      final failed = LocalDataWorkAdmissionBarrier(guest);
      failed.addCloseHook(() async {
        throw StateError('synthetic close debt');
      });
      await expectLater(
        failed.closeAndWait(),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
      expect(failed.isClosedGeneration(failed.graphGeneration), isFalse);
    },
  );

  test('missing key retains unknown bootstrap and blocks admission', () async {
    const record = '{"version":255,"owner":"guest","operation":"unknown"}';
    await storage.writePrivateFileBootstrap(record);
    final result = await maintenance(() async {
      await preparePrivateFilePartition(
        database: db,
        storage: storage,
        identity: guest,
        admission: admission,
        exports: exports,
        canonicalPrivateRoot: root,
        readRootKey: (_) async => null,
      );
    });
    expect(result.success, isFalse);
    expect(result.errorCode, AppErrorCode.privateFileKeyUnavailable);
    expect(await storage.readPrivateFileBootstrap(), record);
    expect(
      admission.isCurrentGeneration(guest, admission.graphGeneration),
      isFalse,
    );
    await exports.waitForIdle();
  });

  test(
    'future object format is refused without bootstrap or byte cleanup',
    () async {
      await db.customStatement(
        'INSERT INTO private_file_objects '
        '(owner_namespace,object_id,revision,logical_length,format_version) '
        "VALUES('guest','future',1,0,2)",
      );
      final original = File('${root.path}/future-original.bin');
      await original.writeAsBytes([9, 8, 7], flush: true);
      final result = await maintenance(() async {
        await preparePrivateFilePartition(
          database: db,
          storage: storage,
          identity: guest,
          admission: admission,
          exports: exports,
          canonicalPrivateRoot: root,
          readRootKey: (_) async =>
              'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        );
      });
      expect(result.success, isFalse);
      expect(result.errorCode, AppErrorCode.privateFileFormatUnsupported);
      expect(await original.readAsBytes(), [9, 8, 7]);
      expect(
        (await db
                .customSelect('SELECT COUNT(*) n FROM private_file_objects')
                .getSingle())
            .read<int>('n'),
        1,
      );
      expect(
        admission.isCurrentGeneration(guest, admission.graphGeneration),
        isFalse,
      );
    },
  );

  test('foreign storage fails before lock or bootstrap acquisition', () async {
    final other = SecureStorageService(
      localDataIdentity: LocalDataIdentity.authenticated('synthetic-foreign'),
    );
    final result = await maintenance(() async {
      await expectLater(
        PrivateFileOperationOwner.acquireClosedMaintenance(
          identity: guest,
          database: db,
          storage: other,
          admission: admission,
          exports: exports,
          lockDirectory: root,
        ),
        throwsA(isA<PrivateFileException>()),
      );
    });
    expect(result.success, isTrue);
    expect(await root.list().isEmpty, isTrue);
  });

  test('escaped owner cannot borrow a retired maintenance Zone', () async {
    late PrivateFileOperationOwner old;
    final result = await maintenance(() async {
      old = await acquire();
      await old.close();
    });
    expect(result.success, isTrue);
    await expectLater(
      old.runOperation(() async => 1),
      throwsA(isA<PrivateFileException>()),
    );
  });
}
