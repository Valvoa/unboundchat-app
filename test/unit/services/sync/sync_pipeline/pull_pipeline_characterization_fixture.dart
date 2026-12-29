// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_log.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/pull_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_types.dart';

import '../../../../helpers/fake_supabase_adapter.dart';
import '../../../../helpers/fake_sync_server.dart';
import '../../../../helpers/mock_services.dart';
import '../../../../helpers/service_failure_logs.dart';
import '../../../../helpers/test_database.dart';

/// Test setup around the public pipeline, using the shared server and mocks.
/// This is not a substitute for any production interface.
class PullCharacterizationFixture {
  static const user = 'pull-characterization-user';
  static final epoch = DateTime.utc(2026, 8, 1, 12);
  final db = createTestDatabase();
  final encryption = MockSyncEncryptionService();
  final payloads = <String, Map<String, dynamic>>{};
  late final FakeSupabaseAdapter adapter;
  late final CursorManager cursors;
  late final SyncStateMachine state;
  late final PullPipeline pipeline;
  late final List<String> logs;
  late final LogSettings previousSettings;
  DateTime now = epoch;

  static void registerFallbacks() {
    registerFallbackValue(
      EncryptedSyncData(encryptedContent: 'fallback', nonce: 'fallback'),
    );
    registerFallbackValue(
      SyncCiphertextContext(
        ownerUserId: user,
        recordType: 'sync_conversations',
        recordId: 'fallback',
        revision: 1,
      ),
    );
  }

  Future<void> initialize(String entity) async {
    final server = FakeSyncServer.entitled(now: () => now);
    adapter = FakeSupabaseAdapter(server.newClient(userId: user));
    // Pin the shipped timestamp/overlap fallback, independently of wall time.
    adapter.beforeSyncChangeHorizon = () async {
      throw FakeRpcUnavailableException('horizon unavailable');
    };
    final auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn(user);
    Future<Map<String, dynamic>> decrypt(Invocation invocation) async {
      final encrypted =
          invocation.positionalArguments.first as EncryptedSyncData;
      return payloads[encrypted.encryptedContent] ??
          fail('Unexpected ciphertext: ${encrypted.encryptedContent}');
    }

    when(
      () =>
          encryption.decryptConversation(any(), context: any(named: 'context')),
    ).thenAnswer(decrypt);
    when(
      () => encryption.decryptMessage(any(), context: any(named: 'context')),
    ).thenAnswer(decrypt);
    when(
      () => encryption.decryptFolder(any(), context: any(named: 'context')),
    ).thenAnswer(decrypt);
    state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
    cursors = CursorManager(db);
    pipeline = PullPipeline(
      db: db,
      encryption: encryption,
      auth: auth,
      queueManager: SyncQueueManager(db),
      supabase: adapter,
      cursors: cursors,
      state: state,
    );
    await cursors.setLastSync(entity, epoch);
    previousSettings = AppLogger.instance.settings;
    AppLogger.instance.updateSettings(
      const LogSettings(troubleshootingEnabled: true),
    );
    logs = captureServiceFailureLogs();
    addTearDown(() async {
      AppLogger.instance.clearSessionSink();
      AppLogger.instance.updateSettings(previousSettings);
      state.dispose();
      await (adapter.auth as dynamic).dispose();
      await db.close();
    });
  }

  Future<void> seed(
    String table,
    String id,
    int seconds,
    Map<String, dynamic> payload, {
    String? parent,
    Map<String, dynamic> columns = const {},
  }) async {
    now = epoch.add(Duration(seconds: seconds));
    final ciphertext = '$table-$id-$seconds';
    payloads[ciphertext] = payload;
    await adapter.from(table).upsert({
      'user_id': user,
      'sync_id': id,
      'encrypted_data': ciphertext,
      'nonce': 'nonce',
      'conversation_sync_id': ?parent,
      ...columns,
    });
  }

  void expectEvent(String name, Map<String, Object> fields, {int count = 1}) {
    final matches = logs
        .where((line) => line.contains('event=$name '))
        .where(
          (line) => fields.entries.every(
            (entry) => RegExp(
              '(?:^| )${RegExp.escape(entry.key)}=${RegExp.escape('${entry.value}')}(?: |\$)',
            ).hasMatch(line),
          ),
        );
    expect(matches, hasLength(count), reason: logs.join('\n'));
  }

  Future<void> expectMixedWindow(
    SyncResult result, {
    required String entity,
    required String step,
    required int total,
  }) async {
    expect(result.success, isTrue, reason: result.error);
    expect(result.isDegraded, isTrue);
    expect(result.conflictCount, 0);
    expect(result.pulledCount, entity == 'cost_event' ? 2 : 3);
    expect(result.quarantined, hasLength(1));
    final bad = result.quarantined.single;
    expect(bad.entityType, entity);
    expect(bad.syncRef, SyncLog.ref('bad'));
    expect(bad.step, step);
    expect(bad.serverUpdatedAt, epoch.add(const Duration(seconds: 20)));
    expect(bad.summary, isNotEmpty);
    // The candidate is one microsecond below the failed row. Drift stores
    // timestamps at second precision; assert both the candidate event and
    // the persisted value that the next pipeline instance will actually read.
    final persisted = epoch.add(const Duration(seconds: 19));
    final cursor = await CursorManager(db).getCursor(entity);
    expect(cursor.version, 1);
    expect(cursor.changeSeq, isNull);
    expect(cursor.legacyUpdatedAt!.toUtc(), persisted);
    expect((await cursors.getLastSync(entity))!.toUtc(), persisted);
    expectEvent('sync.entity_pull.trace', {
      'entityType': entity,
      'phase': 'query',
      'mode': entity == 'cost_event' ? 'timestamp' : 'overlap',
      'cursorMs': epoch.millisecondsSinceEpoch,
    });
    expectEvent('sync.entity_pull.trace', {
      'entityType': entity,
      'phase': 'complete',
      if (entity == 'cost_event') 'pulled': total else 'total': total,
    });
    expectEvent('sync.pull.degraded', {
      'entityType': entity,
      'reason': 'row_quarantined',
      'step': step,
      'errorCode': entity == 'cost_event'
          ? 'operation_invalid_format'
          : 'unknown_sync',
      'errorRuntimeType': entity == 'cost_event'
          ? 'FormatException'
          : 'ApplicationError',
    });
    expectEvent('sync.cursor_advance.trace', {
      'entityType': entity,
      'cursorKind': 'timestamp',
      'reason': 'advance',
      'nextTimestampMs':
          epoch.add(const Duration(seconds: 20)).millisecondsSinceEpoch - 1,
    });
    expect(logs.join('\n'), isNot(contains('private-canary')));
  }
}
