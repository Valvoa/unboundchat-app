// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/pull_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/test_database.dart';

/// A row that reaches the local apply intact and fails there.
///
/// This is the production failure the quarantine exists for: the row decrypts
/// (so it is not a passphrase problem) and then throws against the local
/// database. `agent_settings` is read as `String?` by `createLocalConversation`,
/// so a non-string value raises a `TypeError` at exactly that step.
Map<String, dynamic> _poisonPayload() => <String, dynamic>{
  'title': 'poison',
  'agent_settings': 42,
};

Map<String, dynamic> _goodPayload(String title) => <String, dynamic>{
  'title': title,
  'is_agentic': false,
  'is_bookmarked': false,
};

void main() {
  const userId = 'quarantine-user';

  setUpAll(() {
    registerFallbackValue(
      EncryptedSyncData(encryptedContent: 'fallback', nonce: 'fallback'),
    );
    registerFallbackValue(
      SyncCiphertextContext(
        ownerUserId: userId,
        recordType: 'sync_conversations',
        recordId: 'fallback',
        revision: 1,
      ),
    );
  });

  late AppDatabase db;
  late FakeSyncServer server;
  late FakeSupabaseAdapter adapter;
  late FakeSyncServerClient serverClient;
  late MockSyncAuthService auth;
  late MockSyncEncryptionService encryption;
  late SyncQueueManager queueManager;
  late SyncStateMachine state;
  late CursorManager cursors;

  PullPipeline buildPipeline({
    SyncIdentityGuard? ownershipGuard,
    SyncTimeouts timeouts = const SyncTimeouts(),
  }) => PullPipeline(
    db: db,
    encryption: encryption,
    auth: auth,
    queueManager: queueManager,
    supabase: adapter,
    cursors: cursors,
    state: state,
    ownershipGuard: ownershipGuard,
    timeouts: timeouts,
  );

  /// Seeds one conversation and returns its server-assigned `updated_at`.
  Future<DateTime> seedConversation(String syncId) async {
    await serverClient.push(
      type: SyncEntityType.conversation,
      batch: [
        EncryptedRow(
          syncId: syncId,
          encryptedContent: 'cipher-$syncId',
          nonce: 'nonce-$syncId',
        ),
      ],
    );
    final pulled = await serverClient.pull(type: SyncEntityType.conversation);
    return pulled.rows
        .firstWhere((row) => row.syncId == syncId)
        .serverUpdatedAt;
  }

  setUp(() {
    db = createTestDatabase();
    server = FakeSyncServer.entitled();
    serverClient = server.newClient(userId: userId);
    adapter = FakeSupabaseAdapter(serverClient, userEmail: '$userId@test.com');
    // Reproduces the shipped backend: `get_sync_change_horizon` is not
    // deployed, so the pipeline falls back to the v1 timestamp cursor.
    adapter.beforeSyncChangeHorizon = () async {
      throw FakeRpcUnavailableException('get_sync_change_horizon missing');
    };
    auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn(userId);
    encryption = MockSyncEncryptionService();
    queueManager = SyncQueueManager(db);
    state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
    cursors = CursorManager(db);
  });

  tearDown(() async {
    state.dispose();
    await (adapter.auth as dynamic).dispose();
    await db.close();
  });

  for (final tombstoned in [false, true]) {
    test('persona dependency keeps authoritative identity; '
        'tombstoned=$tombstoned', () async {
      await db
          .into(db.systemPrompts)
          .insert(
            SystemPromptsCompanion.insert(
              name: 'Shared name',
              content: 'Unrelated',
              syncId: const Value('other'),
            ),
          );
      if (tombstoned) {
        await db
            .into(db.systemPrompts)
            .insert(
              SystemPromptsCompanion.insert(
                name: 'Retired',
                content: '',
                syncId: const Value('required'),
                isDeleted: const Value(true),
              ),
            );
      }
      await seedConversation('persona-conversation');
      when(
        () => encryption.decryptConversation(
          any(),
          context: any(named: 'context'),
        ),
      ).thenAnswer(
        (_) async => {
          ..._goodPayload('Persona conversation'),
          'system_prompt_sync_id': 'required',
          'system_prompt_name': 'Shared name',
        },
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final first = await buildPipeline().apply();
      if (tombstoned) {
        expect(first.quarantined, isEmpty);
        expect(
          (await db.select(db.conversations).getSingle()).systemPromptId,
          isNull,
        );
      } else {
        expect(first.quarantined.single.step, 'deferred_parent');
        expect(await cursors.getLastSync('conversation'), isNull);
        expect(await db.select(db.conversations).get(), isEmpty);
        expect(
          lines.any(
            (line) =>
                line.contains('event=sync.parent_resolution.degraded') &&
                line.contains('reason=parent_missing'),
          ),
          isTrue,
        );
        final prompt = await db
            .into(db.systemPrompts)
            .insert(
              SystemPromptsCompanion.insert(
                name: 'Renamed',
                content: 'Required',
                syncId: const Value('required'),
              ),
            );
        // A new pipeline reads the persisted cursor; no in-memory repair list.
        final retried = await buildPipeline().apply();
        expect(retried.quarantined, isEmpty);
        expect(
          (await db.select(db.conversations).getSingle()).systemPromptId,
          prompt,
        );
      }
    });
  }

  for (final v2 in [false, true]) {
    for (final deleted in [false, true]) {
      test('project memory retains unresolved live parent; '
          'v2=$v2 deleted=$deleted', () async {
        if (v2) adapter.beforeSyncChangeHorizon = null;
        if (deleted) {
          await db
              .into(db.projects)
              .insert(
                ProjectsCompanion.insert(
                  name: 'Deleted',
                  syncId: const Value('project'),
                  isDeleted: const Value(true),
                ),
              );
        }
        await adapter.from('sync_agent_memories').upsert({
          'sync_id': 'project-memory',
          'user_id': userId,
          'encrypted_data': 'memory',
          'nonce': 'n',
          'revision': 1,
          'project_sync_id': 'project',
        });
        when(
          () => encryption.decryptAgentMemory(
            any(),
            context: any(named: 'context'),
          ),
        ).thenAnswer(
          (_) async => {
            'memory_uuid': 'memory-uuid',
            'scope': 'project',
            'title': 'Retained',
            'summary': 'Summary',
          },
        );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final result = await buildPipeline().apply();
        expect(result.success, isTrue, reason: result.error);
        expect(await db.select(db.agentMemories).get(), isEmpty);
        if (deleted) {
          expect(result.quarantined, isEmpty);
          expect((await cursors.getCursor('agent_memory')).isNone, isFalse);
        } else {
          expect(result.quarantined.single.step, 'deferred_parent');
          expect((await cursors.getCursor('agent_memory')).isNone, isTrue);
          expect(lines.join(), contains('reason=row_quarantined'));
          expect(lines.join(), contains('errorCode=sync_pull_state_invalid'));
          final projectId = await db
              .into(db.projects)
              .insert(
                ProjectsCompanion.insert(
                  name: 'Recovered',
                  syncId: const Value('project'),
                ),
              );
          final retry = await buildPipeline().apply();
          expect(retry.quarantined, isEmpty);
          expect(
            (await db.select(db.agentMemories).getSingle()).projectId,
            projectId,
          );
        }
      });
    }
  }

  test(
    'project memory recognizes a remote tombstone without a local project',
    () async {
      await serverClient.push(
        type: SyncEntityType.folder,
        batch: [
          EncryptedRow(
            syncId: 'project',
            encryptedContent: 'p',
            nonce: 'n',
            isDeleted: true,
          ),
        ],
      );
      when(
        () => encryption.decryptFolder(any(), context: any(named: 'context')),
      ).thenAnswer((_) async => {'name': 'Deleted'});
      await adapter.from('sync_agent_memories').upsert({
        'sync_id': 'memory',
        'user_id': userId,
        'encrypted_data': 'm',
        'nonce': 'n',
        'revision': 1,
        'project_sync_id': 'project',
      });
      when(
        () => encryption.decryptAgentMemory(
          any(),
          context: any(named: 'context'),
        ),
      ).thenAnswer((_) async => {'memory_uuid': 'memory', 'scope': 'project'});
      final result = await buildPipeline().apply();
      expect(result.quarantined, isEmpty);
      expect(result.success, isTrue, reason: result.error);
      expect(await db.select(db.projects).get(), isEmpty);
      expect((await cursors.getCursor('agent_memory')).isNone, isFalse);
    },
  );

  test(
    'project memory parent probe deadline remains unknown and retryable',
    () async {
      await adapter.from('sync_agent_memories').upsert({
        'sync_id': 'memory',
        'user_id': userId,
        'encrypted_data': 'm',
        'nonce': 'n',
        'revision': 1,
        'project_sync_id': 'project',
      });
      when(
        () => encryption.decryptAgentMemory(
          any(),
          context: any(named: 'context'),
        ),
      ).thenAnswer((_) async {
        adapter.beforeSelect = (table) => table == 'sync_folders'
            ? Completer<void>().future
            : Future<void>.value();
        return {'memory_uuid': 'memory', 'scope': 'project'};
      });
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = await buildPipeline(
        timeouts: const SyncTimeouts(read: Duration(milliseconds: 50)),
      ).apply();
      expect(result.success, isFalse);
      expect(result.cause, isA<BoundedRemoteTimeout>());
      expect((await cursors.getCursor('agent_memory')).isNone, isTrue);
      expect(lines.join(), contains('event=sync.pull.timed_out'));
      expect(lines.join(), contains('operation=memory_parent_probe'));
    },
  );

  for (final proven in [false, true]) {
    test('folder corruption uses proven key; proven=$proven', () async {
      await serverClient.push(
        type: SyncEntityType.folder,
        batch: [
          if (proven)
            EncryptedRow(
              syncId: 'a-good-folder',
              encryptedContent: 'good',
              nonce: 'n',
            ),
          EncryptedRow(
            syncId: 'z-bad-folder',
            encryptedContent: 'bad',
            nonce: 'n',
          ),
        ],
      );
      await seedConversation('after-folders');
      when(
        () => encryption.decryptFolder(any(), context: any(named: 'context')),
      ).thenAnswer((invocation) async {
        final data = invocation.positionalArguments.first as EncryptedSyncData;
        if (data.encryptedContent == 'bad') {
          throw const SyncEncryptionException('corrupt');
        }
        return {'name': 'Good'};
      });
      when(
        () => encryption.decryptConversation(
          any(),
          context: any(named: 'context'),
        ),
      ).thenAnswer((_) async => _goodPayload('After folders'));
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = await buildPipeline().apply();
      expect(result.success, proven, reason: result.error);
      if (proven) {
        expect(result.quarantined.single.entityType, 'folder');
        expect(
          (await db.select(db.conversations).getSingle()).title,
          'After folders',
        );
        expect(lines.join(), contains('reason=row_quarantined'));
      } else {
        expect(result.error, contains('passphrase'));
        expect(await db.select(db.conversations).get(), isEmpty);
        expect(lines.join(), contains('event=sync.row_decryption.degraded'));
      }
    });
  }

  test(
    'persona dependency defers an update and preserves explicit unlink',
    () async {
      final oldPrompt = await db
          .into(db.systemPrompts)
          .insert(
            SystemPromptsCompanion.insert(
              name: 'Old',
              content: 'Old',
              syncId: const Value('old'),
            ),
          );
      await seedConversation('persona-update');
      var payload = <String, dynamic>{
        ..._goodPayload('Before'),
        'system_prompt_sync_id': 'old',
      };
      when(
        () => encryption.decryptConversation(
          any(),
          context: any(named: 'context'),
        ),
      ).thenAnswer((_) async => payload);
      await buildPipeline().apply();
      final cursor = await cursors.getLastSync('conversation');
      await serverClient.push(
        type: SyncEntityType.conversation,
        batch: [
          EncryptedRow(
            syncId: 'persona-update',
            encryptedContent: 'changed',
            nonce: 'n',
            revision: 2,
            baseRevision: 1,
          ),
        ],
      );
      await db
          .update(db.conversations)
          .write(
            const ConversationsCompanion(
              title: Value('Local edit'),
              pendingSync: Value(true),
            ),
          );
      final before = await db.select(db.conversations).getSingle();
      await queueManager.enqueueConversation(
        conversationId: before.id,
        operation: SyncOperation.update,
      );
      payload = {..._goodPayload('After'), 'system_prompt_sync_id': 'missing'};
      final deferred = await buildPipeline().apply();
      expect(deferred.conflictCount, 0);
      expect(await queueManager.getPendingCount(), 1);
      expect(deferred.quarantined.single.step, 'deferred_parent');
      var local = await db.select(db.conversations).getSingle();
      expect(local.title, 'Local edit');
      expect(local.localRevision, 1);
      expect(local.systemPromptId, oldPrompt);
      expect(await cursors.getLastSync('conversation'), cursor);

      await db
          .update(db.conversations)
          .write(const ConversationsCompanion(pendingSync: Value(false)));
      await queueManager.removeForEntity(
        entityType: 'conversation',
        entityId: before.id,
      );
      payload = {
        ..._goodPayload('After'),
        'system_prompt_sync_id': null,
        'system_prompt_name': 'Old',
      };
      final unlinked = await buildPipeline().apply();
      expect(unlinked.quarantined, isEmpty);
      local = await db.select(db.conversations).getSingle();
      expect(local.localRevision, 2);
      expect(local.systemPromptId, isNull);
    },
  );

  for (final broken in [false, true]) {
    test(
      'agent run fetches old live parent outside cursor; broken=$broken',
      () async {
        await seedConversation('old-run-parent');
        await cursors.setLastSync('conversation', DateTime.utc(2099));
        await serverClient.push(
          type: SyncEntityType.agentRun,
          batch: [
            EncryptedRow(
              syncId: 'run-with-old-parent',
              encryptedContent: 'run-cipher',
              nonce: 'nonce',
              parentSyncId: 'old-run-parent',
            ),
          ],
        );
        when(
          () => encryption.decryptConversation(
            any(),
            context: any(named: 'context'),
          ),
        ).thenAnswer(
          (_) async => broken ? _poisonPayload() : _goodPayload('restored'),
        );
        when(
          () =>
              encryption.decryptAgentRun(any(), context: any(named: 'context')),
        ).thenAnswer(
          (_) async => {'title': 'Retained snapshot', 'status': 'completed'},
        );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final result = await buildPipeline().apply();
        expect(result.success, isTrue);
        if (broken) {
          expect(
            result.quarantined.any((row) => row.entityType == 'agent_run'),
            isTrue,
          );
          expect(await db.select(db.agentRuns).get(), isEmpty);
          expect(await cursors.getLastSync('agent_run'), isNull);
          expect(
            lines.any(
              (line) =>
                  line.contains('event=sync.pull.degraded') &&
                  line.contains('entityType=agent_run') &&
                  line.contains('step=parent_quarantined'),
            ),
            isTrue,
          );
        } else {
          expect(result.quarantined, isEmpty);
          final parent = await db.select(db.conversations).getSingle();
          expect(
            (await db.select(db.agentRuns).getSingle()).conversationId,
            parent.id,
          );
        }
        expect(
          (await cursors.getLastSync('conversation'))?.toUtc(),
          DateTime.utc(2099),
        );
        expect(
          (await serverClient.pull(
            type: SyncEntityType.agentRun,
          )).rows.single.isDeleted,
          isFalse,
        );
      },
    );
  }

  test('S1 .35 pulled memory tombstones hold no content', () async {
    await db
        .into(db.agentMemories)
        .insert(
          AgentMemoriesCompanion.insert(
            memoryUuid: 'deleted-memory',
            type: AgentMemoryType.preference,
            title: 'Private title',
            summary: 'Private summary',
            detailsJson: const Value('Private details'),
            sourceLabel: const Value('Private label'),
            provenanceJson: const Value('Private provenance'),
            confidenceReason: const Value('Private reason'),
            scope: AgentMemoryScope.global,
            syncId: const Value('memory-dead'),
            localRevision: const Value(1),
          ),
        );
    await serverClient.push(
      type: SyncEntityType.agentMemory,
      batch: [
        EncryptedRow(
          syncId: 'memory-dead',
          encryptedContent: 'live-cipher',
          nonce: 'nonce',
        ),
      ],
    );
    await serverClient.push(
      type: SyncEntityType.agentMemory,
      batch: [
        EncryptedRow(
          syncId: 'memory-dead',
          encryptedContent: 'dead-cipher',
          nonce: 'nonce',
          revision: 2,
          baseRevision: 1,
          isDeleted: true,
        ),
      ],
    );
    when(
      () =>
          encryption.decryptAgentMemory(any(), context: any(named: 'context')),
    ).thenAnswer(
      (_) async => {
        'memory_uuid': 'deleted-memory',
        'scope': 'global',
        'title': 'Private title',
        'summary': 'Private summary',
        'details_json': 'Private details',
      },
    );
    final result = await buildPipeline().apply();
    expect(result.success, isTrue);
    expect(result.isDegraded, isFalse);
    final row = await db.select(db.agentMemories).getSingle();
    expect(row.isDeleted, isTrue);
    expect(row.title, isEmpty);
    expect(row.summary, isEmpty);
    expect(row.detailsJson, isNull);
    expect(row.sourceLabel, isNull);
    expect(row.provenanceJson, isNull);
    expect(row.confidenceReason, isNull);
    expect(row.includeInHydration, isFalse);
    expect(row.pendingSync, isFalse);
    expect(row.localRevision, 2);
  });

  test(
    'a row that fails to apply is quarantined while its neighbours land',
    () async {
      final firstAt = await seedConversation('conv-a');
      final poisonAt = await seedConversation('conv-b-poison');
      final lastAt = await seedConversation('conv-c');

      // Sanity: the poison row must sit between the two good ones, otherwise
      // the cursor assertion below would not prove anything.
      expect(firstAt.isBefore(poisonAt), isTrue);
      expect(poisonAt.isBefore(lastAt), isTrue);

      when(
        () => encryption.decryptConversation(
          any(),
          context: any(named: 'context'),
        ),
      ).thenAnswer((invocation) async {
        final data = invocation.positionalArguments.first as EncryptedSyncData;
        return switch (data.encryptedContent) {
          'cipher-conv-a' => _goodPayload('first'),
          'cipher-conv-b-poison' => _poisonPayload(),
          'cipher-conv-c' => _goodPayload('last'),
          _ => fail('unexpected ciphertext ${data.encryptedContent}'),
        };
      });

      final result = await buildPipeline().apply();

      // The run continues rather than aborting on the bad row.
      expect(result.success, isTrue);
      expect(result.isDegraded, isTrue);
      expect(result.quarantined, hasLength(1));
      expect(result.quarantined.single.entityType, 'conversation');
      expect(result.quarantined.single.step, 'insert');

      // Both healthy rows applied, including the one *after* the failure.
      final titles =
          (await db.select(db.conversations).get()).map((c) => c.title).toList()
            ..sort();
      expect(titles, ['first', 'last']);

      // The cursor stays below the failed row so the next cycle re-fetches it.
      final cursor = await cursors.getLastSync('conversation');
      expect(cursor, isNotNull);
      expect(
        cursor!.isBefore(poisonAt),
        isTrue,
        reason: 'cursor $cursor must stay below the poison row at $poisonAt',
      );
    },
  );

  test('a quarantined row is retried on the next cycle', () async {
    await seedConversation('conv-a');
    final poisonAt = await seedConversation('conv-b-poison');

    var poisonIsBroken = true;
    when(
      () =>
          encryption.decryptConversation(any(), context: any(named: 'context')),
    ).thenAnswer((invocation) async {
      final data = invocation.positionalArguments.first as EncryptedSyncData;
      if (data.encryptedContent == 'cipher-conv-b-poison') {
        return poisonIsBroken ? _poisonPayload() : _goodPayload('recovered');
      }
      return _goodPayload('first');
    });

    final firstRun = await buildPipeline().apply();
    expect(firstRun.quarantined, hasLength(1));

    final cursorAfterFailure = await cursors.getLastSync('conversation');
    expect(cursorAfterFailure!.isBefore(poisonAt), isTrue);

    // Whatever made the row unapplicable is resolved; the retry must see it
    // again, which only happens if the cursor was never advanced past it.
    poisonIsBroken = false;
    final secondRun = await buildPipeline().apply();

    expect(secondRun.success, isTrue);
    expect(secondRun.quarantined, isEmpty);
    final titles =
        (await db.select(db.conversations).get()).map((c) => c.title).toList()
          ..sort();
    expect(titles, contains('recovered'));
  });

  test('a clean pull still reports success with no quarantine', () async {
    await seedConversation('conv-a');
    when(
      () =>
          encryption.decryptConversation(any(), context: any(named: 'context')),
    ).thenAnswer((_) async => _goodPayload('only'));

    final result = await buildPipeline().apply();

    expect(result.success, isTrue);
    expect(result.isDegraded, isFalse);
    expect(result.quarantined, isEmpty);
    expect(await cursors.getLastSync('conversation'), isNotNull);
  });

  test('account switch after conversation page stops local apply', () async {
    await seedConversation('conv-switch');
    var currentUserId = userId;
    final remoteWrites = <String>[];
    adapter.beforeUpsert = remoteWrites.add;
    when(() => auth.userId).thenAnswer((_) => currentUserId);
    when(
      () =>
          encryption.decryptConversation(any(), context: any(named: 'context')),
    ).thenAnswer((_) async {
      currentUserId = 'second-account';
      return _goodPayload('must not land');
    });
    final guard = SyncIdentityGuard(
      identity: LocalDataIdentity.authenticated(userId),
      currentSupabaseUserId: () => currentUserId,
    );

    await expectLater(
      buildPipeline(ownershipGuard: guard).apply(),
      throwsA(
        isA<SyncOwnershipException>().having(
          (error) => error.failure,
          'failure',
          SyncOwnershipFailure.identityMismatch,
        ),
      ),
    );

    expect(remoteWrites, isEmpty);
    expect(adapter.requestedTables, contains('sync_conversations'));
    expect(await db.select(db.conversations).get(), isEmpty);
    expect(await db.select(db.syncQueue).get(), isEmpty);
  });

  for (final switchAccount in [false, true]) {
    test(
      'conversation lookup ${switchAccount ? "stops on account switch" : "applies for one account"}',
      () async {
        var currentUserId = userId;
        final guard = SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated(userId),
          currentSupabaseUserId: () => currentUserId,
        );
        final entered = Completer<void>();
        final release = Completer<void>();
        final blockedTransaction = db.transaction(() async {
          await db.select(db.folders).get();
          entered.complete();
          await release.future;
        });
        await entered.future;
        final apply = buildPipeline(ownershipGuard: guard)
            .createLocalConversation('conv-during-lookup', {
              ..._goodPayload('looked up'),
              'folder_sync_id': 'missing-folder',
            }, 1);
        final switchAssertion = switchAccount
            ? expectLater(
                apply,
                throwsA(
                  isA<SyncOwnershipException>().having(
                    (error) => error.failure,
                    'failure',
                    SyncOwnershipFailure.identityMismatch,
                  ),
                ),
              )
            : null;
        await Future<void>.delayed(Duration.zero);
        if (switchAccount) currentUserId = 'second-account';
        release.complete();
        await blockedTransaction;

        if (switchAccount) {
          await switchAssertion;
          expect(await db.select(db.conversations).get(), isEmpty);
          expect(await db.select(db.syncQueue).get(), isEmpty);
        } else {
          await apply;
          expect(
            (await db.select(db.conversations).get()).single.title,
            'looked up',
          );
        }
      },
    );
  }

  test(
    'a conversation tombstone cascades local children without quarantine',
    () async {
      await serverClient.push(
        type: SyncEntityType.conversation,
        batch: [
          EncryptedRow(
            syncId: 'conv-tombstone',
            encryptedContent: 'cipher-conv-tombstone',
            nonce: 'nonce-conv-tombstone',
          ),
        ],
      );
      await serverClient.push(
        type: SyncEntityType.conversation,
        batch: [
          EncryptedRow(
            syncId: 'conv-tombstone',
            encryptedContent: 'cipher-conv-tombstone-deleted',
            nonce: 'nonce-conv-tombstone-deleted',
            isDeleted: true,
            revision: 2,
            baseRevision: 1,
          ),
        ],
      );

      final conversation = await db
          .into(db.conversations)
          .insertReturning(
            ConversationsCompanion.insert(
              title: 'Local conversation',
              syncId: const Value('conv-tombstone'),
              localRevision: const Value(1),
              pendingSync: const Value(false),
            ),
          );
      final message = await db
          .into(db.messages)
          .insertReturning(
            MessagesCompanion.insert(
              conversationId: conversation.id,
              content: 'Local message',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
              pendingSync: const Value(false),
            ),
          );
      await db
          .into(db.citations)
          .insert(
            CitationsCompanion.insert(
              messageId: message.id,
              url: 'https://example.com/citation',
            ),
          );
      final agentRun = await db
          .into(db.agentRuns)
          .insertReturning(
            AgentRunsCompanion.insert(
              conversationId: Value(conversation.id),
              assistantMessageId: Value(message.id),
              title: 'Retained run',
              query: 'Apply remote tombstone',
              status: AgentRunStatus.completed,
            ),
          );

      when(
        () => encryption.decryptConversation(
          any(),
          context: any(named: 'context'),
        ),
      ).thenAnswer((_) async => _goodPayload('deleted remotely'));

      final result = await buildPipeline().apply();

      expect(result.success, isTrue);
      expect(result.quarantined, isEmpty);
      final tombstone = await (db.select(
        db.conversations,
      )..where((table) => table.id.equals(conversation.id))).getSingle();
      expect(tombstone.isDeleted, isTrue);
      expect(await db.select(db.messages).get(), isEmpty);
      expect(await db.select(db.citations).get(), isEmpty);
      final retainedRun = await (db.select(
        db.agentRuns,
      )..where((table) => table.id.equals(agentRun.id))).getSingle();
      expect(retainedRun.assistantMessageId, isNull);
      expect(retainedRun.conversationId, isNull);
    },
  );

  test('a non-crypto decrypt-step error is quarantined, not treated as a '
      'passphrase failure', () async {
    // FormatException carries the word "invalid" — the old substring
    // classifier read that as a decryption failure and aborted the run,
    // recreating the wedge. Only typed crypto errors may abort.
    await seedConversation('conv-a');
    await seedConversation('conv-b-malformed');

    when(
      () =>
          encryption.decryptConversation(any(), context: any(named: 'context')),
    ).thenAnswer((invocation) async {
      final data = invocation.positionalArguments.first as EncryptedSyncData;
      if (data.encryptedContent == 'cipher-conv-b-malformed') {
        throw const FormatException('Remote sync row has invalid updated_at');
      }
      return _goodPayload('first');
    });

    final result = await buildPipeline().apply();

    expect(result.success, isTrue);
    expect(result.quarantined, hasLength(1));
    expect(result.quarantined.single.step, 'decrypt');
    final titles = (await db.select(db.conversations).get())
        .map((c) => c.title)
        .toList();
    expect(titles, ['first']);
  });

  test('a crypto failure before any row decrypts aborts the run with the '
      'passphrase message', () async {
    await seedConversation('conv-a');

    when(
      () =>
          encryption.decryptConversation(any(), context: any(named: 'context')),
    ).thenAnswer(
      (_) async => throw const SyncEncryptionException('MAC check failed'),
    );

    final result = await buildPipeline().apply();

    expect(result.success, isFalse);
    expect(result.error, contains('passphrase'));
    expect(result.quarantined, isEmpty);
  });

  test(
    'once the session key is proven, a corrupt row is quarantined instead of '
    'aborting the account',
    () async {
      // AES-GCM cannot tell a wrong key from a damaged row — both raise the
      // same exception. One successful decrypt proves the key, so a later
      // failure is per-row damage and must not wedge the whole account.
      await seedConversation('conv-good');
      await seedConversation('conv-corrupt');

      when(
        () => encryption.decryptConversation(
          any(),
          context: any(named: 'context'),
        ),
      ).thenAnswer((invocation) async {
        final data = invocation.positionalArguments.first as EncryptedSyncData;
        if (data.encryptedContent == 'cipher-conv-corrupt') {
          throw const SyncEncryptionException(
            'Decryption failed: invalid passphrase or corrupted data',
          );
        }
        return _goodPayload('healthy');
      });

      final result = await buildPipeline().apply();

      expect(result.success, isTrue, reason: result.error);
      expect(result.quarantined, hasLength(1));
      expect(result.quarantined.single.step, 'decrypt');
      final titles = (await db.select(db.conversations).get())
          .map((c) => c.title)
          .toList();
      expect(titles, ['healthy']);
    },
  );

  test('a conversation whose folder was quarantined is held, not applied '
      'with a null folder', () async {
    await serverClient.push(
      type: SyncEntityType.folder,
      batch: [
        EncryptedRow(
          syncId: 'folder-poison',
          encryptedContent: 'cipher-folder-poison',
          nonce: 'nonce-folder',
        ),
      ],
    );
    await seedConversation('conv-in-folder');

    var folderIsBroken = true;
    when(
      () => encryption.decryptFolder(any(), context: any(named: 'context')),
    ).thenAnswer(
      (_) async => folderIsBroken
          // `name` is read as String? by _createLocalFolder.
          ? <String, dynamic>{'name': 42}
          : <String, dynamic>{'name': 'Repaired folder'},
    );
    when(
      () =>
          encryption.decryptConversation(any(), context: any(named: 'context')),
    ).thenAnswer(
      (_) async => <String, dynamic>{
        'title': 'child of folder',
        'folder_sync_id': 'folder-poison',
        'is_agentic': false,
        'is_bookmarked': false,
      },
    );

    final firstRun = await buildPipeline().apply();

    expect(firstRun.success, isTrue);
    expect(firstRun.quarantined.map((row) => row.entityType).toSet(), {
      'folder',
      'conversation',
    });
    // Critically, the conversation was NOT inserted with folderId = null.
    expect(await db.select(db.conversations).get(), isEmpty);

    folderIsBroken = false;
    final secondRun = await buildPipeline().apply();

    expect(secondRun.success, isTrue);
    expect(secondRun.quarantined, isEmpty);
    final folder = await db.select(db.folders).getSingle();
    final conversation = await db.select(db.conversations).getSingle();
    expect(conversation.folderId, folder.id);
  });

  test(
    'children of a quarantined conversation are held, not skipped as pulled',
    () async {
      final poisonAt = await seedConversation('conv-poison');
      await serverClient.push(
        type: SyncEntityType.message,
        batch: [
          EncryptedRow(
            syncId: 'msg-of-poison',
            encryptedContent: 'cipher-msg-of-poison',
            nonce: 'nonce-msg',
            parentSyncId: 'conv-poison',
          ),
        ],
      );
      final msgAt = (await serverClient.pull(
        type: SyncEntityType.message,
      )).rows.single.serverUpdatedAt;

      var poisonIsBroken = true;
      when(
        () => encryption.decryptConversation(
          any(),
          context: any(named: 'context'),
        ),
      ).thenAnswer(
        (_) async =>
            poisonIsBroken ? _poisonPayload() : _goodPayload('recovered'),
      );
      when(
        () => encryption.decryptMessage(any(), context: any(named: 'context')),
      ).thenAnswer((_) async => {'content': 'hello', 'role': 'user'});

      final firstRun = await buildPipeline().apply();

      expect(firstRun.success, isTrue);
      // Both the parent and its message are quarantined; the message is NOT
      // counted as pulled work that advances its cursor.
      final types = firstRun.quarantined.map((row) => row.entityType).toSet();
      expect(types, {'conversation', 'message'});
      final messageRow = firstRun.quarantined.firstWhere(
        (row) => row.entityType == 'message',
      );
      expect(messageRow.step, 'parent-quarantined');

      final messageCursor = await cursors.getLastSync('message');
      expect(
        messageCursor == null || messageCursor.isBefore(msgAt),
        isTrue,
        reason:
            'message cursor $messageCursor must stay below the held '
            'message at $msgAt',
      );
      final conversationCursor = await cursors.getLastSync('conversation');
      expect(
        conversationCursor == null || conversationCursor.isBefore(poisonAt),
        isTrue,
      );

      // Parent repaired: the next cycle must deliver BOTH rows.
      poisonIsBroken = false;
      final secondRun = await buildPipeline().apply();

      expect(secondRun.success, isTrue);
      expect(secondRun.quarantined, isEmpty);
      final conv = await (db.select(
        db.conversations,
      )..where((t) => t.syncId.equals('conv-poison'))).getSingle();
      expect(conv.title, 'recovered');
      final messages = await db.select(db.messages).get();
      expect(messages, hasLength(1));
      expect(messages.single.conversationId, conv.id);
    },
  );
}
