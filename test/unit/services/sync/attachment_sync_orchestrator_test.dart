// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, Value;
import 'package:drift/native.dart';
import 'package:unboundchat/core/database/tables.dart' show SyncOperation;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/sync/attachment_sync_operation.dart';
import 'package:unboundchat/services/sync/auth_departure_coordinator.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/sync/attachment_sync_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_pipeline/attachment_sync_orchestrator.dart';
import 'package:unboundchat/services/sync/sync_pipeline/pull_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/realtime_subscription.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_progress_reporter.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/fake_upower_bus.dart';
import '../../../helpers/test_database.dart';
import 'held_attachment_sql.dart';

class _MockAppDatabase extends Mock implements AppDatabase {}

class _MockSyncAuthService extends Mock implements SyncAuthService {}

class _MockSyncEncryptionService extends Mock
    implements SyncEncryptionService {}

class _MockBatteryService extends Mock implements BatteryService {}

class _MockRealtimeSubscription extends Mock implements RealtimeSubscription {}

class _MockPullPipeline extends Mock implements PullPipeline {}

class _MockAttachmentSyncService extends Mock
    implements AttachmentSyncService {}

class _MockSyncProgressReporter extends Mock implements SyncProgressReporter {}

class _HeldSelect extends QueryInterceptor {
  _HeldSelect(this.table);

  final String table;
  bool armed = false;
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (armed && statement.contains(table) && !started.isCompleted) {
      started.complete();
      await release.future;
    }
    return rows;
  }
}

void main() {
  test(
    'retired attachment bookmark mirror cannot insert into its queue',
    () async {
      final held = _HeldSelect('sync_queue');
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(held),
      );
      addTearDown(db.close);
      final server = FakeSyncServer.entitled();
      final adapter = FakeSupabaseAdapter(server.newClient(userId: 'owner'));
      addTearDown(() async => (adapter.auth as dynamic).dispose());
      String? owner = 'owner';
      final auth = _MockSyncAuthService();
      when(() => auth.userId).thenReturn('owner');
      final state = SyncStateMachine(
        SentryService(analytics: AnalyticsService()),
      );
      addTearDown(state.dispose);
      final queue = SyncQueueManager(db);
      final pull = PullPipeline(
        db: db,
        encryption: _MockSyncEncryptionService(),
        auth: auth,
        queueManager: queue,
        supabase: adapter,
        ownershipGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('owner'),
          currentSupabaseUserId: () => owner,
        ),
        cursors: CursorManager(db),
        state: state,
      );
      await db
          .into(db.conversationPreferences)
          .insert(
            ConversationPreferencesCompanion.insert(
              identity: '["conversation","parent"]',
              syncId: 'preference',
              isBookmarked: true,
              editedAtMicros: 1,
            ),
          );
      held.armed = true;
      final rejected = expectLater(
        pull.createLocalConversation('parent', {'title': 'parent'}, 1),
        throwsA(isA<SyncOwnershipException>()),
      );
      try {
        await held.started.future.timeout(const Duration(seconds: 5));
        owner = null;
        held.release.complete();
      } finally {
        if (!held.release.isCompleted) held.release.complete();
        await rejected;
      }
      expect(await db.select(db.syncQueue).get(), isEmpty);
      final parent = await db.select(db.conversations).getSingle();
      expect(parent.pendingSync, isFalse);
      await queue.enqueue(
        entityType: 'conversation',
        entityId: parent.id,
        syncId: 'parent',
        operation: SyncOperation.update,
      );
      expect((await queue.getPendingOperations()).single.syncId, 'parent');
    },
  );

  for (final (table, retire) in [
    ('conversations', true),
    ('messages', true),
    ('citations', true),
    ('conversations', false),
    ('citations', false),
  ]) {
    test(
      'targeted parent $table mutation settles before departure or rolls back, retire=$retire',
      () async {
        final held = HeldAttachmentSql('INSERT INTO "$table"');
        final db = AppDatabase.forTesting(
          NativeDatabase.memory().interceptWith(held),
        );
        addTearDown(db.close);
        final server = FakeSyncServer.entitled();
        final client = server.newClient(userId: 'owner');
        final adapter = FakeSupabaseAdapter(client);
        addTearDown(() async => (adapter.auth as dynamic).dispose());
        await client.push(
          type: SyncEntityType.conversation,
          batch: [
            EncryptedRow(syncId: 'parent', encryptedContent: 'c', nonce: 'n'),
          ],
        );
        await client.push(
          type: SyncEntityType.message,
          batch: [
            EncryptedRow(
              syncId: 'child',
              encryptedContent: 'm',
              nonce: 'n',
              parentSyncId: 'parent',
            ),
          ],
        );
        final auth = _MockSyncAuthService();
        when(() => auth.userId).thenReturn('owner');
        final encryption = _MockSyncEncryptionService();
        when(
          () => encryption.decryptConversation(
            any(),
            context: any(named: 'context'),
          ),
        ).thenAnswer((_) async => {'title': 'Recovered'});
        when(
          () =>
              encryption.decryptMessage(any(), context: any(named: 'context')),
        ).thenAnswer(
          (_) async => {
            'role': 'assistant',
            'content': 'Recovered',
            if (table != 'messages')
              'citations': [
                {'url': 'https://example.test', 'title': 'citation'},
              ],
          },
        );
        final state = SyncStateMachine(
          SentryService(analytics: AnalyticsService()),
        );
        addTearDown(state.dispose);
        final queue = SyncQueueManager(db);
        final pull = PullPipeline(
          db: db,
          encryption: encryption,
          auth: auth,
          queueManager: queue,
          supabase: adapter,
          cursors: CursorManager(db),
          state: state,
        );
        final attachment = _MockAttachmentSyncService();
        AttachmentSyncOrchestrator(
          db: db,
          supabase: adapter,
          auth: auth,
          encryption: encryption,
          batteryService: _MockBatteryService(),
          realtime: _MockRealtimeSubscription(),
          pull: pull,
          attachmentSyncService: attachment,
        );
        final recover =
            verify(
                  () => attachment.onFetchMissingMessages = captureAny(),
                ).captured.single
                as Future<void> Function(Set<String>);
        held.armed = true;
        final operation = AttachmentSyncOperation(() => true, 'parent-sql');
        final workSettled = Completer<void>();
        final phase = operation.run(() async {
          try {
            await recover({'child'});
          } finally {
            workSettled.complete();
          }
        });
        final verdict = retire
            ? expectLater(
                phase,
                throwsA(same(AttachmentSyncOperation.cancelled)),
              )
            : phase;
        try {
          await held.entered.future.timeout(const Duration(seconds: 5));
          if (retire) {
            await operation.stop();
            await verdict;
            expect(workSettled.isCompleted, isFalse);
          }
        } finally {
          held.release.complete();
          await verdict;
          await workSettled.future;
        }

        final parents = await db.select(db.conversations).get();
        final messages = await db.select(db.messages).get();
        final citations = await db.select(db.citations).get();
        if (retire) {
          expect(parents, hasLength(table == 'conversations' ? 0 : 1));
          expect(messages, isEmpty);
          expect(citations, isEmpty);
          expect(held.rollbacks, greaterThan(0));
        } else {
          expect(parents.single.syncId, 'parent');
          expect(messages.single.syncId, 'child');
          expect(citations.single.messageId, messages.single.id);
          await operation.stop();
          expect(await db.select(db.messages).get(), messages);
        }
        if (retire) expect(held.dispatchedInsideTransaction, isTrue);
        expect(await queue.getPendingOperations(), isEmpty);
      },
    );
  }

  test('low battery is an allowed attachment skip during departure', () async {
    final auth = _MockSyncAuthService();
    when(() => auth.userId).thenReturn('owner');
    final battery = _MockBatteryService();
    when(() => battery.lastKnownInfo).thenReturn(const BatteryInfo(level: 5));
    final attachment = _MockAttachmentSyncService();
    final orchestrator = AttachmentSyncOrchestrator(
      db: _MockAppDatabase(),
      supabase: SupabaseClient('https://example.supabase.co', 'test'),
      auth: auth,
      encryption: _MockSyncEncryptionService(),
      batteryService: battery,
      realtime: _MockRealtimeSubscription(),
      pull: _MockPullPipeline(),
      attachmentSyncService: attachment,
      ownerCanTransfer: () => false,
    )..setEnabled(true);

    final full = await orchestrator.runForFullSync(
      pulledItems: 0,
      progress: _MockSyncProgressReporter(),
    );
    final realtime = await orchestrator.runForRealtime();
    expect(full.state, AttachmentCycleState.skipped);
    expect(realtime.state, AttachmentCycleState.skipped);
    full.requireSuccessful();
    realtime.requireSuccessful();
    verifyNever(() => attachment.syncAttachments());
  });

  group('Sync Now lifts only the battery gate for its own call', () {
    late _MockAttachmentSyncService attachment;
    late _MockSyncProgressReporter progress;
    late List<String> logs;

    AttachmentSyncOrchestrator build(
      BatteryInfo info, {
      bool enabled = true,
      AttachmentSyncResult? result,
      BatteryService? service,
    }) {
      logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final battery = _MockBatteryService();
      when(() => battery.lastKnownInfo).thenReturn(info);
      attachment = _MockAttachmentSyncService();
      when(() => attachment.releasedDownloadHolds).thenReturn(0);
      when(() => attachment.downloadQuarantine).thenReturn(const []);
      when(
        () => attachment.syncAttachments(
          onProgress: any(named: 'onProgress'),
          allowUploads: any(named: 'allowUploads'),
          runId: any(named: 'runId'),
        ),
      ).thenAnswer(
        (_) async =>
            result ??
            AttachmentSyncResult.success(uploadedCount: 1, downloadedCount: 1),
      );
      progress = _MockSyncProgressReporter();
      when(() => progress.pendingAttachments).thenReturn(2);
      when(
        () => progress.startAttachmentPhase(
          allowUploads: any(named: 'allowUploads'),
        ),
      ).thenAnswer((_) async {});
      return AttachmentSyncOrchestrator(
        db: _MockAppDatabase(),
        supabase: SupabaseClient('https://example.supabase.co', 'test'),
        auth: _MockSyncAuthService(),
        encryption: _MockSyncEncryptionService(),
        batteryService: service ?? battery,
        realtime: _MockRealtimeSubscription(),
        pull: _MockPullPipeline(),
        attachmentSyncService: attachment,
      )..setEnabled(enabled);
    }

    Future<AttachmentCycleResult> run(
      AttachmentSyncOrchestrator orchestrator, {
      required bool userRequested,
    }) => orchestrator.runForFullSync(
      pulledItems: 0,
      progress: progress,
      allowWrites: false,
      userRequested: userRequested,
      runId: 'run',
    );

    int transferCalls() => verify(
      () => attachment.syncAttachments(
        onProgress: any(named: 'onProgress'),
        allowUploads: any(named: 'allowUploads'),
        runId: any(named: 'runId'),
      ),
    ).callCount;

    Iterable<String> preflight() => logs.where(
      (line) =>
          line.contains('event=sync.attachment_cycle.started') &&
          line.contains('phase=preflight'),
    );

    test(
      'a Linux desktop without a battery syncs automatically',
      () async {
        await FakeUPowerBus.start(battery: false);
        final desktop = BatteryService();
        addTearDown(desktop.dispose);
        await desktop.getBatteryInfo();
        final automatic = await run(
          build(desktop.lastKnownInfo, service: desktop),
          userRequested: false,
        );
        expect(automatic.state, AttachmentCycleState.done);
        expect(transferCalls(), 1);
      },
      skip: Platform.isWindows ? 'needs a unix socket' : false,
    );

    for (final (label, info) in [
      (
        'saver on at 80% unplugged',
        const BatteryInfo(level: 80, isBatterySaverEnabled: true),
      ),
      ('9% unplugged', const BatteryInfo(level: 9)),
    ]) {
      test('$label: a tap transfers, an automatic run skips', () async {
        final tapped = await run(build(info), userRequested: true);
        expect(tapped.state, AttachmentCycleState.done);
        expect(transferCalls(), 1);
        expect(preflight().single, contains('batteryOverride=true'));

        final automatic = await run(build(info), userRequested: false);
        expect(automatic.state, AttachmentCycleState.skipped);
        verifyNever(
          () => attachment.syncAttachments(
            onProgress: any(named: 'onProgress'),
            allowUploads: any(named: 'allowUploads'),
            runId: any(named: 'runId'),
          ),
        );
        expect(logs, contains(contains('event=sync.attachment_cycle.blocked')));
      });
    }

    for (final userRequested in [false, true]) {
      test('charging transfers without an override, '
          'userRequested=$userRequested', () async {
        const info = BatteryInfo(
          level: 9,
          isCharging: true,
          isBatterySaverEnabled: true,
        );
        final cycle = await run(build(info), userRequested: userRequested);
        expect(cycle.state, AttachmentCycleState.done);
        expect(transferCalls(), 1);
        expect(preflight().single, isNot(contains('batteryOverride')));
      });

      test('disabled attachments stay skipped, '
          'userRequested=$userRequested', () async {
        const info = BatteryInfo(level: 80, isBatterySaverEnabled: true);
        final cycle = await run(
          build(info, enabled: false),
          userRequested: userRequested,
        );
        expect(cycle.state, AttachmentCycleState.skipped);
        verifyNever(
          () => attachment.syncAttachments(
            onProgress: any(named: 'onProgress'),
            allowUploads: any(named: 'allowUploads'),
            runId: any(named: 'runId'),
          ),
        );
      });
    }

    test('an automatic run after a tap still skips', () async {
      final orchestrator = build(
        const BatteryInfo(level: 80, isBatterySaverEnabled: true),
      );
      expect(
        (await run(orchestrator, userRequested: true)).state,
        AttachmentCycleState.done,
      );
      expect(
        (await run(orchestrator, userRequested: false)).state,
        AttachmentCycleState.skipped,
      );
      expect(transferCalls(), 1);
    });

    test('a failed transfer on a tap reports the real failure', () async {
      final cycle = await run(
        build(
          const BatteryInfo(level: 80, isBatterySaverEnabled: true),
          result: AttachmentSyncResult.failure(
            'Attachment downloads incomplete',
            downloadPhaseCompleted: true,
          ),
        ),
        userRequested: true,
      );
      expect(cycle.state, AttachmentCycleState.failed);
      expect(cycle.requireSuccessful, throwsStateError);
      expect(transferCalls(), 1);
    });
  });

  for (final boundary in ['sign-out', 'account switch', 'partition close']) {
    test('active attachment phase stays retired through $boundary', () async {
      final identity = LocalDataIdentity.authenticated('owner');
      final db = createTestDatabase();
      addTearDown(db.close);
      final server = FakeSyncServer.entitled();
      final adapter = FakeSupabaseAdapter(server.newClient(userId: 'owner'));
      addTearDown(() async => (adapter.auth as dynamic).dispose());
      final coordinator = AuthDepartureCoordinator();
      final admission = LocalDataWorkAdmissionBarrier(identity);
      final attachment = _MockAttachmentSyncService();
      final battery = _MockBatteryService();
      when(
        () => battery.lastKnownInfo,
      ).thenReturn(const BatteryInfo(isAvailable: false));
      final entered = Completer<void>();
      final stalled = Completer<AttachmentSyncResult>();
      var calls = 0;
      when(() => attachment.syncAttachments(runId: 'active')).thenAnswer((_) {
        calls++;
        entered.complete();
        return stalled.future;
      });
      when(() => attachment.syncAttachments(runId: 'next')).thenAnswer((
        _,
      ) async {
        calls++;
        return AttachmentSyncResult.success();
      });
      final orchestrator = AttachmentSyncOrchestrator(
        db: db,
        supabase: adapter,
        auth: _MockSyncAuthService(),
        encryption: _MockSyncEncryptionService(),
        batteryService: battery,
        realtime: _MockRealtimeSubscription(),
        pull: _MockPullPipeline(),
        attachmentSyncService: attachment,
        ownerCanTransfer: () =>
            !coordinator.isAuthTransitionPending &&
            admission.isCurrentGeneration(identity, admission.graphGeneration),
        registerStop: admission.addCloseHook,
      )..setEnabled(true);
      addTearDown(coordinator.registerAttachmentStop(orchestrator.stop));
      final rejected = expectLater(
        orchestrator.runForRealtime(runId: 'active'),
        throwsA(same(AttachmentSyncOperation.cancelled)),
      );
      await entered.future.timeout(const Duration(seconds: 5));

      final release = switch (boundary) {
        'sign-out' => (await coordinator.beginAuthDeparture()).release,
        'account switch' => coordinator.tryBeginAccountReplacement()!.release,
        _ => () => admission.open(identity),
      };
      final settlement = switch (boundary) {
        'sign-out' => coordinator.prepare(),
        'account switch' => coordinator.prepareReversible(),
        _ => admission.closeAndWait(),
      };
      var settled = false;
      final joined = settlement.then((_) => settled = true);
      try {
        expect(
          (await orchestrator.runForRealtime(runId: 'next')).transfers,
          isNull,
        );
        expect(settled, isFalse);
        expect(calls, 1);
      } finally {
        stalled.complete(AttachmentSyncResult.success());
        await rejected;
        await joined;
        release();
      }
      expect(settled, isTrue);
      expect(
        (await orchestrator.runForRealtime(runId: 'next')).transfers!.success,
        isTrue,
      );
      expect(calls, 2);
    });
  }

  setUpAll(() {
    registerFallbackValue(EncryptedSyncData(encryptedContent: 'c', nonce: 'n'));
    registerFallbackValue(
      SyncCiphertextContext(
        ownerUserId: 'owner',
        recordType: 'sync_conversations',
        recordId: 'parent',
        revision: 1,
      ),
    );
  });
  for (final phase in [
    'message_page',
    'message_continuation',
    'status_check',
    'conversation_fetch',
    'owner_retired',
    'local_apply',
  ]) {
    testWidgets('parent recovery respects $phase ownership and deadline', (
      tester,
    ) async {
      final server = FakeSyncServer.entitled();
      final client = server.newClient(userId: 'owner');
      final adapter = FakeSupabaseAdapter(client);
      addTearDown(() async => (adapter.auth as dynamic).dispose());
      final cursorBefore = DateTime.utc(2026, 10, 1);
      final db = (await tester.runAsync(() async {
        final db = createTestDatabase();
        addTearDown(db.close);
        await db.customSelect('SELECT 1').get();
        await client.push(
          type: SyncEntityType.conversation,
          batch: [
            EncryptedRow(syncId: 'parent', encryptedContent: 'c', nonce: 'n'),
          ],
        );
        await client.push(
          type: SyncEntityType.message,
          batch: [
            EncryptedRow(
              syncId: 'message',
              encryptedContent: 'm',
              nonce: 'n',
              parentSyncId: 'parent',
            ),
          ],
        );
        if (phase == 'local_apply') {
          await db
              .into(db.syncState)
              .insert(
                SyncStateCompanion.insert(
                  entityType: 'message',
                  lastSyncAt: Value(cursorBefore),
                ),
              );
        }
        return db;
      }))!;
      final attachment = _MockAttachmentSyncService();
      PullPipeline pull = _MockPullPipeline();
      final stalled = Completer<void>();
      final reached = Completer<void>();
      var resumed = false;
      Future<void> holdPhase() async {
        reached.complete();
        await stalled.future;
        resumed = true;
      }

      Future<void> drainAtCurrentTime(bool Function() finished) async {
        await tester.pump();
        if (!finished()) {
          await tester.runAsync(() => Future<void>(() {}));
          await tester.pump();
        }
      }

      final encryption = _MockSyncEncryptionService();
      String? currentOwner = 'owner';
      final auth = _MockSyncAuthService();
      when(() => auth.userId).thenReturn('owner');
      if (phase == 'local_apply') {
        final state = SyncStateMachine(
          SentryService(analytics: AnalyticsService()),
        );
        addTearDown(state.dispose);
        pull = PullPipeline(
          db: db,
          encryption: encryption,
          auth: auth,
          queueManager: SyncQueueManager(db),
          supabase: adapter,
          cursors: CursorManager(db),
          state: state,
        );
        when(
          () => encryption.decryptConversation(
            any(),
            context: any(named: 'context'),
          ),
        ).thenAnswer((_) async {
          await holdPhase();
          return {'title': 'Recovered parent'};
        });
        when(
          () =>
              encryption.decryptMessage(any(), context: any(named: 'context')),
        ).thenAnswer(
          (_) async => {
            'role': 'assistant',
            'content': 'Recovered message',
            'created_at': '2026-01-01T00:00:00Z',
            'thinking_content': 'Thinking',
            'model_id': 'model',
            'tool_calls': '[]',
            'tool_call_id': 'call',
            'token_count': 12,
            'prompt_tokens': 5,
            'completion_tokens': 7,
            'generation_id': 'generation',
            'cost': 0.25,
            'web_search_used': true,
            'search_cost': 0.05,
            'request_metadata': '{}',
            'citations': [
              {'url': 'https://example.test', 'title': 'Citation'},
            ],
          },
        );
      }
      if (phase == 'local_apply') {
        adapter.selectProjectionTransform = (table, row) =>
            table == 'sync_messages' ? {...row, 'revision': 7} : row;
      }
      var messageReads = 0;
      var conversationReads = 0;
      adapter.beforeSelect = (table) async {
        if (table == 'sync_messages') {
          messageReads++;
          if (phase == 'owner_retired') currentOwner = null;
          if (phase == 'message_page' ||
              (phase == 'message_continuation' && messageReads == 2)) {
            await holdPhase();
          }
        }
        if (table == 'sync_conversations') {
          conversationReads++;
          if ((phase == 'status_check' && conversationReads == 1) ||
              (phase == 'conversation_fetch' && conversationReads == 2)) {
            await holdPhase();
          }
        }
      };
      AttachmentSyncOrchestrator(
        db: db,
        supabase: adapter,
        auth: auth,
        encryption: encryption,
        batteryService: _MockBatteryService(),
        realtime: _MockRealtimeSubscription(),
        pull: pull,
        attachmentSyncService: attachment,
        ownershipGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('owner'),
          currentSupabaseUserId: () => currentOwner,
        ),
        timeouts: const SyncTimeouts(read: Duration(milliseconds: 15)),
      );
      final recover =
          verify(
                () => attachment.onFetchMissingMessages = captureAny(),
              ).captured.single
              as Future<void> Function(Set<String>);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var completed = false;
      Object? recoveryError;
      final recovery = recover({'message'});
      unawaited(
        recovery.then<void>(
          (_) {
            completed = true;
          },
          onError: (Object error) {
            recoveryError = error;
          },
        ),
      );
      try {
        if (phase == 'owner_retired') {
          await tester.pump();
          expect(recoveryError, isA<SyncOwnershipException>());
          expect(messageReads, 1);
          expect(lines.join(), contains('sync.attachment_parent_batch.failed'));
        } else if (phase == 'local_apply') {
          await drainAtCurrentTime(() => reached.isCompleted);
          expect(reached.isCompleted, isTrue);
          await tester.pump(const Duration(milliseconds: 50));
          expect(
            completed,
            isFalse,
            reason: 'Local apply remains joined after the remote read budget',
          );
          expect(recoveryError, isNull);
          expect(
            lines.any((line) => line.contains('sync.pull.timed_out')),
            isFalse,
          );
          stalled.complete();
          await drainAtCurrentTime(() => completed || recoveryError != null);
          expect(recoveryError, isNull);
          expect(completed, isTrue);
        } else {
          await tester.pump();
          expect(reached.isCompleted, isTrue);
          await tester.pump(const Duration(milliseconds: 14));
          expect(completed, isFalse);
          expect(recoveryError, isNull);
          await tester.pump(const Duration(milliseconds: 1));
          await tester.pump();
          expect(
            recoveryError,
            isA<BoundedRemoteTimeout>().having(
              (error) => error.errorCode,
              'errorCode',
              'sync_pull_outcome_unknown',
            ),
          );
          expect(
            lines.where((line) => line.contains('event=sync.pull.timed_out')),
            hasLength(1),
          );
          expect(lines.join(), contains('errorCode=operation_timed_out'));
        }
      } finally {
        if (!stalled.isCompleted) stalled.complete();
        await drainAtCurrentTime(
          () =>
              (!reached.isCompleted || resumed) &&
              (completed || recoveryError != null),
        );
        expect(
          !reached.isCompleted || resumed,
          isTrue,
          reason: 'The held phase resumed after release',
        );
        expect(
          completed || recoveryError != null,
          isTrue,
          reason: 'The recovery observer settled',
        );
        if (recoveryError case final error?) {
          expect(
            error,
            anyOf(isA<BoundedRemoteTimeout>(), isA<SyncOwnershipException>()),
          );
        }
      }
      await tester.pump(const Duration(milliseconds: 20));
      if (phase == 'local_apply') {
        expect(
          (await db.select(db.conversations).getSingle()).title,
          'Recovered parent',
        );
        expect(
          (await db.select(db.messages).getSingle()).content,
          'Recovered message',
        );
        final message = await db.select(db.messages).getSingle();
        expect(message.thinkingContent, 'Thinking');
        expect(message.modelId, 'model');
        expect(message.toolCalls, '[]');
        expect(message.toolCallId, 'call');
        expect(message.tokenCount, 12);
        expect(message.promptTokens, 5);
        expect(message.completionTokens, 7);
        expect(message.generationId, 'generation');
        expect(message.cost, 0.25);
        expect(message.webSearchUsed, isTrue);
        expect(message.searchCost, 0.05);
        expect(message.requestMetadata, '{}');
        expect(message.localRevision, 7);
        expect(message.pendingSync, isFalse);
        expect((await db.select(db.citations).getSingle()).title, 'Citation');
        await recover({'message'});
        expect(await db.select(db.messages).get(), hasLength(1));
        expect(await db.select(db.citations).get(), hasLength(1));
        expect(
          (await db.select(db.syncState).getSingle()).lastSyncAt?.toUtc(),
          cursorBefore,
        );
      } else {
        expect(await db.select(db.messages).get(), isEmpty);
        expect(await db.select(db.conversations).get(), isEmpty);
      }
    });
  }

  for (final throws in [false, true]) {
    test(
      'attachment duration survives success and a thrown phase: $throws',
      () async {
        final attachment = _MockAttachmentSyncService();
        when(() => attachment.releasedDownloadHolds).thenReturn(2);
        final battery = _MockBatteryService();
        final progress = _MockSyncProgressReporter();
        when(
          () => battery.lastKnownInfo,
        ).thenReturn(const BatteryInfo(isAvailable: false));
        when(() => progress.pendingAttachments).thenReturn(1);
        when(
          () => progress.startAttachmentPhase(allowUploads: false),
        ).thenAnswer((_) async {});
        when(
          () => attachment.syncAttachments(
            onProgress: any(named: 'onProgress'),
            allowUploads: false,
            runId: 'timing',
          ),
        ).thenAnswer((_) async {
          await Future<void>.delayed(const Duration(milliseconds: 15));
          if (throws) throw StateError('phase failed');
          return AttachmentSyncResult.success(downloadedCount: 1);
        });
        final orchestrator = AttachmentSyncOrchestrator(
          db: _MockAppDatabase(),
          supabase: SupabaseClient('https://example.supabase.co', 'test'),
          auth: _MockSyncAuthService(),
          encryption: _MockSyncEncryptionService(),
          batteryService: battery,
          realtime: _MockRealtimeSubscription(),
          pull: _MockPullPipeline(),
          attachmentSyncService: attachment,
        )..setEnabled(true);
        final run = orchestrator.runForFullSync(
          pulledItems: 0,
          progress: progress,
          allowWrites: false,
          runId: 'timing',
        );
        if (throws) {
          await expectLater(run, throwsStateError);
        } else {
          expect((await run).elapsedMs, greaterThanOrEqualTo(15));
        }
        expect(orchestrator.releasedDownloadHolds, 2);
        expect(
          verify(
                () => progress.attachmentDurationMs = captureAny(),
              ).captured.single
              as int,
          greaterThanOrEqualTo(15),
        );
      },
    );
  }

  for (final degraded in [false, true]) {
    test(
      'partial attachment phase notifies uploads; degraded=$degraded',
      () async {
        final attachmentService = _MockAttachmentSyncService();
        when(() => attachmentService.releasedDownloadHolds).thenReturn(2);
        when(() => attachmentService.downloadQuarantine).thenReturn(const []);
        final batteryService = _MockBatteryService();
        final realtime = _MockRealtimeSubscription();
        final progress = _MockSyncProgressReporter();

        when(
          () => batteryService.lastKnownInfo,
        ).thenReturn(const BatteryInfo(isAvailable: false));
        when(() => progress.pendingAttachments).thenReturn(3);
        when(
          () => progress.startAttachmentPhase(
            allowUploads: any(named: 'allowUploads'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => attachmentService.syncAttachments(
            onProgress: any(named: 'onProgress'),
            allowUploads: true,
            runId: 'run',
          ),
        ).thenAnswer((_) async {
          await Future<void>.delayed(const Duration(milliseconds: 15));
          return AttachmentSyncResult.failure(
            'Attachment uploads incomplete',
            uploadedCount: 1,
            downloadedCount: 1,
            failedCount: 1,
            degraded: degraded,
          );
        });
        when(() => realtime.incrementVersion()).thenAnswer((_) async {});

        final orchestrator = AttachmentSyncOrchestrator(
          db: _MockAppDatabase(),
          supabase: SupabaseClient(
            'https://example.supabase.co',
            'test-anon-key',
          ),
          auth: _MockSyncAuthService(),
          encryption: _MockSyncEncryptionService(),
          batteryService: batteryService,
          realtime: realtime,
          pull: _MockPullPipeline(),
          attachmentSyncService: attachmentService,
        )..setEnabled(true);

        final cycle = await orchestrator.runForFullSync(
          pulledItems: 0,
          progress: progress,
          runId: 'run',
        );
        expect(cycle.state, AttachmentCycleState.failed);
        expect(cycle.doneCount, 2);
        expect(cycle.failedCount, 1);
        expect(cycle.requireSuccessful, throwsStateError);

        expect(orchestrator.releasedDownloadHolds, 2);
        verify(() => realtime.incrementVersion()).called(1);
        final duration =
            verify(
                  () => progress.attachmentDurationMs = captureAny(),
                ).captured.single
                as int;
        expect(duration, greaterThanOrEqualTo(15));
      },
    );
  }
}
