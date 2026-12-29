// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/attachment_sync_service.dart';
import 'package:unboundchat/services/sync/remote_blob_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_pipeline/post_sync_hooks.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/services/sync/api_key_sync_service.dart';
import 'package:unboundchat/services/sync/settings_sync_service.dart';
import 'package:unboundchat/services/sync/sync_pipeline/settings_sync_outcome.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

class _MockSupabaseClient extends Mock implements SupabaseClient {}

class _RecordingSyncHealthMonitor extends SyncHealthMonitor {
  String? failureReason;

  @override
  void recordFailure({String? reason}) {
    failureReason = reason;
    super.recordFailure(reason: reason);
  }
}

class _Fixture {
  _Fixture({SupabaseClient? supabase})
    : db = createTestDatabase(),
      auth = MockSyncAuthService(),
      health = _RecordingSyncHealthMonitor(),
      state = SyncStateMachine(SentryService(analytics: AnalyticsService())) {
    when(() => auth.userId).thenReturn(null);
    when(() => auth.resetFailedDecryptionAttempts()).thenAnswer((_) async {});
    queue = SyncQueueManager(db);
    hooks = PostSyncHooks(
      db: db,
      supabase: supabase ?? _MockSupabaseClient(),
      timeouts: const SyncTimeouts(
        read: Duration(milliseconds: 5),
        write: Duration(milliseconds: 5),
      ),
      state: state,
      queueManager: queue,
      auth: auth,
      healthMonitor: health,
    );
  }

  final AppDatabase db;
  final MockSyncAuthService auth;
  final _RecordingSyncHealthMonitor health;
  final SyncStateMachine state;
  late final SyncQueueManager queue;
  late final PostSyncHooks hooks;

  Future<void> dispose() async {
    state.dispose();
    health.dispose();
    await db.close();
  }
}

SyncRunSummary _summary({
  int releasedHolds = 0,
  int cleanup = 0,
  int reminders = 0,
  int dependencies = 0,
  int pushed = 0,
  int pulled = 0,
  int conflicts = 0,
  List<SyncQuarantinedRow> quarantined = const [],
  String? writeBlockReason,
}) {
  return SyncRunSummary(
    releasedAttachmentHolds: releasedHolds,
    remoteCleanupPendingCount: cleanup,
    deviceReminderRetryCount: reminders,
    deferredDependencyCount: dependencies,
    totalPushed: pushed,
    totalPulled: pulled,
    quarantined: quarantined,
    totalConflicts: conflicts,
    writeBlockReason: writeBlockReason,
    pushDurationMs: 1,
    pullDurationMs: 2,
    attachmentDurationMs: 3,
    totalDurationMs: 6,
    writesAllowed: false,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const quarantined = [
    SyncQuarantinedRow(
      entityType: 'agent_run',
      syncRef: 'safe-ref',
      step: 'apply',
      summary: 'bad_row',
    ),
  ];
  test(
    'workspace label failure logs a type and stable code without text',
    () async {
      final fixture = _Fixture();
      addTearDown(fixture.dispose);
      final previousSettings = AppLogger.instance.settings;
      AppLogger.instance.updateSettings(
        const LogSettings(troubleshootingEnabled: true),
      );
      addTearDown(() => AppLogger.instance.updateSettings(previousSettings));
      const sentinel = 'private conversation lower_snake_case';
      when(() => fixture.auth.userId).thenThrow(StateError(sentinel));
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      await fixture.hooks.finalize(_summary());

      final trace = lines.singleWhere(
        (line) => line.contains('event=sync.workspace_label.trace'),
      );
      expect(trace, contains('errorType=StateError'));
      expect(trace, contains('errorCode='));
      expect(trace, isNot(contains(sentinel)));
      expect(trace, isNot(contains('Error:')));
    },
  );

  test(
    'cycle quarantine diagnostics cap rows and omit identifiers and content',
    () async {
      final fixture = _Fixture();
      addTearDown(fixture.dispose);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await fixture.hooks.finalize(
        _summary(
          quarantined: List.generate(
            8,
            (index) => SyncQuarantinedRow(
              entityType: 'message',
              syncRef: 'PRIVATE_id_$index',
              step: 'apply',
              summary: 'PRIVATE_content_$index',
            ),
          ),
        ),
      );
      final entries = lines
          .where((line) => line.contains('kind=quarantine_entry'))
          .toList();
      expect(entries, hasLength(5));
      for (final line in entries) {
        expect(line, contains('WARNING'));
        expect(line, contains('entityType=message'));
        expect(line, contains('step=apply'));
        expect(line, contains('errorCode=sync_pull_state_invalid'));
        expect(line, isNot(contains('PRIVATE_')));
        expect(line, isNot(contains('Ref=')));
      }
      final summary = lines.singleWhere(
        (line) => line.contains('kind=quarantine_summary'),
      );
      expect(summary, contains('quarantined=8'));
      expect(summary, contains('omitted=3'));
    },
  );

  for (final realtime in [false, true]) {
    for (final checkReason in [false, true]) {
      // A full cycle observes disabled device sync instead (tested below).
      final reason = realtime ? 'device_sync_disabled' : 'no_encryption_key';
      test(
        'blocked callback diagnosis realtime=$realtime reason=$checkReason',
        () async {
          final fixture = _Fixture();
          addTearDown(fixture.dispose);
          fixture.hooks.setOnSyncComplete(() async {
            throw SettingsSyncIncomplete(
              SettingsSyncResult.withApiKeys(
                outcome: ApiKeyPushResult.blocked,
                blockedReason: reason,
              ),
            );
          });
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          if (realtime) {
            await fixture.hooks.runCallbackForRealtime();
          } else {
            await fixture.hooks.finalize(_summary());
          }
          final callback = lines.singleWhere(
            (line) => line.contains('event=sync.post_sync_callback.degraded'),
          );
          expect(
            callback,
            contains(
              checkReason
                  ? 'apiKeyBlockedReason=$reason'
                  : 'errorCode=sync_settings_state_invalid',
            ),
          );
        },
      );
    }
  }

  test('settings blocked only by disabled device sync is observed, not '
      'quarantined', () async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    fixture.hooks.setOnSyncComplete(() async {
      throw SettingsSyncIncomplete(
        SettingsSyncResult.withApiKeys(
          outcome: ApiKeyPushResult.blocked,
          blockedReason: 'device_sync_disabled',
        ),
      );
    });
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);

    final result = await fixture.hooks.finalize(_summary());

    expect(result.quarantined, isEmpty);
    expect(result.isDegraded, isFalse);
    expect(fixture.state.currentStatus.reason, SyncStatusReason.complete);
    expect(fixture.state.currentStatus.lastSyncTime, isNotNull);
    final observed = lines.singleWhere(
      (line) => line.contains('event=sync.sync_setting.observed'),
    );
    expect(observed, contains('apiKeyBlockedReason=device_sync_disabled'));
    expect(observed, contains('setting=device_sync'));
    expect(
      lines.where(
        (line) =>
            line.contains('event=sync.post_sync_callback.degraded') ||
            line.contains('kind=quarantine_entry'),
      ),
      isEmpty,
    );
  });

  final settingsShortfalls = {
    'upload failure': SettingsSyncResult.failure('PRIVATE_settings_upload'),
    'other block': SettingsSyncResult.withApiKeys(
      outcome: ApiKeyPushResult.blocked,
      blockedReason: 'no_encryption_key',
    ),
    'unknown key outcome': SettingsSyncResult.withApiKeys(
      outcome: ApiKeyPushResult.unknown,
    ),
    'disabled device sync with upload failure': SettingsSyncResult.failure(
      'PRIVATE_settings_upload',
      apiKeyResult: ApiKeyPushResult.blocked,
      apiKeyBlockedReason: 'device_sync_disabled',
    ),
  };
  for (final MapEntry(key: name, value: shortfall)
      in settingsShortfalls.entries) {
    test('settings $name still adds the quarantine row', () async {
      final fixture = _Fixture();
      addTearDown(fixture.dispose);
      fixture.hooks.setOnSyncComplete(() async {
        throw SettingsSyncIncomplete(shortfall);
      });
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      final result = await fixture.hooks.finalize(_summary());

      expect(result.quarantined.single.entityType, 'settings');
      expect(
        fixture.state.currentStatus.reason,
        SyncStatusReason.quarantinedItems,
      );
      expect(
        lines.where(
          (line) => line.contains('event=sync.post_sync_callback.degraded'),
        ),
        hasLength(1),
      );
      expect(
        lines.any((line) => line.contains('event=sync.sync_setting.observed')),
        isFalse,
      );
    });
  }

  test('cycle audit reports released attachment holds', () async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await fixture.hooks.finalize(_summary(releasedHolds: 37));
    expect(
      lines.any(
        (line) =>
            line.contains('event=sync.cycle.ok') &&
            line.contains('releasedAttachmentHolds=37'),
      ),
      isTrue,
    );
  });

  for (final failure in SyncOwnershipFailure.values) {
    test(
      'ownership $failure blocks an interrupted cycle without health failure',
      () {
        final fixture = _Fixture();
        addTearDown(fixture.dispose);
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final error = SyncOwnershipException(failure);

        final result = fixture.hooks.finalizeError(error, StackTrace.current);

        expect(result.success, isFalse);
        expect(result.reason, SyncStatusReason.pendingRetry);
        expect(fixture.health.failureReason, isNull);
        expect(
          lines.singleWhere(
            (line) => line.contains('event=sync.cycle.blocked '),
          ),
          contains('errorCode=${error.errorCode}'),
        );
        expect(
          lines.where((line) => line.contains('event=sync.cycle.failed ')),
          isEmpty,
        );
      },
    );
  }

  for (final reason in [
    SyncStatusReason.encryptionUpgradeBlocked,
    SyncStatusReason.aadUpgradeBlocked,
  ]) {
    test('encryption $reason is a blocked cycle', () {
      final fixture = _Fixture();
      addTearDown(fixture.dispose);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = fixture.hooks.finalizeError(
        SyncReasonException(reason),
        StackTrace.current,
      );
      expect(result.reason, reason);
      expect(fixture.health.failureReason, isNull);
      expect(
        lines.singleWhere((line) => line.contains('event=sync.cycle.blocked ')),
        contains('errorCode=${reason.code}'),
      );
    });
  }

  test('hard failure cycle receipt retains attachment time', () async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    fixture.hooks.finalizeError(
      StateError('PRIVATE'),
      StackTrace.current,
      attachmentDurationMs: 47,
    );
    final failure = lines.singleWhere(
      (line) => line.contains('event=sync.cycle.failed'),
    );
    expect(failure, contains('attachMs=47'));
    expect(failure, isNot(contains('PRIVATE')));
  });

  for (final failure in <Object>[
    TimeoutException('PRIVATE'),
    BoundedRemoteTimeout(
      eventId: LogEvents.syncPullTimedOut.id,
      budget: const Duration(seconds: 1),
      cause: TimeoutException('PRIVATE'),
    ),
    RemoteBlobStoreException.typed(
      'PRIVATE',
      subtype: RemoteBlobStoreFailureSubtype.signTimeout,
      isRetriable: true,
    ),
  ]) {
    test(
      'cycle preserves an unknown timeout from ${failure.runtimeType}',
      () async {
        final fixture = _Fixture();
        addTearDown(fixture.dispose);
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final result = fixture.hooks.finalizeError(
          failure,
          StackTrace.current,
          attachmentDurationMs: 47,
        );
        expect(result.success, isFalse);
        expect(fixture.state.currentStatus.state, SyncState.error);
        final receipt = lines.singleWhere(
          (line) => line.contains('event=sync.cycle.timed_out'),
        );
        expect(receipt, contains('attachMs=47'));
        expect(receipt, contains('retryState=outcome_unknown'));
        expect(lines.join(), isNot(contains('event=sync.cycle.failed')));
        expect(lines.join(), isNot(contains('PRIVATE')));
      },
    );
  }

  for (final entry in <(String, Object, bool, String, String)>[
    (
      'network loss',
      const SocketException('private', osError: OSError('private', 101)),
      true,
      'network_unavailable',
      'network_unavailable',
    ),
    (
      'HTTP refusal with a nested transport cause',
      DioException(
        requestOptions: RequestOptions(),
        type: DioExceptionType.badResponse,
        response: Response(requestOptions: RequestOptions(), statusCode: 503),
        error: const SocketException(
          'private',
          osError: OSError('private', 101),
        ),
      ),
      false,
      'provider_service_unavailable',
      'http_server_error',
    ),
    (
      'server refusal',
      const PostgrestException(message: 'private', code: '500'),
      false,
      'remote_database_rejected',
      'remote_database_rejected',
    ),
    (
      'auth refusal',
      const AuthException('private', statusCode: '401'),
      false,
      'auth_failed',
      'auth_rejected',
    ),
    (
      'unknown',
      Exception('network is unreachable'),
      false,
      'unknown_sync',
      'unclassified_exception',
    ),
  ]) {
    test('typed pull failure ${entry.$1} preserves cycle receipt', () {
      final fixture = _Fixture();
      addTearDown(fixture.dispose);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      fixture.hooks.finalizeError(entry.$2, StackTrace.current);
      expect(
        fixture.state.currentStatus.state,
        entry.$3 ? SyncState.offline : SyncState.error,
        reason: 'typed network loss must use offline status',
      );
      expect(
        fixture.state.currentStatus.reason,
        entry.$3
            ? SyncStatusReason.networkErrorWillRetry
            : SyncStatusReason.fullSyncFailed,
      );
      final receipt = lines.singleWhere(
        (line) => line.contains('event=sync.cycle.failed'),
      );
      expect(receipt, contains('ERROR'));
      expect(receipt, contains('errorCode=${entry.$4}'));
      expect(receipt, contains('reason=${entry.$5}'));
    });
  }

  test('known blob DNS loss is offline with a linked local status', () async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final error = RemoteBlobStoreException.fromDownloadError(
      const SocketException('Failed host lookup: PRIVATE_HOST'),
    );
    fixture.hooks.finalizeError(error, StackTrace.current, runId: 'mvkm2zje12');
    expect(fixture.state.currentStatus.state, SyncState.offline);
    expect(lines.any((s) => s.contains('retryState=on_resume')), isTrue);
    expect(lines.join(), isNot(contains('PRIVATE_HOST')));
  });

  for (final timeout in [false, true]) {
    test(
      'wrapped attachment cause preserves classification; timeout=$timeout',
      () async {
        final fixture = _Fixture();
        addTearDown(fixture.dispose);
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final cause = timeout
            ? RemoteBlobStoreException.typed(
                'PRIVATE',
                subtype: RemoteBlobStoreFailureSubtype.signTimeout,
                isRetriable: true,
              )
            : RemoteBlobStoreException.fromDownloadError(
                const SocketException('Failed host lookup: PRIVATE_HOST'),
              );
        final wrapper = AttachmentSyncFailure('attachment', cause: cause);
        final stack = StackTrace.fromString('attachment-causal-stack');
        final result = fixture.hooks.finalizeError(wrapper, stack);
        expect(result.cause, same(wrapper));
        expect(
          fixture.state.currentStatus.diagnosticFailureRef,
          cause.sourceFailureRef,
        );
        expect(
          fixture.state.currentStatus.state,
          timeout ? SyncState.error : SyncState.offline,
        );
        expect(
          lines.join(),
          contains(
            timeout
                ? 'event=sync.cycle.timed_out'
                : 'event=sync.cycle.degraded',
          ),
        );
        expect(
          lines.join(),
          contains(
            timeout ? 'retryState=outcome_unknown' : 'retryState=on_resume',
          ),
        );
        expect(
          lines.join(),
          contains('sourceFailureRef=${cause.sourceFailureRef}'),
        );
        expect(lines.join(), isNot(contains('PRIVATE')));
      },
    );
  }

  for (final block in [
    SyncBlockReason.changeHorizonUnavailable,
    SyncBlockReason.writesPaused,
  ]) {
    test(
      'retryable block retains incomplete status with empty queue: $block',
      () async {
        final fixture = _Fixture();
        addTearDown(fixture.dispose);
        final lastSync = DateTime.utc(2026, 1, 1);
        fixture.state.setStatus(
          SyncStatus(state: SyncState.syncing, lastSyncTime: lastSync),
        );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final result = await fixture.hooks.finalize(
          _summary(writeBlockReason: block),
        );
        expect(result.success, isFalse);
        final status = fixture.state.currentStatus;
        expect(status.state, SyncState.offline);
        expect(status.reason, result.reason);
        expect(status.reason, isNot(SyncStatusReason.complete));
        expect(status.progress, 0);
        expect(status.lastSyncTime, lastSync);
        expect(status.errorMessage, block);
        expect(lines.join(), contains('event=sync.cycle.blocked'));
        expect(fixture.health.getSnapshot().consecutiveFailures, 0);
      },
    );
  }

  test('server cleanup alone is a clean cycle', () async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    final result = await fixture.hooks.finalize(_summary(cleanup: 3));
    expect(result.success, isTrue);
    expect(result.remainingPendingCount, 0);
    expect(fixture.state.currentStatus.state, SyncState.idle);
    expect(fixture.state.currentStatus.pendingChanges, 0);
    expect(fixture.health.getSnapshot().consecutiveFailures, 0);
  });

  test('server cleanup is excluded from two waiting local changes', () async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    for (final id in [41, 42]) {
      await insertTestSyncQueueItem(
        fixture.db,
        entityType: 'folder',
        entityId: id,
      );
    }
    final result = await fixture.hooks.finalize(_summary(cleanup: 3));
    expect(result.remainingPendingCount, 2);
    expect(fixture.state.currentStatus.pendingChanges, 2);
    expect(fixture.state.currentStatus.state, SyncState.idle);
    expect(result.reason, SyncStatusReason.pendingRetry);
  });

  test(
    'reminders and dependencies keep retry semantics without claiming offline',
    () async {
      final fixture = _Fixture();
      addTearDown(fixture.dispose);
      final result = await fixture.hooks.finalize(
        _summary(cleanup: 3, reminders: 1, dependencies: 2),
      );
      expect(result.success, isFalse);
      expect(result.remainingPendingCount, 3);
      expect(result.remainingWork.localChanges, 0);
      expect(result.remainingWork.serverCleanup, 3);
      expect(result.remainingWork.reminderRetries, 1);
      expect(result.remainingWork.deferredDependencies, 2);
      expect(result.reason, SyncStatusReason.pendingDependencies);
      expect(fixture.state.currentStatus.state, SyncState.idle);
    },
  );

  test('quarantine-only keeps the Cloud Sync warning', () async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    final result = await fixture.hooks.finalize(
      _summary(pulled: 5, quarantined: quarantined),
    );
    expect(result.isDegraded, isTrue);
    expect(result.pulledCount, 5);
    expect(fixture.state.currentStatus.state, SyncState.error);
    expect(
      fixture.state.currentStatus.reason,
      SyncStatusReason.quarantinedItems,
    );
    expect(fixture.state.currentStatus.isQuarantineOnly, isTrue);
    expect(fixture.health.getSnapshot().consecutiveFailures, 1);
  });

  test(
    'quarantine with pending uploads is not a quarantine-only retry',
    () async {
      final fixture = _Fixture();
      addTearDown(fixture.dispose);
      await insertTestSyncQueueItem(
        fixture.db,
        entityType: 'folder',
        entityId: 41,
      );
      final result = await fixture.hooks.finalize(
        _summary(quarantined: quarantined),
      );
      expect(result.isDegraded, isTrue);
      expect(result.remainingPendingCount, 1);
      expect(fixture.state.currentStatus.isQuarantineOnly, isFalse);
    },
  );

  test('quarantine does not hide another retryable write block', () async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    final result = await fixture.hooks.finalize(
      _summary(
        quarantined: quarantined,
        writeBlockReason: SyncBlockReason.writesPaused,
      ),
    );
    expect(result.success, isTrue);
    expect(result.isDegraded, isTrue);
    expect(result.reason, SyncStatusReason.quarantinedItems);
    expect(
      fixture.state.currentStatus.errorMessage,
      SyncBlockReason.writesPaused,
    );
    expect(result.quarantined, quarantined);
    expect(fixture.state.currentStatus.isQuarantineOnly, isFalse);
    expect(fixture.health.getSnapshot().consecutiveFailures, 1);
  });
  test(
    'profile update timeout still completes finalization',
    () async {
      final adapter = FakeSupabaseAdapter(
        FakeSyncServer.entitled().newClient(userId: 'profile-user'),
      );
      final fixture = _Fixture(supabase: adapter);
      addTearDown(fixture.dispose);
      when(() => fixture.auth.userId).thenReturn('profile-user');
      adapter.beforeUpdate = (table) => Completer<void>().future;
      fixture.state.acquireLock();
      final result = await (() async {
        try {
          return await fixture.hooks.finalize(
            const SyncRunSummary(
              totalPushed: 0,
              totalPulled: 0,
              totalConflicts: 0,
              writeBlockReason: null,
              pushDurationMs: 0,
              pullDurationMs: 0,
              attachmentDurationMs: 0,
              totalDurationMs: 0,
            ),
          );
        } finally {
          fixture.state.releaseLock();
        }
      })().timeout(const Duration(seconds: 2));
      expect(result.success, isTrue);
      expect(fixture.state.isSyncing, isFalse);
    },
    timeout: const Timeout(Duration(seconds: 3)),
  );

  test(
    'retry-exhausted queue work finalizes as pendingRetry failure',
    () async {
      final fixture = _Fixture();
      addTearDown(fixture.dispose);
      await insertTestSyncQueueItem(
        fixture.db,
        entityType: 'folder',
        entityId: 41,
        retryCount: SyncQueueManager.maxRetries,
        lastAttempt: DateTime.now(),
      );
      final publishedStatus = fixture.state.statusStream.first;

      final result = await fixture.hooks.finalize(
        _summary(pushed: 7, pulled: 5, conflicts: 2),
      );
      final status = await publishedStatus;

      expect(result.success, isFalse);
      expect(result.reason, SyncStatusReason.pendingRetry);
      expect(result.error, SyncStatusReason.pendingRetry.code);
      expect(result.remainingPendingCount, 1);
      expect(result.pushedCount, 7);
      expect(result.pulledCount, 5);
      expect(result.conflictCount, 2);
      expect(status.state, SyncState.idle);
      expect(status.reason, SyncStatusReason.pendingRetry);
      expect(status.pendingChanges, 1);
      expect(
        fixture.health.failureReason,
        '1 client sync obligations remain pending',
      );
      expect(fixture.health.getSnapshot().consecutiveFailures, 1);
    },
  );

  test('end audit orphan finalizes as pendingRetry failure', () async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    final conversation = await insertTestConversation(fixture.db);
    await (fixture.db.update(fixture.db.conversations)
          ..where((row) => row.id.equals(conversation.id)))
        .write(const ConversationsCompanion(pendingSync: Value(true)));

    final result = await fixture.hooks.finalize(_summary());

    expect(result.success, isFalse);
    expect(result.reason, SyncStatusReason.pendingRetry);
    expect(result.error, SyncStatusReason.pendingRetry.code);
    expect(result.remainingPendingCount, 1);
    expect(await fixture.queue.getPendingCount(), 1);
    expect(fixture.state.currentStatus.state, SyncState.idle);
    expect(fixture.health.getSnapshot().consecutiveFailures, 1);
  });

  test(
    'end audit leaves a dead letter intact until the user resets it',
    () async {
      final fixture = _Fixture();
      addTearDown(fixture.dispose);
      final conversation = await insertTestConversation(fixture.db);
      await (fixture.db.update(fixture.db.conversations)
            ..where((row) => row.id.equals(conversation.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await insertTestSyncQueueItem(
        fixture.db,
        entityType: 'conversation',
        entityId: conversation.id,
        retryCount: SyncQueueManager.maxRetries,
        lastAttempt: DateTime.now(),
      );

      final result = await fixture.hooks.finalize(_summary());

      expect(result.reason, SyncStatusReason.pendingRetry);
      final deadLetters = await fixture.queue.getFailedOperations();
      expect(deadLetters, hasLength(1));
      expect(deadLetters.single.entityId, conversation.id);
      expect(await fixture.queue.getPendingOperations(), isEmpty);

      await fixture.queue.resetFailedOperations();

      expect(await fixture.queue.getFailedOperations(), isEmpty);
      final eligible = await fixture.queue.getPendingOperations();
      expect(eligible, hasLength(1));
      expect(eligible.single.entityId, conversation.id);
    },
  );

  test('scheduled cleanup lets the audit requeue old pending work', () async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    final conversation = await insertTestConversation(fixture.db);
    await (fixture.db.update(fixture.db.conversations)
          ..where((row) => row.id.equals(conversation.id)))
        .write(const ConversationsCompanion(pendingSync: Value(true)));
    await insertTestSyncQueueItem(
      fixture.db,
      entityType: 'conversation',
      entityId: conversation.id,
      retryCount: SyncQueueManager.maxRetries,
      lastAttempt: DateTime.now().subtract(const Duration(days: 31)),
    );

    final result = await fixture.hooks.finalize(_summary());

    expect(result.reason, SyncStatusReason.pendingRetry);
    expect(await fixture.queue.getFailedOperations(), isEmpty);
    final eligible = await fixture.queue.getPendingOperations();
    expect(eligible, hasLength(1));
    expect(eligible.single.entityId, conversation.id);
  });

  test('clean empty queue preserves successful finalization', () async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);

    final result = await fixture.hooks.finalize(
      _summary(pushed: 3, pulled: 0, conflicts: 1),
    );

    expect(result.success, isTrue);
    expect(result.reason, isNull);
    expect(result.error, isNull);
    expect(result.remainingPendingCount, 0);
    expect(result.pushedCount, 3);
    expect(result.pulledCount, 0);
    expect(result.conflictCount, 1);
    expect(fixture.state.currentStatus.state, SyncState.idle);
    expect(fixture.state.currentStatus.reason, SyncStatusReason.complete);
    expect(fixture.health.getSnapshot().lastSuccessfulSync, isNotNull);
  });
}
