// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show QueryExecutor, QueryInterceptor, Value;
import 'package:drift/native.dart' show NativeDatabase, SqliteException;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/test_database.dart';

const _privateSql = 'PRIVATE_SQL_CANARY';

class _FailingSelect extends QueryInterceptor {
  _FailingSelect(this.error);

  final Object error;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (statement.contains('"sync_queue"')) return Future.error(error);
    return executor.runSelect(statement, args);
  }
}

/// Captures the rows that reach the remote log RPC.
Future<List<Map<String, dynamic>>> _remoteQueueFailures(
  Future<void> Function() body,
) async {
  final calls = <Map<String, dynamic>>[];
  final analytics = AnalyticsService(
    emitRemotely: true,
    rpc: (name, parameters) async {
      calls.add(Map<String, dynamic>.from(parameters));
      return 'recorded';
    },
  );
  await analytics.initialize();
  calls.clear();
  final logger = AppLogger.instance;
  logger.clearEventTrailForTesting();
  logger.installRemoteSink(analytics);
  addTearDown(logger.clearRemoteSink);
  await body();
  await Future<void>.delayed(Duration.zero);
  return calls
      .where((call) => call['p_event'] == 'sync.queue_access.failed')
      .toList();
}

Future<AppDatabase> _backgroundDatabase() async {
  final directory = Directory('build/test_databases');
  await directory.create(recursive: true);
  final file = File(
    '${directory.path}/sync_queue_access_'
    '${DateTime.now().microsecondsSinceEpoch}.sqlite',
  );
  final database = AppDatabase.forTesting(
    NativeDatabase.createInBackground(file),
  );
  addTearDown(() async {
    await database.close();
    if (await file.exists()) await file.delete();
  });
  return database;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({
      AnalyticsService.enabledPreferenceKey: true,
      'analytics_enabled_explicit': true,
    });
    AppLogger.instance.clearEventTrailForTesting();
  });

  test(
    'a missing queue table reports a queue database failure with its code',
    () async {
      // The production database runs in a Drift isolate, so the SQLite error
      // arrives wrapped; the classifier must still see its result code.
      final db = await _backgroundDatabase();
      final manager = SyncQueueManager(db);
      await db.customStatement('DROP TABLE sync_queue');

      late int count;
      final rows = await _remoteQueueFailures(() async {
        count = await manager.getWaitingCount();
      });

      expect(count, 0);
      final row = rows.single;
      expect(row['p_error_code'], 'sync_queue_database_failed');
      expect(row['p_fields'], containsPair('action', 'get_waiting_count'));
      expect(row['p_fields'], containsPair('sqliteResultCode', '1'));
      expect(row['p_fields'], containsPair('reason', 'sqlite_error'));
      expect(row.toString(), isNot(contains('sync_queue WHERE')));
    },
  );

  test('a busy queue database has its own code', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final manager = SyncQueueManager(db);

    final rows = await _remoteQueueFailures(() async {
      final count = await db.runWithInterceptor(
        manager.getWaitingCount,
        interceptor: _FailingSelect(
          SqliteException(extendedResultCode: 5, message: _privateSql),
        ),
      );
      expect(count, 0);
    });

    final row = rows.single;
    expect(row['p_error_code'], 'sync_queue_database_busy');
    expect(row['p_fields'], containsPair('sqliteResultCode', '5'));
    expect(row['p_fields'], containsPair('reason', 'sqlite_busy'));
    expect(row.toString(), isNot(contains(_privateSql)));
  });

  test('a closed queue database keeps the shared closed code', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final manager = SyncQueueManager(db);

    // The display reads (getStats, getPendingCount) trace a closed database
    // instead; every other queue access still reports it as a failure.
    final rows = await _remoteQueueFailures(() async {
      final count = await db.runWithInterceptor(
        manager.getWaitingCount,
        interceptor: _FailingSelect(
          StateError(
            "Can't re-open a database after closing it. Please create a new "
            'database connection and open that instead.',
          ),
        ),
      );
      expect(count, 0);
    });

    final row = rows.single;
    expect(row['p_error_code'], 'sync_database_closed');
    expect(row['p_fields'], containsPair('action', 'get_waiting_count'));
    expect(row['p_fields'], containsPair('reason', 'database_closed'));
  });

  test('a busy refusal on a dead-lettered row never throws', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final now = DateTime.utc(2026, 11, 14);
    final manager = SyncQueueManager(db, now: () => now, retryJitter: () => 0);
    final id = await manager.enqueue(
      entityType: 'message',
      entityId: 1,
      operation: SyncOperation.create,
    );
    await (db.update(db.syncQueue)..where((t) => t.id.equals(id))).write(
      const SyncQueueCompanion(retryCount: Value(SyncQueueManager.maxRetries)),
    );

    final rows = await _remoteQueueFailures(() async {
      expect(await manager.markNetworkFailed(id, 'server_busy'), isTrue);
    });

    expect(rows, isEmpty);
    final row = await db.select(db.syncQueue).getSingle();
    expect(row.retryCount, SyncQueueManager.maxRetries);
    expect(row.lastAttempt!.isAtSameMomentAs(now), isTrue);
  });
}
