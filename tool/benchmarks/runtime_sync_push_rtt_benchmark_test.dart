// SPDX-License-Identifier: MIT
/// Measures the actual sync push and SQLite path with synthetic loopback RTT.
///
/// Run explicitly with `flutter test --no-pub` and a single scenario:
/// `--dart-define=UNBOUND_SYNC_BENCH_ROWS=100`
/// `--dart-define=UNBOUND_SYNC_BENCH_RTT_MS=50`.
/// Repeat for 100/1000/10000 rows and 50/200 ms on both source revisions.
/// Backend storage and encryption are controlled fixtures; each remote select
/// and upsert performs a real HTTP round trip to a delayed loopback endpoint.
/// RSS is a process proxy, not an allocation measurement or a device frame time.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/services/sync/runtime_v2_sync_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';

import '../../test/helpers/fake_supabase_adapter.dart';
import '../../test/helpers/fake_sync_server.dart';
import '../../test/helpers/mock_services.dart';

final class _Context extends Fake implements SyncCiphertextContext {}

final class _LocalReads extends QueryInterceptor {
  int largestTaskSelect = 0;
  int taskRows = 0;
  int selects = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    selects++;
    if (statement.toLowerCase().contains('tasks')) {
      taskRows += rows.length;
      if (rows.length > largestTaskSelect) largestTaskSelect = rows.length;
    }
    return rows;
  }
}

final class _LoopbackRoundTrips {
  _LoopbackRoundTrips(this.delay);
  final Duration delay;
  final client = HttpClient()..maxConnectionsPerHost = 8;
  final operations = <String, int>{};
  final active = <Future<void>>{};
  late final HttpServer server;
  late final StreamSubscription<HttpRequest> listener;
  var inFlight = 0;
  var maxInFlight = 0;

  Future<void> open() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    listener = server.listen((request) {
      final work = _respond(request);
      active.add(work);
      unawaited(work.whenComplete(() => active.remove(work)));
    });
  }

  Future<void> _respond(HttpRequest request) async {
    await request.drain<void>();
    await Future<void>.delayed(delay);
    request.response.statusCode = HttpStatus.noContent;
    await request.response.close();
  }

  Future<void> exchange(String operation, String table) async {
    final key = '$operation:$table';
    operations.update(key, (value) => value + 1, ifAbsent: () => 1);
    inFlight++;
    if (inFlight > maxInFlight) maxInFlight = inFlight;
    try {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${server.port}/rtt'),
      );
      final response = await request.close();
      expect(response.statusCode, HttpStatus.noContent);
      await response.drain<void>();
    } finally {
      inFlight--;
    }
  }

  Future<void> close() async {
    expect(inFlight, 0);
    await Future.wait(active.toList(growable: false));
    client.close();
    await listener.cancel();
    await server.close();
    expect(active, isEmpty);
  }
}

void main() {
  const count = int.fromEnvironment(
    'UNBOUND_SYNC_BENCH_ROWS',
    defaultValue: 100,
  );
  const rttMs = int.fromEnvironment(
    'UNBOUND_SYNC_BENCH_RTT_MS',
    defaultValue: 50,
  );
  const variant = String.fromEnvironment(
    'UNBOUND_SYNC_BENCH_VARIANT',
    defaultValue: 'unspecified-source-revision',
  );
  setUpAll(() {
    registerFallbackValue(_Context());
    registerFallbackValue(<String, Object?>{});
  });

  test(
    'push $count rows with ${rttMs}ms loopback RTT',
    () async {
      expect([100, 1000, 10000], contains(count));
      expect([50, 200], contains(rttMs));
      const owner = 'synthetic-sync-rtt-owner';
      final reads = _LocalReads();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(reads),
        localDataIdentity: LocalDataIdentity.authenticated(owner),
      );
      final root = await Directory.systemTemp.createTemp('runtime-sync-rtt-');
      final remote = _LoopbackRoundTrips(const Duration(milliseconds: rttMs));
      final server = FakeSyncServer.entitled();
      final adapter = FakeSupabaseAdapter(server.newClient(userId: owner));
      final encryption = MockSyncEncryptionService();
      when(() => encryption.authorizedWriteFormat).thenReturn(3);
      when(
        () => encryption.encryptJson(any(), context: any(named: 'context')),
      ).thenAnswer(
        (_) async => EncryptedSyncData(
          encryptedContent: 'v3:synthetic-benchmark',
          nonce: 'synthetic-nonce',
        ),
      );
      Timer? sampler;
      final initialRss = ProcessInfo.currentRss;
      var peakRss = initialRss;
      try {
        await remote.open();
        adapter.beforeSelect = (table) => remote.exchange('select', table);
        adapter.beforeUpsert = (table) => remote.exchange('upsert', table);
        await db.batch((batch) {
          batch.insertAll(db.tasks, [
            for (var i = 0; i < count; i++)
              TasksCompanion.insert(
                taskUuid:
                    '90000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
                title: 'synthetic task $i',
                pendingSync: const Value(true),
              ),
          ]);
        });
        reads.taskRows = 0;
        reads.largestTaskSelect = 0;
        reads.selects = 0;
        final sync = RuntimeV2SyncService(
          db: db,
          encryption: encryption,
          supabase: adapter,
          ownershipGuard: SyncIdentityGuard(
            identity: db.localDataIdentity,
            currentSupabaseUserId: () => owner,
          ),
          cursors: CursorManager(db),
          storedResetGeneration: () async => 0,
          blobStore: adapter.createPresignedS3BlobStore(),
          workspaceStorage: WorkspaceStoragePaths(root),
        );
        sampler = Timer.periodic(const Duration(milliseconds: 20), (_) {
          final rss = ProcessInfo.currentRss;
          if (rss > peakRss) peakRss = rss;
        });
        final elapsed = Stopwatch()..start();
        final result = await sync.pushPhase(RuntimeV2SyncPhase.dependents);
        elapsed.stop();
        sampler.cancel();
        final pending =
            (await db
                    .customSelect(
                      'SELECT count(*) AS n FROM tasks WHERE pending_sync = 1',
                      readsFrom: {db.tasks},
                    )
                    .getSingle())
                .read<int>('n');
        expect(result.changedCount, count);
        expect(result.failedCount, 0);
        expect(result.deferredCount, 0);
        expect(pending, 0);
        expect(remote.operations['select:sync_tasks'], count * 2);
        expect(remote.operations['upsert:sync_tasks'], count);
        expect(remote.maxInFlight, lessThanOrEqualTo(8));
        expect(reads.largestTaskSelect, lessThanOrEqualTo(100));
        stdout.writeln(
          'UNBOUND_SYNC_RTT_MEASUREMENT ${jsonEncode({'variant': variant, 'rows': count, 'simulatedRttMs': rttMs, 'actualElapsedMicroseconds': elapsed.elapsedMicroseconds, 'initialProcessRssBytes': initialRss, 'maxSampledProcessRssBytes': peakRss, 'maxProcessRssBytes': ProcessInfo.maxRss, 'maxConcurrentLoopbackRequests': remote.maxInFlight, 'actualRemoteRequestCounts': remote.operations, 'localSelects': reads.selects, 'materializedTaskMetadataRows': reads.taskRows, 'largestTaskSelect': reads.largestTaskSelect, 'changedRows': result.changedCount, 'pendingRowsAfterPush': pending, 'limitations': 'Synthetic metadata/encryption/server; actual loopback RTT, SQLite and production sync path. RSS proxy only, no frame or allocation claim.'})}',
        );
      } finally {
        sampler?.cancel();
        await remote.close();
        await db.close();
        await root.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(hours: 3)),
  );
}
