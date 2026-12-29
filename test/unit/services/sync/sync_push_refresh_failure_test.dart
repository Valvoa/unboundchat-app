// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:drift/native.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' show SyncOperation;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/runtime_v2_sync_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';

const _sentinel = 'synthetic-private-refresh-response';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    registerFallbackValue(<String, Object?>{});
    registerFallbackValue(Uint8List(0));
    registerFallbackValue(
      SyncCiphertextContext(
        ownerUserId: 'fixture',
        recordType: 'fixture',
        recordId: 'fixture',
        revision: 1,
      ),
    );
    registerFallbackValue(
      EncryptedSyncData(encryptedContent: 'fixture', nonce: 'fixture'),
    );
    registerFallbackValue(
      Folder(
        id: 0,
        name: 'fixture',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        pendingSync: true,
        isDeleted: false,
        localRevision: 1,
      ),
    );
  });
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  for (final runtime in [false, true]) {
    group(runtime ? 'Runtime V2 quick push' : 'legacy quick push', () {
      for (final status in ['503', '429']) {
        test('defers remaining rows after refresh HTTP $status', () async {
          final fixture = _Fixture(runtime: runtime);
          addTearDown(fixture.close);
          await fixture.seedEdits(3);
          final retries = await fixture.retries();
          final initial = await fixture.pendingRevisions();
          final error = status == '503'
              ? AuthRetryableFetchException(
                  message: _sentinel,
                  statusCode: '503',
                )
              : const AuthApiException(
                  _sentinel,
                  statusCode: '429',
                  code: 'over_request_rate_limit',
                );
          fixture.failRefresh(error);

          final result = await fixture.service.pushOnly();

          expect(fixture.admissions, 1, reason: 'logical refresh admissions');
          expect(fixture.writes, 0);
          expect(fixture.adapter.fullPayloadSelectCount(fixture.table), 0);
          expect(
            fixture.adapter.requestedTables.where(
              (table) => table == fixture.table,
            ),
            hasLength(1),
          );
          expect(await fixture.retries(), retries);
          expect(await fixture.pendingRevisions(), initial);
          fixture.expectDeferred(result, error, status, pending: 3, pushed: 0);
          await fixture.expectRecovery(3);
          expect(fixture.writes, 3);
        });
      }

      test(
        'stops beyond the current batch after an acknowledged write',
        () async {
          final fixture = _Fixture(runtime: runtime);
          addTearDown(fixture.close);
          final count = runtime ? 102 : 52;
          await fixture.seedEdits(count);
          if (runtime) await fixture.addProject();
          final retries = await fixture.retries();
          final previousSuccess = fixture.service.currentStatus.lastSyncTime;
          final error = AuthRetryableFetchException(
            message: _sentinel,
            statusCode: '503',
          );
          fixture.failRefresh(error, afterWrites: 1, afterAck: true);

          final result = await fixture.service.pushOnly();

          expect(fixture.admissions, 1);
          expect(fixture.writes, 1);
          final pending = await fixture.pendingRevisions();
          expect(pending.length, count - 1);
          expect(pending.values, everyElement(2));
          expect(
            await fixture.retries(),
            Map.of(retries)..remove(retries.keys.firstOrNull),
          );
          fixture.expectDeferred(
            result,
            error,
            '503',
            pending: count - 1,
            pushed: runtime ? 2 : 1,
          );
          expect(fixture.service.currentStatus.lastSyncTime, previousSuccess);
          await fixture.expectRecovery(count - 1);
          expect(fixture.writes, count);
        },
      );

      for (final (label, refusal) in [
        (
          'ordinary row',
          const PostgrestException(
            message: 'fixture row refusal',
            code: '22000',
          ),
        ),
        (
          'mismatched 429',
          const AuthApiException(
            'fixture refusal',
            statusCode: '429',
            code: 'different_code',
          ),
        ),
      ]) {
        test(
          '$label refusal still charges or reports the row and proceeds',
          () async {
            final fixture = _Fixture(runtime: runtime);
            addTearDown(fixture.close);
            await fixture.seedEdits(3);
            var refusals = 0;
            fixture.adapter.beforeDataRequest = (operation, table) {
              if (table == fixture.table &&
                  operation == 'upsert' &&
                  refusals++ == 0) {
                throw refusal;
              }
            };
            final result = await fixture.service.pushOnly();
            expect(result.pushedCount, 2);
            expect(await fixture.pendingRevisions(), hasLength(1));
            if (runtime) {
              expect(
                fixture.logs,
                anyElement(
                  allOf(
                    contains('event=sync.push_batch.degraded'),
                    contains('failedCount=1'),
                  ),
                ),
              );
            } else {
              expect((await fixture.retries()).values, [1]);
            }
          },
        );
      }

      test(
        'full sync continues after a refresh failure during a folder write',
        () async {
          final fixture = _Fixture(runtime: runtime);
          addTearDown(fixture.close);
          await fixture.seedPending(3);
          if (runtime) {
            await fixture.addProject();
          } else {
            when(
              () => fixture.encryption.decryptFolder(
                any(),
                context: any(named: 'context'),
              ),
            ).thenAnswer((_) async => {'name': 'fixture folder'});
            when(
              () => fixture.auth.resetFailedDecryptionAttempts(),
            ).thenAnswer((_) async {});
          }
          fixture.adapter.beforeDataRequest = (operation, table) {
            if (table == 'sync_folders' &&
                operation == 'upsert' &&
                fixture.admissions == 0) {
              fixture.admissions++;
              throw AuthRetryableFetchException(
                message: 'fixture refresh refusal',
                statusCode: '503',
              );
            }
          };

          final result = await fixture.service.sync();

          expect(fixture.admissions, 1);
          expect(result.pushedCount, runtime ? 3 : 2);
          expect(result.success, isFalse);
          expect(result.reason, SyncStatusReason.pendingRetry);
          expect(fixture.service.currentStatus.reason, result.reason);
          expect(result.remainingPendingCount, 1);
          expect(fixture.versionCalls, 1);
          if (runtime) {
            final project = await fixture.db
                .select(fixture.db.projects)
                .getSingle();
            expect(project.pendingSync, isTrue);
            expect(await fixture.pendingRevisions(), isEmpty);
          } else {
            expect(await fixture.pendingRevisions(), hasLength(1));
            expect((await fixture.retries()).values, [1]);
          }
          fixture.expectFullDegraded();
        },
      );

      if (runtime) {
        test(
          'replays an accepted write when the acknowledgement read fails',
          () async {
            final fixture = _Fixture(runtime: true);
            addTearDown(fixture.close);
            await fixture.seedEdits(3);
            final initial = await fixture.pendingRevisions();
            final error = AuthRetryableFetchException(
              message: _sentinel,
              statusCode: '503',
            );
            fixture.failRefresh(error, afterWrites: 1);

            final result = await fixture.service.pushOnly();

            expect(fixture.admissions, 1);
            expect(await fixture.pendingRevisions(), initial);
            fixture.expectDeferred(result, error, '503', pending: 3, pushed: 0);
            await fixture.expectRecovery(3);
            expect(
              fixture.writes,
              3,
              reason: 'the accepted write is acknowledged by replay',
            );
            expect(
              (await fixture.db.select(fixture.db.tasks).get()).map(
                (row) => row.localRevision,
              ),
              everyElement(2),
            );
          },
        );

        test(
          'auth failure on the parent probe stops later types and phases',
          () async {
            final fixture = _Fixture(runtime: true);
            addTearDown(fixture.close);
            await fixture.seedEdits(3);
            await fixture.addProject();
            final error = AuthRetryableFetchException(
              message: _sentinel,
              statusCode: '503',
            );
            fixture.failRefresh(error);
            fixture.expired = false;
            fixture.adapter.beforeUpsert = (table) {
              if (table == 'sync_folders') {
                fixture.expired = true;
                throw const PostgrestException(
                  message: 'fixture row refusal',
                  code: '22000',
                );
              }
            };
            final result = await fixture.service.pushOnly();
            expect(fixture.admissions, 1);
            expect(
              fixture.adapter.requestedTables,
              isNot(contains('sync_tasks')),
            );
            fixture.expectDeferred(
              result,
              error,
              '503',
              pending: 4,
              pushed: 0,
              rowRefusals: 1,
            );
            fixture.adapter.beforeUpsert = null;
            await fixture.expectRecovery(4);
          },
        );
      }
    });
  }

  _quickPushFailureRegressions();
  _workspaceRefreshProgressRegressions();
}

void _quickPushFailureRegressions() {
  test('workspace sign-upload refresh stops at the failing row', () async {
    final fixture = _Fixture(
      runtime: true,
      files: await Directory.systemTemp.createTemp('sync-refresh-'),
    );
    addTearDown(fixture.close);
    await fixture.addWorkspaceFile(1);
    await fixture.addWorkspaceFile(2);
    final retries = await fixture.retries();
    final filesQuery = fixture.db.select(fixture.db.workspaceFiles)
      ..orderBy([(row) => OrderingTerm.asc(row.id)]);
    final initial = await filesQuery.get();
    final error = AuthRetryableFetchException(
      message: _sentinel,
      statusCode: '503',
    );
    fixture.adapter.beforeDataRequest = (operation, target) {
      if (target == 'cleanup-status') fixture.cleanupCalls++;
      if (target == 'sign-upload') fixture.expired = true;
      if (fixture.expired) {
        fixture.admissions++;
        throw error;
      }
    };

    final result = await fixture.service.pushOnly();

    expect(fixture.admissions, 1);
    expect(
      fixture.adapter.requestedTables.where(
        (table) => table == 'sync_workspace_files',
      ),
      hasLength(1),
    );
    final files = await filesQuery.get();
    expect(files.map((file) => file.pendingSync), everyElement(isTrue));
    expect(
      files.map((file) => file.localRevision),
      initial.map((file) => file.localRevision),
    );
    expect(files.first.syncId, isNotNull);
    expect(files.last.syncId, isNull);
    expect(await fixture.retries(), retries);
    fixture.expectDeferred(result, error, '503', pending: 2, pushed: 0);
  });

  test('refresh deferral reports existing workspace repairs', () async {
    final fixture = _Fixture(
      runtime: true,
      files: await Directory.systemTemp.createTemp('sync-refresh-'),
    );
    addTearDown(fixture.close);
    await fixture.addWorkspaceFile(1, missing: true);
    await fixture.addWorkspaceFile(2);
    final error = AuthRetryableFetchException(
      message: _sentinel,
      statusCode: '503',
    );
    var reads = 0;
    fixture.adapter.beforeDataRequest = (operation, target) {
      if (target == 'cleanup-status') fixture.cleanupCalls++;
      if (operation == 'select' &&
          target == 'sync_workspace_files' &&
          ++reads == 2) {
        throw error;
      }
    };

    final result = await fixture.service.pushOnly();

    expect(await fixture.queue.getRepairRequiredCount(), 1);
    expect(result.repairRequiredCount, 1);
    expect(fixture.service.currentStatus.repairRequiredCount, 1);
    fixture.expectDeferred(result, error, '503', pending: 2, pushed: 0);
  });

  test(
    'pending recount failure publishes a terminal quick-push failure',
    () async {
      final fixture = _Fixture(runtime: true);
      addTearDown(fixture.close);
      await fixture.seedEdits(1);
      fixture.adapter.beforeDataRequest = (operation, target) async {
        if (target == fixture.table) {
          await fixture.db.customStatement('DROP TABLE sync_queue');
          throw AuthRetryableFetchException(
            message: _sentinel,
            statusCode: '503',
          );
        }
      };

      final result = await fixture.service.pushOnly();

      expect(result.success, isFalse);
      expect(result.reason, SyncStatusReason.pushFailed);
      expect(fixture.service.currentStatus.state, SyncState.error);
      expect(fixture.service.currentStatus.reason, SyncStatusReason.pushFailed);
      expect(fixture.service.isSyncing, isFalse);
      fixture.expectQuickFailureEvent(
        extra: contains('errorCode=sync_queue_database_failed'),
      );
    },
  );

  test(
    'ordinary escaping PostgREST errors omit response text from quick-push logs',
    () async {
      final fixture = _Fixture(runtime: true);
      addTearDown(fixture.close);
      await fixture.addProject();
      var reads = 0;
      fixture.adapter.beforeDataRequest = (operation, table) {
        if (table != 'sync_folders') return;
        if (operation == 'upsert') {
          throw const PostgrestException(
            message: 'fixture write refusal',
            code: '22000',
          );
        }
        if (operation == 'select' && ++reads == 2) {
          throw const PostgrestException(
            message: _sentinel,
            details: _sentinel,
            code: '22000',
          );
        }
      };

      final result = await fixture.service.pushOnly();

      expect(reads, 2);
      expect(result.reason, SyncStatusReason.pushFailed);
      fixture.expectQuickFailureEvent();
      expect(fixture.logs.where((line) => line.contains(_sentinel)), isEmpty);
    },
  );
}

void _workspaceRefreshProgressRegressions() {
  for (final wrapped in [false, true]) {
    test(
      'full sync publishes repairs and continues after a ${wrapped ? 'wrapped' : 'typed'} workspace refresh failure',
      () async {
        final fixture = _Fixture(
          runtime: true,
          files: await Directory.systemTemp.createTemp('sync-refresh-'),
        );
        addTearDown(fixture.close);
        await fixture.addWorkspaceFile(1, missing: true);
        await fixture.addWorkspaceFile(2);
        await fixture.addWorkspaceFile(3);
        fixture.adapter.beforeDataRequest = (operation, target) async {
          if (target == 'cleanup-status') fixture.cleanupCalls++;
          if (fixture.admissions != 0) return;
          final failsOnSign = wrapped && target == 'sign-upload';
          final failsOnRead =
              !wrapped &&
              operation == 'select' &&
              target == 'sync_workspace_files' &&
              await fixture.queue.getRepairRequiredCount() == 1;
          if (failsOnSign || failsOnRead) {
            fixture.admissions++;
            throw AuthRetryableFetchException(
              message: 'fixture refresh refusal',
              statusCode: '503',
            );
          }
        };

        final result = await fixture.service.sync();

        expect(fixture.admissions, 1);
        expect(await fixture.queue.getRepairRequiredCount(), 1);
        expect(result.repairRequiredCount, 1);
        expect(fixture.service.currentStatus.repairRequiredCount, 1);
        expect(result.reason, SyncStatusReason.localRepairRequired);
        expect(fixture.service.currentStatus.reason, result.reason);
        final files = await (fixture.db.select(
          fixture.db.workspaceFiles,
        )..orderBy([(row) => OrderingTerm.asc(row.id)])).get();
        expect(files.map((file) => file.pendingSync), [true, true, false]);
        expect(files.last.syncId, isNotNull);
        expect(result.pushedCount, 1);
        expect(fixture.cleanupCalls, greaterThan(0));
        fixture.expectFullDegraded();
      },
    );
  }

  test(
    'quick push counts acknowledged rows before wrapped refresh failure',
    () async {
      final fixture = _Fixture(
        runtime: true,
        files: await Directory.systemTemp.createTemp('sync-refresh-'),
      );
      addTearDown(fixture.close);
      await fixture.addWorkspaceFile(1);
      await fixture.addWorkspaceFile(2);
      await fixture.addWorkspaceFile(3);
      final filesQuery = fixture.db.select(fixture.db.workspaceFiles)
        ..orderBy([(row) => OrderingTerm.asc(row.id)]);
      final initial = await filesQuery.get();
      final requests = <String>[];
      final writes = <Map<String, dynamic>>[];
      final beforeRpc = fixture.adapter.beforeRpc;
      fixture.adapter.beforeRpc = (function) async {
        requests.add('rpc:$function');
        await beforeRpc?.call(function);
      };
      fixture.adapter.onUpsertPayload = (table, rows) {
        if (table == 'sync_workspace_files') writes.addAll(rows);
      };
      final error = AuthRetryableFetchException(
        message: _sentinel,
        statusCode: '503',
      );
      var signs = 0;
      var requestCountAtFailure = 0;
      var tableCountAtFailure = 0;
      fixture.adapter.beforeDataRequest = (operation, target) {
        requests.add('$operation:$target');
        if (target == 'cleanup-status') fixture.cleanupCalls++;
        if (target == 'sign-upload' && ++signs == 2) {
          fixture.admissions++;
          requestCountAtFailure = requests.length;
          tableCountAtFailure = fixture.adapter.requestedTables.length;
          throw error;
        }
      };

      final result = await fixture.service.pushOnly();

      expect(fixture.admissions, 1);
      expect(requests, hasLength(requestCountAtFailure));
      expect(fixture.adapter.requestedTables, hasLength(tableCountAtFailure));
      final files = await filesQuery.get();
      expect(files.map((file) => file.pendingSync), [false, true, true]);
      expect(
        files.skip(1).map((file) => file.localRevision),
        initial.skip(1).map((file) => file.localRevision),
      );
      expect(files.last.syncId, isNull);
      expect(writes.single['sync_id'], files.first.syncId);
      expect(writes.single['revision'], files.first.localRevision);
      fixture.expectDeferred(result, error, '503', pending: 2, pushed: 1);
    },
  );
}

final class _Fixture {
  _Fixture({required this.runtime, this.files}) {
    when(() => auth.userId).thenReturn(owner);
    when(() => auth.isAuthenticated).thenReturn(true);
    when(
      () => auth.getCloudAccountState(),
    ).thenAnswer((_) async => SyncCloudAccountState.current);
    when(() => auth.ensureValidToken()).thenAnswer((_) async => true);
    when(
      () => auth.ensureCurrentResetGeneration(),
    ).thenAnswer((_) async => true);
    when(() => auth.bootstrapCiphertextSession()).thenAnswer((_) async => true);
    when(
      () => auth.isArgon2idSyncWriteEnabled(),
    ).thenAnswer((_) async => false);
    when(
      () => auth.beginArgon2idSyncCiphertextMigration(),
    ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.disabled);
    when(
      () => auth.beginAadSyncCiphertextMigration(),
    ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.disabled);
    when(() => encryption.isInitialized).thenReturn(true);
    when(() => encryption.authorizedWriteFormat).thenReturn(3);
    when(
      () => encryption.encryptFolder(any(), context: any(named: 'context')),
    ).thenAnswer(
      (_) async =>
          EncryptedSyncData(encryptedContent: 'folder', nonce: 'nonce'),
    );
    when(
      () => encryption.encryptJson(any(), context: any(named: 'context')),
    ).thenAnswer((call) async {
      final ciphertext = 'v3:fixture-${payloads.length}';
      payloads[ciphertext] = Map<String, dynamic>.from(
        call.positionalArguments.first as Map,
      );
      return EncryptedSyncData(encryptedContent: ciphertext, nonce: 'nonce');
    });
    when(
      () => encryption.decryptJson(any(), context: any(named: 'context')),
    ).thenAnswer((call) async {
      final data = call.positionalArguments.first as EncryptedSyncData;
      return Map<String, dynamic>.from(payloads[data.encryptedContent]!);
    });
    when(
      () => encryption.encryptAttachmentData(
        any(),
        context: any(named: 'context'),
      ),
    ).thenAnswer(
      (_) async => EncryptedSyncData(
        encryptedContent: 'fixture bytes',
        nonce: base64Encode(List.filled(12, 0)),
      ),
    );
    service = SyncService(
      db: db,
      encryption: encryption,
      auth: auth,
      queueManager: queue,
      healthMonitor: SyncHealthMonitor(),
      batteryService: BatteryService(),
      sentry: SentryService(analytics: AnalyticsService()),
      supabase: adapter,
      ownershipGuard: guard,
      syncWriteAccess: () => EntitlementDecision.granted,
      runtimeV2Sync: runtime ? v2 : null,
    );
    adapter.beforeRpc = (function) {
      if (function == 'increment_sync_version') versionCalls++;
      if (refreshError case final error? when expired) {
        admissions++;
        throw error;
      }
    };
    adapter.beforeUpsert = (table) {
      if (table == this.table) writes++;
    };
    AppLogger.instance.installSessionSink(logs.add);
  }

  static const owner = 'refresh-fixture-owner';
  final bool runtime;
  final Directory? files;
  final db = AppDatabase.forTesting(
    NativeDatabase.memory(),
    localDataIdentity: LocalDataIdentity.authenticated(owner),
  );
  final auth = MockSyncAuthService();
  final encryption = MockSyncEncryptionService();
  final payloads = <String, Map<String, dynamic>>{};
  final adapter = FakeSupabaseAdapter(
    FakeSyncServer.entitled().newClient(userId: owner),
  );
  final logs = <String>[];
  late final guard = SyncIdentityGuard(
    identity: db.localDataIdentity,
    currentSupabaseUserId: () => owner,
  );
  late final queue = SyncQueueManager(db, now: () => now);
  late final v2 = RuntimeV2SyncService(
    db: db,
    encryption: encryption,
    supabase: adapter,
    ownershipGuard: guard,
    cursors: CursorManager(db),
    storedResetGeneration: () async => 0,
    blobStore: adapter.createPresignedS3BlobStore(),
    workspaceStorage: files == null ? null : WorkspaceStoragePaths(files!),
  );
  late final SyncService service;
  var now = DateTime.utc(2026, 1, 1);
  var admissions = 0;
  var writes = 0;
  var versionCalls = 0;
  var cleanupCalls = 0;
  var expired = false;
  AuthException? refreshError;
  String get table => runtime ? 'sync_tasks' : 'sync_folders';

  Future<void> seedPending(int count) async {
    for (var index = 0; index < count; index++) {
      if (runtime) {
        await db
            .into(db.tasks)
            .insert(
              TasksCompanion.insert(
                taskUuid:
                    '70000000-0000-4000-8000-${index.toString().padLeft(12, '0')}',
                title: 'initial task $index',
                pendingSync: const Value(true),
              ),
            );
      } else {
        final id = await db
            .into(db.folders)
            .insert(
              FoldersCompanion.insert(
                name: 'initial folder $index',
                pendingSync: const Value(true),
              ),
            );
        await queue.enqueue(
          entityType: 'folder',
          entityId: id,
          operation: SyncOperation.create,
        );
      }
    }
  }

  Future<void> seedEdits(int count) async {
    await seedPending(count);
    final setup = await service.pushOnly();
    expect(setup.success, isTrue, reason: setup.error);
    expect(setup.pushedCount, count);
    writes = 0;
    versionCalls = 0;
    cleanupCalls = 0;
    logs.clear();
    adapter.requestedTables.clear();
    adapter.fullPayloadSelectCounts.clear();

    if (runtime) {
      await db
          .update(db.tasks)
          .write(
            const TasksCompanion(
              title: Value('edited task'),
              pendingSync: Value(true),
              localRevision: Value(2),
            ),
          );
    } else {
      await db
          .update(db.folders)
          .write(
            const FoldersCompanion(
              name: Value('edited folder'),
              pendingSync: Value(true),
              localRevision: Value(2),
            ),
          );
      for (final row in await db.select(db.folders).get()) {
        await queue.enqueue(
          entityType: 'folder',
          entityId: row.id,
          syncId: row.syncId,
          operation: SyncOperation.update,
        );
      }
    }
  }

  Future<void> addProject() async {
    await db
        .into(db.projects)
        .insert(
          ProjectsCompanion.insert(
            name: 'Pending project',
            pendingSync: const Value(true),
          ),
        );
  }

  Future<void> addWorkspaceFile(int index, {bool missing = false}) async {
    final storage = WorkspaceStoragePaths(files!);
    final fileId =
        '70000000-0000-4000-8000-${index.toString().padLeft(12, '0')}';
    final bytes = Uint8List.fromList(utf8.encode('fixture workspace bytes'));
    final locator = await storage.writeAtomic(fileId, 1, bytes);
    if (missing) await File(storage.absolute(locator)).delete();
    await db
        .into(db.workspaceFiles)
        .insert(
          WorkspaceFilesCompanion.insert(
            fileUuid: fileId,
            scope: 'home',
            path: 'file-$index.txt',
            name: 'file-$index.txt',
            kind: 'document',
            sizeBytes: bytes.length,
            storagePath: locator,
            contentHash: Value(sha256.convert(bytes).toString()),
            origin: 'user',
            pendingSync: const Value(true),
          ),
        );
  }

  void expectFullDegraded() {
    final start = logs.singleWhere(
      (line) =>
          line.contains('event=sync.cycle.started') &&
          line.contains('mode=full'),
    );
    final ref = RegExp(r'runRef=\S+').firstMatch(start)!.group(0)!;
    expect(
      logs.where((line) => line.contains('event=sync.cycle.degraded')).single,
      contains(ref),
    );
    expect(logs, isNot(anyElement(contains('event=sync.cycle.failed'))));
  }

  void expectQuickFailureEvent({Matcher? extra}) {
    final started = logs.singleWhere(
      (line) =>
          line.contains('event=sync.push_batch.started') &&
          line.contains('mode=push_only'),
    );
    final ref = RegExp(r'runRef=\S+').firstMatch(started)!.group(0)!;
    final terminal = logs.singleWhere(
      (line) => line.contains('event=sync.push.failed'),
    );
    expect(
      terminal,
      allOf([contains(ref), contains('mode=push_only'), ?extra]),
    );
  }

  void failRefresh(
    AuthException error, {
    int afterWrites = 0,
    bool afterAck = false,
  }) {
    refreshError = error;
    expired = afterWrites == 0;
    adapter.beforeDataRequest = (operation, table) {
      if (operation == 'function' && table == 'cleanup-status') cleanupCalls++;
      if (expired &&
          (table == this.table ||
              table == 'sync_folders' ||
              table == 'cleanup-status')) {
        admissions++;
        throw error;
      }
    };
    if (afterAck) {
      adapter.beforeSelect = (table) {
        if (table == this.table && writes == afterWrites) expired = true;
      };
    } else if (afterWrites > 0) {
      adapter.afterUpsert = (table) {
        if (table == this.table && writes == afterWrites) expired = true;
      };
    }
  }

  Future<Map<int, int>> retries() async => {
    for (final row in await db.select(db.syncQueue).get())
      row.id: row.retryCount,
  };

  Future<Map<int, int>> pendingRevisions() async {
    if (runtime) {
      return {
        for (final row in await db.select(db.tasks).get())
          if (row.pendingSync) row.id: row.localRevision,
      };
    }
    return {
      for (final row in await db.select(db.folders).get())
        if (row.pendingSync) row.id: row.localRevision,
    };
  }

  void expectDeferred(
    SyncResult result,
    AuthException error,
    String status, {
    required int pending,
    required int pushed,
    int rowRefusals = 0,
  }) {
    expect(result.success, isFalse);
    expect(result.reason, SyncStatusReason.pendingRetry);
    expect(
      result.cause,
      isA<SyncReasonException>().having((e) => e.cause, 'cause', same(error)),
    );
    expect(result.pushedCount, pushed);
    expect(result.remainingPendingCount, pending);
    expect(result.remainingWork.localChanges, pending);
    expect(service.currentStatus.reason, SyncStatusReason.pendingRetry);
    expect(service.currentStatus.pendingChanges, pending);
    expect(versionCalls, 0);
    final started = logs.singleWhere(
      (line) =>
          line.contains('event=sync.push_batch.started') &&
          line.contains('mode=push_only'),
    );
    final terminal = logs.singleWhere(
      (line) => line.contains('event=sync.push.degraded'),
    );
    final ref = RegExp(r'runRef=\S+').firstMatch(started)!.group(0)!;
    expect(
      terminal,
      allOf(<Matcher>[
        contains(ref),
        contains('mode=push_only'),
        contains('reason=pending_retry'),
        contains('elapsedMs='),
        contains('httpStatus=$status'),
        contains('errorCode=pending_retry'),
        contains(
          status == '429'
              ? 'failureCategory=rate_limited'
              : 'failureCategory=auth_service_unavailable',
        ),
        contains('remainingCount=$pending'),
        contains('pushedCount=$pushed'),
      ]),
    );
    expect(
      logs.where((line) => line.contains('event=sync.push_item.degraded')),
      hasLength(rowRefusals),
    );
    expect(cleanupCalls, 0);
    expect(logs, isNot(anyElement(contains(_sentinel))));
  }

  Future<void> expectRecovery(int count) async {
    expired = false;
    adapter.beforeSelect = null;
    adapter.afterUpsert = null;
    now = now.add(queue.retryDelayForAttempt(0) + const Duration(seconds: 1));
    final result = await service.pushOnly();
    expect(result.success, isTrue, reason: result.error);
    expect(result.pushedCount, count);
    expect(await pendingRevisions(), isEmpty);
    expect(versionCalls, 1);
  }

  Future<void> close() async {
    AppLogger.instance.clearSessionSink();
    service.dispose();
    await (adapter.auth as dynamic).dispose();
    await db.close();
    await files?.delete(recursive: true);
  }
}
