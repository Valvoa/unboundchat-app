// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/runtime_v2_sync_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';

final class _Context extends Fake implements SyncCiphertextContext {}

final class _Fixture {
  static const owner = 'bounded-independent-runtime-owner';
  final db = AppDatabase.forTesting(
    NativeDatabase.memory(),
    localDataIdentity: LocalDataIdentity.authenticated(owner),
  );
  final encryption = MockSyncEncryptionService();
  final payloads = <String, Map<String, dynamic>>{};
  final adapter = FakeSupabaseAdapter(
    FakeSyncServer.entitled().newClient(userId: owner),
  );
  String? currentOwner = owner;
  Future<void> Function(Map<String, dynamic>)? beforeEncrypt;
  late Directory root;
  late RuntimeV2SyncService sync;
  var encryptions = 0;

  Future<void> initialize({
    Duration writeTimeout = const Duration(seconds: 5),
  }) async {
    root = await Directory.systemTemp.createTemp('runtime-concurrent-');
    await db.batch((batch) {
      batch.insertAll(db.tasks, [
        for (var i = 0; i < 12; i++)
          TasksCompanion.insert(
            taskUuid:
                '70000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
            title: 'fixture task $i',
            pendingSync: const Value(true),
          ),
      ]);
    });
    when(() => encryption.authorizedWriteFormat).thenReturn(3);
    when(
      () => encryption.encryptJson(any(), context: any(named: 'context')),
    ).thenAnswer((call) async {
      final payload = Map<String, dynamic>.from(
        call.positionalArguments.first as Map,
      );
      final sequence = ++encryptions;
      await beforeEncrypt?.call(payload);
      final cipher = 'v3:queue-fixture-$sequence';
      payloads[cipher] = payload;
      return EncryptedSyncData(encryptedContent: cipher, nonce: 'nonce');
    });
    when(
      () => encryption.decryptJson(any(), context: any(named: 'context')),
    ).thenAnswer((call) async {
      final cipher = (call.positionalArguments.first as EncryptedSyncData)
          .encryptedContent;
      return Map<String, dynamic>.from(payloads[cipher]!);
    });
    sync = RuntimeV2SyncService(
      db: db,
      encryption: encryption,
      supabase: adapter,
      ownershipGuard: SyncIdentityGuard(
        identity: db.localDataIdentity,
        currentSupabaseUserId: () => currentOwner,
      ),
      cursors: CursorManager(db),
      storedResetGeneration: () async => 0,
      blobStore: adapter.createPresignedS3BlobStore(),
      workspaceStorage: WorkspaceStoragePaths(root),
      timeouts: SyncTimeouts(write: writeTimeout),
    );
  }

  Future<int> pendingCount() async => (await (db.select(
    db.tasks,
  )..where((t) => t.pendingSync.equals(true))).get()).length;

  Future<void> close() async {
    await db.close();
    await root.delete(recursive: true);
  }
}

void main() {
  setUpAll(() {
    registerFallbackValue(_Context());
    registerFallbackValue(<String, Object?>{});
    registerFallbackValue(
      EncryptedSyncData(encryptedContent: 'v3:fallback', nonce: 'nonce'),
    );
  });

  test(
    'same-account server admission cannot reject overlapping row writes',
    () async {
      final fixture = _Fixture();
      await fixture.initialize();
      var admitted = false;
      var refusals = 0;
      try {
        fixture.adapter.beforeUpsert = (_) async {
          if (admitted) {
            refusals++;
            throw const PostgrestException(
              message: 'sync_owner_busy',
              code: '55P03',
            );
          }
          admitted = true;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        };
        fixture.adapter.afterUpsert = (_) => admitted = false;
        final result = await fixture.sync.pushPhase(
          RuntimeV2SyncPhase.dependents,
        );
        expect(result.failedCount, 0);
        expect(refusals, 0);
        expect(result.changedCount, 12);
        expect(await fixture.pendingCount(), 0);
      } finally {
        await fixture.close();
      }
    },
  );

  test(
    'account admission holds later metadata rows until the current row settles',
    () async {
      final fixture = _Fixture();
      await fixture.initialize();
      final firstEntered = Completer<void>();
      final release = Completer<void>();
      Future<RuntimeV2SyncOutcome>? completion;
      try {
        fixture.beforeEncrypt = (_) async {
          if (fixture.encryptions == 1) firstEntered.complete();
          await release.future;
        };
        completion = fixture.sync.pushPhase(RuntimeV2SyncPhase.dependents);
        await firstEntered.future.timeout(const Duration(seconds: 5));
        expect(fixture.encryptions, 1);
        expect(await fixture.pendingCount(), 12);
        release.complete();
        final result = await completion;
        expect(result.changedCount, 12);
        expect(result.failedCount, 0);
        expect(await fixture.pendingCount(), 0);
      } finally {
        if (!release.isCompleted) release.complete();
        await completion;
        await fixture.close();
      }
    },
  );

  test(
    'ownership loss fences new rows and joins the admitted held owner',
    () async {
      final fixture = _Fixture();
      await fixture.initialize();
      final entered = Completer<void>();
      final release = Completer<void>();
      final lastRelease = Completer<void>();
      Future<void>? settlement;
      Object? failure;
      var settled = false;
      var writes = 0;
      try {
        fixture.adapter.beforeUpsert = (_) => writes++;
        fixture.beforeEncrypt = (_) async {
          final index = fixture.encryptions;
          if (index == 1) entered.complete();
          await (index == 1 ? lastRelease.future : release.future);
        };
        settlement = fixture.sync
            .pushPhase(RuntimeV2SyncPhase.dependents)
            .then<void>(
              (_) => settled = true,
              onError: (Object error, StackTrace stack) {
                failure = error;
                settled = true;
              },
            );
        await entered.future.timeout(const Duration(seconds: 5));
        fixture.currentOwner = null;
        release.complete();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(settled, isFalse);
        expect(fixture.encryptions, 1);
        expect(writes, 0);
        lastRelease.complete();
        await settlement;
        expect(failure, isA<SyncOwnershipException>());
        expect(await fixture.pendingCount(), 12);
      } finally {
        if (!release.isCompleted) release.complete();
        if (!lastRelease.isCompleted) lastRelease.complete();
        await settlement;
        await fixture.close();
      }
    },
  );

  test(
    'ordinary row failure retains intent without starving later rows',
    () async {
      final fixture = _Fixture();
      await fixture.initialize();
      try {
        fixture.beforeEncrypt = (payload) async {
          if (payload['title'] == 'fixture task 0') {
            throw StateError('synthetic row failure');
          }
        };
        final first = await fixture.sync.pushPhase(
          RuntimeV2SyncPhase.dependents,
        );
        expect(first.changedCount, 11);
        expect(first.failedCount, 1);
        expect(await fixture.pendingCount(), 1);
        fixture.beforeEncrypt = null;
        final retry = await fixture.sync.pushPhase(
          RuntimeV2SyncPhase.dependents,
        );
        expect(retry.changedCount, 1);
        expect(await fixture.pendingCount(), 0);
      } finally {
        await fixture.close();
      }
    },
  );

  test(
    'unknown timed out writes retain all intents and retry bounded late commits',
    () async {
      final fixture = _Fixture();
      await fixture.initialize(writeTimeout: const Duration(milliseconds: 40));
      final release = Completer<void>();
      final allLateCommitted = Completer<void>();
      var dispatched = 0;
      var committed = 0;
      Future<void>? settlement;
      Object? failure;
      try {
        fixture.adapter.beforeUpsert = (_) async {
          dispatched++;
          await release.future;
        };
        fixture.adapter.afterUpsert = (_) {
          if (++committed == 1) allLateCommitted.complete();
        };
        settlement = fixture.sync
            .pushPhase(RuntimeV2SyncPhase.dependents)
            .then<void>(
              (_) {},
              onError: (Object error, StackTrace stack) => failure = error,
            );
        await settlement;
        expect(failure, isA<BoundedRemoteTimeout>());
        expect(dispatched, 1);
        expect(await fixture.pendingCount(), 12);
        release.complete();
        await allLateCommitted.future.timeout(const Duration(seconds: 5));
        fixture.adapter.beforeUpsert = null;
        fixture.adapter.afterUpsert = null;
        final retry = await fixture.sync.pushPhase(
          RuntimeV2SyncPhase.dependents,
        );
        expect(retry.changedCount, 12);
        expect(retry.failedCount, 0);
        expect(await fixture.pendingCount(), 0);
        expect(fixture.encryptions, 12);
      } finally {
        if (!release.isCompleted) release.complete();
        await settlement;
        await fixture.close();
      }
    },
  );
}
