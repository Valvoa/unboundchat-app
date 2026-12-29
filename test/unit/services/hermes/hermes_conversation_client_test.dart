// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart'
    show
        ApplyInterceptor,
        QueryExecutor,
        QueryInterceptor,
        TransactionExecutor,
        Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_port_bindings.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_chat_lifecycle.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_history_import_diagnostics.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/utils/log_ref.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/local_data/partition_write_admission.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_capabilities.dart';
import 'package:unboundchat/services/hermes/hermes_relay_media.dart';
import 'package:unboundchat/services/hermes/hermes_relay_live.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';

import '../../../helpers/hermes_conversation_transport_fixture.dart';
import '../../../helpers/hermes_submission_fixture.dart';

void main() {
  // Legacy fixtures have no paired gateways in the protected mode store.
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  late ConversationAdapter adapter;
  late Dio dio;
  late ConversationSockets sockets;
  late ConversationAuth auth;
  late HermesRelayClient client;
  // One-shot legacy-route check failure for the next relay request.
  Object? legacyFailure;
  setUp(() {
    adapter = ConversationAdapter();
    sockets = ConversationSockets();
    auth = ConversationAuth();
    legacyFailure = null;
    dio = Dio()..httpClientAdapter = adapter;
    client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: dio,
      auth: auth,
      socketConnector: sockets,
      requireLegacy: (_) async {
        final failure = legacyFailure;
        legacyFailure = null;
        if (failure != null) throw failure;
      },
    );
  });
  tearDown(() => dio.close(force: true));

  for (final bootstrapError in [
    null,
    'rejected',
    'timeout',
    'lost_response',
    'owner_changed',
    'topology_missing',
  ]) {
    test('first Simple send with zero roots: $bootstrapError', () async {
      adapter.sessionMode = true;
      adapter.emptyRoot = true;
      adapter.rootExists = false;
      adapter.bootstrapError = bootstrapError;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final repository = DriftHermesMessengerRepository(db);
      var account = 'synthetic-root';
      final identity = LocalDataIdentity.authenticated(account);
      adapter.onBootstrap = () {
        if (bootstrapError == 'owner_changed' &&
            adapter.bootstrapError != null) {
          account = 'other-account';
        }
      };
      final session = HermesRelaySession(
        repository: repository,
        relay: client,
        identityGuard: SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => account,
        ),
      );
      final scope = ProviderContainer(
        overrides: [
          hermesMessengerRepositoryProvider.overrideWithValue(repository),
          hermesRelaySessionProvider.overrideWithValue(AsyncData(session)),
          hermesConversationThreadsNegotiatedProvider.overrideWithValue(true),
          e2eUsableGatewayIdsProvider.overrideWithValue({}),
          conversationListActionsProvider.overrideWithValue(
            ConversationListActions(
              ConversationListProjection(db),
              repository,
              (_) async {},
            ),
          ),
        ],
      );
      scope.read(localDataIdentityProvider.notifier).setForTesting(identity);
      addTearDown(() async {
        scope.dispose();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        await db.close();
      });
      await session.start(localDeviceId: device);
      expect(repository.hasUsableConversationRoot('gw-contract'), isFalse);
      await expectLater(
        session.prepareConversation('missing-gateway'),
        throwsStateError,
      );
      expect(logs.join(), contains('event=api.hermes_root_bootstrap.failed'));
      expect(logs.join(), contains('stage=admission'));
      expect(logs.join(), contains('reason=conversation_unavailable'));
      expect(logs.join(), contains('errorCode=agent_chat_creation_failed'));
      logs.clear();
      final send = scope.read(agentConversationStarterProvider);
      if (bootstrapError != null) {
        await expectLater(
          send(
            const HermesEngine(gatewayId: 'gw-contract'),
            'private first caption',
          ),
          switch (bootstrapError) {
            'owner_changed' => throwsA(isA<SyncOwnershipException>()),
            'topology_missing' => throwsStateError,
            _ => throwsA(isA<HermesRelayTransportException>()),
          },
        );
        expect(
          logs.join(),
          contains(
            'event=api.hermes_root_bootstrap.${['timeout', 'lost_response'].contains(bootstrapError) ? 'timed_out' : 'failed'}',
          ),
        );
        expect(
          logs.join(),
          contains(switch (bootstrapError) {
            'rejected' => 'errorCode=provider_api_error',
            'timeout' || 'lost_response' => 'errorCode=provider_timeout',
            'owner_changed' => 'errorCode=sync_identity_mismatch',
            _ => 'errorCode=agent_chat_creation_failed',
          }),
        );
        expect(
          logs.join(),
          contains(
            bootstrapError == 'topology_missing'
                ? 'stage=refresh_topology'
                : 'stage=ensure_root',
          ),
        );
        expect(logs.join(), contains('errorRuntimeType='));
        expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
        adapter.bootstrapError = null;
        account = 'synthetic-root';
      }
      final id = await send(
        const HermesEngine(gatewayId: 'gw-contract'),
        'private first caption',
      );
      expect(id, greaterThan(0));
      expect(repository.hasUsableConversationRoot('gw-contract'), isTrue);
      expect(await db.select(db.hermesOutboxItems).get(), hasLength(1));
      final bootstrapCalls = adapter.requests
          .where((r) => r.method == 'POST' && r.uri.path.endsWith('/channels'))
          .length;
      await Future.wait([
        session.prepareConversation('gw-contract'),
        session.prepareConversation('gw-contract'),
      ]);
      expect(
        adapter.requests.where(
          (r) => r.method == 'POST' && r.uri.path.endsWith('/channels'),
        ),
        hasLength(bootstrapCalls),
      );
      expect(logs.join(), contains('event=api.hermes_root_bootstrap.ok'));
      expect(logs.join(), contains('qualifiedRootAvailable=false'));
      expect(logs.join(), contains('qualifiedRootAvailable=true'));
      expect(logs.join(), isNot(contains('private first caption')));
    });
  }

  // The start pass cannot read gw-contract's channels, so the next root
  // bootstrap has to run a reconcile pass. Each failed read after the first
  // also makes that reconcile pass miss the gateway.
  Future<
    ({
      HermesRelaySession session,
      DriftHermesMessengerRepository repository,
      List<String> logs,
    })
  >
  startWithUnreadGateway({int failedReads = 1}) async {
    adapter.sessionMode = true;
    adapter.emptyRoot = true;
    adapter.channelReadFailures = failedReads;
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final repository = DriftHermesMessengerRepository(db);
    final session = HermesRelaySession(
      repository: repository,
      relay: client,
      identityGuard: SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated('synthetic-root'),
        currentSupabaseUserId: () => 'synthetic-root',
      ),
    );
    addTearDown(() async {
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      await db.close();
    });
    await session.start(localDeviceId: device);
    // The start pass listed the gateway but could not read its channels.
    expect(adapter.channelReadFailures, failedReads - 1);
    expect(repository.hasUsableConversationRoot('gw-contract'), isFalse);
    logs.clear();
    return (session: session, repository: repository, logs: logs);
  }

  int reconcileRows(List<String> logs) => logs
      .where(
        (line) =>
            line.contains('event=api.hermes_path.observed') &&
            line.contains('stage=reconcile_topology'),
      )
      .length;

  String lastFailedRow(List<String> logs) => logs.lastWhere(
    (line) => line.contains('event=api.hermes_root_bootstrap.failed'),
  );

  // Code-path proof only: the field refusal (stage=admission,
  // reason=conversation_unavailable) was not reproduced from its logs.
  for (final failedReads in [1, 2]) {
    test('root bootstrap reconciles once after $failedReads failed channel '
        'reads of a listed gateway', () async {
      final (:session, :repository, :logs) = await startWithUnreadGateway(
        failedReads: failedReads,
      );
      if (failedReads > 1) {
        await expectLater(
          session.prepareConversation('gw-contract'),
          throwsStateError,
        );
        expect(adapter.channelReadFailures, 0);
        expect(reconcileRows(logs), 1);
        final failed = lastFailedRow(logs);
        expect(failed, contains('stage=reconcile_topology'));
        expect(failed, contains('reason=conversation_unavailable'));
        logs.clear();
      }
      await session.prepareConversation('gw-contract');
      expect(reconcileRows(logs), 1);
      expect(logs.join(), contains('event=api.hermes_root_bootstrap.ok'));
      expect(
        logs.join(),
        isNot(contains('event=api.hermes_root_bootstrap.failed')),
      );
      expect(repository.hasUsableConversationRoot('gw-contract'), isTrue);
    });
  }

  test('root bootstrap reports a reconcile pass that fails', () async {
    final (:session, :logs, repository: _) = await startWithUnreadGateway();
    adapter.gatewayListFailures = 1;
    await expectLater(
      session.prepareConversation('gw-contract'),
      throwsA(isA<HermesRelayTransportException>()),
    );
    expect(adapter.gatewayListFailures, 0);
    expect(reconcileRows(logs), 1);
    final failed = lastFailedRow(logs);
    expect(failed, contains('stage=reconcile_topology'));
    expect(failed, contains('errorCode=provider_network_error'));
    expect(failed, contains('reason=network_unavailable'));
    logs.clear();
    // The failed pass registered nothing, so the retry reconciles again.
    await session.prepareConversation('gw-contract');
    expect(reconcileRows(logs), 1);
    expect(logs.join(), contains('event=api.hermes_root_bootstrap.ok'));
    expect(
      logs.join(),
      isNot(contains('event=api.hermes_root_bootstrap.failed')),
    );
  });

  test('root bootstrap stops when the session is disposed during the '
      'reconcile pass', () async {
    final (:session, :logs, repository: _) = await startWithUnreadGateway();
    final listing = Completer<void>();
    final release = Completer<void>();
    adapter.beforeGatewayList = () {
      listing.complete();
      return release.future;
    };
    // _verifyIdentity() runs right after the pass and throws on a disposed
    // session, so the failed row carries reason=creation_unclassified.
    final outcome = expectLater(
      session.prepareConversation('gw-contract'),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          'relay session disposed',
        ),
      ),
    );
    await listing.future.timeout(const Duration(seconds: 5));
    final disposal = session.dispose(cause: HermesSocketRetireCause.lifecycle);
    release.complete();
    await outcome.timeout(const Duration(seconds: 5));
    await disposal.timeout(const Duration(seconds: 5));
    expect(reconcileRows(logs), 1);
    final failed = lastFailedRow(logs);
    expect(failed, contains('stage=reconcile_topology'));
    expect(failed, contains('reason=creation_unclassified'));
  });

  test(
    'one connect backfills three pre-fix agent threads under one parent',
    () async {
      adapter.sessionMode = true;
      final descriptors = <Map<String, Object?>>[
        for (var i = 1; i <= 3; i++)
          {
            ...sample('descriptor-thread'),
            'conversationId':
                '99999999-9999-4999-8999-${i.toString().padLeft(12, '0')}',
            'threadId':
                '99999999-9999-4999-8999-${i.toString().padLeft(12, '0')}',
            'parentConversationId': device,
            'origin': 'agent_thread',
          },
      ];
      adapter.parentDescriptors = descriptors;
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final repository = DriftHermesMessengerRepository(db);
      // Seed the actual pre-fix shape without relying on descriptor application.
      await repository.bindChannel(
        gatewayId: 'gw-contract',
        localDeviceId: device,
        channelId: device,
        displayName: 'Parent',
      );
      for (final d in descriptors) {
        final remote = d['conversationId']! as String;
        await repository.bindChannel(
          gatewayId: 'gw-contract',
          localDeviceId: device,
          channelId: remote,
          displayName: 'Saved thread',
        );
        await db.customStatement(
          'UPDATE hermes_channel_bindings SET root_channel_id=?, thread_id=?, '
          "route_kind='thread', origin='agent_thread', legacy_channel_id=NULL, remote_revision=1, "
          'remote_parent_known=0, remote_parent_channel_id=NULL WHERE channel_id=?',
          [device, remote, remote],
        );
      }
      final session = HermesRelaySession(
        repository: repository,
        relay: client,
        identityGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('synthetic-parent'),
          currentSupabaseUserId: () => 'synthetic-parent',
        ),
      );
      addTearDown(() async {
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        await repository.settleIconAssignments();
        await db.close();
      });
      await session.start(localDeviceId: device);
      await session.waitForIdle();
      final threads = (await db.select(db.hermesChannelBindings).get())
          .where((r) => r.origin == 'agent_thread')
          .toList();
      expect(threads, hasLength(3));
      for (final thread in threads) {
        expect(thread.remoteParentKnown, isTrue);
        expect(thread.remoteParentChannelId, device);
        expect(thread.remoteRevision, 1);
        expect(thread.displayName, 'Saved thread');
      }
      expect(sockets.connections, hasLength(1));
    },
  );

  test(
    'v3 session uses one receive pump and admits a new UUID without allocating a channel',
    () async {
      adapter.sessionMode = true;
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final repository = DriftHermesMessengerRepository(db);
      final session = HermesRelaySession(
        repository: repository,
        relay: client,
        identityGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('synthetic-v3'),
          currentSupabaseUserId: () => 'synthetic-v3',
        ),
      );
      addTearDown(() async {
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        await db.close();
      });
      await session.start(localDeviceId: device);
      final draft = (await repository.createConversationWithText(
        'gw-contract',
        'A new conversation',
      )).value!;
      for (
        var i = 0;
        i < 100 &&
            !adapter.requests.any((r) => r.uri.path.endsWith('/actions'));
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await session.waitForIdle();
      final actions = adapter.requests
          .where((r) => r.uri.path.endsWith('/actions'))
          .toList();
      expect(actions, hasLength(1));
      expect(
        (actions.single.data as Map)['conversationId'],
        draft.address.remoteConversationId,
      );
      expect((actions.single.data as Map)['channelId'], device);
      expect(
        adapter.requests.where(
          (r) => r.method == 'POST' && r.uri.path.endsWith('/channels'),
        ),
        isEmpty,
      );
      expect(
        (await db.select(db.hermesGatewayAccounts).getSingle()).receiveCursor,
        1,
      );
      expect(
        (await db.select(db.hermesGatewayAccounts).getSingle())
            .acknowledgedCursor,
        1,
      );
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      final reads = adapter.requests
          .where((r) => r.uri.path.endsWith('/conversations'))
          .length;
      sockets.connections.single.controller.add({
        'type': 'live',
        'event': {
          'version': 2,
          'type': 'topology_changed',
          'topologyRevision': 2,
        },
      });
      for (var i = 0; i < 100; i++) {
        if (adapter.requests
                .where((r) => r.uri.path.endsWith('/conversations'))
                .length >
            reads) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await session.waitForIdle();
      expect(
        adapter.requests
            .where((r) => r.uri.path.endsWith('/conversations'))
            .length,
        greaterThan(reads),
      );
      expect(sockets.connections, hasLength(1));
    },
  );

  test('a v3 agent answer ends typing only in the chat it answers', () async {
    adapter.sessionMode = true;
    final clock = DateTime.utc(2026, 11, 19, 12);
    final store = HermesTransientStatusStore(
      now: () => clock,
      // The expiry never runs: a stalled host must not clear a hint mid-test.
      timerFactory: (delay, _) => Timer(delay, () {}),
    );
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final repository = DriftHermesMessengerRepository(db);
    final session = HermesRelaySession(
      repository: repository,
      relay: client,
      identityGuard: SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated('synthetic-v3'),
        currentSupabaseUserId: () => 'synthetic-v3',
      ),
      now: () => clock,
      transientStatusSink: store,
    );
    addTearDown(() async {
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      await store.dispose();
      await db.close();
    });
    await session.start(localDeviceId: device);
    await session.waitForIdle();
    // Two chats of one agent share the root channel; the root's own
    // conversation ID equals that channel.
    const root = '11111111-1111-4111-8111-111111111111';
    final rows = <String, List<HermesTransientStatus?>>{
      root: [],
      conversation: [],
    };
    for (final MapEntry(key: id, value: values) in rows.entries) {
      final subscription = store
          .watch(gatewayId: 'gw-contract', channelId: id)
          .listen(values.add);
      addTearDown(subscription.cancel);
      sockets.connections.single.controller.add({
        'type': 'live',
        'event': {
          ...sample('live-status'),
          'conversationId': id,
          'status': 'typing',
          'expiresAt': clock.millisecondsSinceEpoch + 6000,
        },
      });
    }
    await pumpEventQueue();
    for (final values in rows.values) {
      expect(values.last?.kind, HermesTransientStatusKind.typing);
    }

    final page = sample('events-page');
    final answer = Map<String, Object?>.of(
      (page['events'] as List).single as Map<String, Object?>,
    );
    adapter.laterEvents = (after) => after == '1'
        ? {
            ...page,
            'events': [
              {
                ...answer,
                'eventId': '55555555-5555-4555-8555-555555555555',
                'messageId': '55555555-5555-4555-8555-555555555555',
                'sequence': 2,
                'direction': 'hermes_to_app',
                'content': 'Synthetic answer',
              },
            ],
            'nextCursor': 2,
          }
        : null;
    sockets.connections.single.controller.add(sample('durable-frame'));
    for (
      var i = 0;
      i < 100 &&
          (await db.select(db.hermesGatewayAccounts).getSingle())
                  .acknowledgedCursor !=
              2;
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await session.waitForIdle();

    expect(
      (await db.select(db.hermesGatewayAccounts).getSingle())
          .acknowledgedCursor,
      2,
    );
    expect(rows[conversation]!.last, equals(null));
    expect(rows[root]!.last?.kind, HermesTransientStatusKind.typing);
  });

  test('a malformed v3 typing hint keeps the live socket open', () async {
    adapter.sessionMode = true;
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final clock = DateTime.utc(2026, 11, 19, 12);
    final store = HermesTransientStatusStore(
      now: () => clock,
      // The expiry never runs: a stalled host must not clear a hint mid-test.
      timerFactory: (delay, _) => Timer(delay, () {}),
    );
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final repository = DriftHermesMessengerRepository(db);
    final session = HermesRelaySession(
      repository: repository,
      relay: client,
      identityGuard: SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated('synthetic-v3'),
        currentSupabaseUserId: () => 'synthetic-v3',
      ),
      now: () => clock,
      transientStatusSink: store,
    );
    addTearDown(() async {
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      await store.dispose();
      await db.close();
    });
    await session.start(localDeviceId: device);
    await session.waitForIdle();
    final values = <HermesTransientStatus?>[];
    final subscription = store
        .watch(gatewayId: 'gw-contract', channelId: conversation)
        .listen(values.add);
    addTearDown(subscription.cancel);
    Map<String, Object?> hint(String status) => {
      'type': 'live',
      'event': {
        ...sample('live-status'),
        'status': status,
        'expiresAt': clock.millisecondsSinceEpoch + 6000,
      },
    };
    final socket = sockets.connections.single;

    socket.controller.add(hint('typing'));
    await pumpEventQueue();
    expect(values.last?.kind, HermesTransientStatusKind.typing);
    // 'paused' is outside the strict v3 status union.
    socket.controller
      ..add(hint('paused'))
      ..add(hint('working'));
    await pumpEventQueue();
    await session.waitForIdle();

    expect(sockets.connections, hasLength(1));
    expect(socket.controller.isClosed, isFalse);
    expect(
      values.whereType<HermesTransientStatus>().map((value) => value.kind),
      [HermesTransientStatusKind.typing, HermesTransientStatusKind.working],
    );
    final dropped = logs
        .where(
          (line) => line.contains('event=api.hermes_live_transient.degraded'),
        )
        .toList();
    expect(dropped, [
      allOf(
        contains('operation=hermes_live_transient_drop'),
        contains('provider=hermes'),
        contains('reason=invalid_shape'),
      ),
    ]);
    expect(dropped.single, isNot(contains('paused')));
    expect(dropped.single, isNot(contains(conversation)));
  });

  for (final starting in [true, false]) {
    test(
      starting
          ? 'saved ordinary v3 delete waits while the session provider starts'
          : 'initial saved v3 delete cannot persist with snapshot admission alone',
      () async {
        const gateway = 'gw-contract';
        adapter.sessionMode = true;
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final repository = DriftHermesMessengerRepository(db);
        final session = HermesRelaySession(
          repository: repository,
          relay: client,
          identityGuard: SyncIdentityGuard(
            identity: LocalDataIdentity.authenticated('synthetic-startup'),
            currentSupabaseUserId: () => 'synthetic-startup',
          ),
        );
        await session.start(localDeviceId: device);
        await session.waitForIdle();
        final bound = (await db.select(db.hermesChannelBindings).get())
            .singleWhere((row) => row.channelId == conversation);
        repository.deleteAdmissions.publish(gateway, null);
        if (starting) repository.setConversationAdmission(gateway, null);
        final startup = Completer<HermesRelaySession?>();
        if (!starting) startup.complete(session);
        final scope = ProviderContainer(
          overrides: [
            conversationListProjectionProvider.overrideWithValue(
              ConversationListProjection(db),
            ),
            hermesConversationRepositoryProvider.overrideWithValue(repository),
            hermesRelaySessionProvider.overrideWith((_) => startup.future),
          ],
        );
        final subscription = scope.listen(
          hermesRelaySessionProvider,
          (_, _) {},
        );
        addTearDown(() async {
          if (!startup.isCompleted) startup.complete(null);
          subscription.close();
          scope.dispose();
          await session.dispose(cause: HermesSocketRetireCause.lifecycle);
          await db.close();
        });
        if (!starting) await scope.read(hermesRelaySessionProvider.future);
        expect(scope.read(hermesRelaySessionProvider).isLoading, starting);
        final cancelled = Completer<void>();
        var waited = false;
        final result = scope
            .read(conversationListActionsProvider)
            .delete(
              bound.conversationId,
              allowAdmissionWait: true,
              ownerIsCurrent: () => !cancelled.isCompleted,
              ownerCancelled: cancelled.future,
              onWaiting: () {
                waited = true;
                cancelled.complete();
              },
            );
        await expectLater(
          result,
          throwsA(isA<AsyncOperationCancelledException>()),
        );
        expect(waited, isTrue);
        expect(await db.select(db.hermesConversationMutations).get(), isEmpty);
        expect(
          adapter.requests.where((request) => request.method == 'DELETE'),
          isEmpty,
        );
      },
    );
  }

  test('socket error invalidates a published token before cleanup', () async {
    const gateway = 'gw-contract';
    adapter.sessionMode = true;
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final repository = DriftHermesMessengerRepository(db);
    final session = HermesRelaySession(
      repository: repository,
      relay: client,
      identityGuard: SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated('synthetic-socket-error'),
        currentSupabaseUserId: () => 'synthetic-socket-error',
      ),
    );
    addTearDown(() async {
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      await db.close();
    });
    await session.start(localDeviceId: device);
    await session.waitForIdle();
    expect(repository.deleteAdmissions.current(gateway), isNotNull);
    sockets.connections.last.controller.addError(
      StateError('fixture socket failure'),
    );
    expect(repository.deleteAdmissions.current(gateway), isNull);
  });

  for (final response in ['ok', 'uncertain', 'failed', 'fenced', 'expired']) {
    test('attach and flush share one delete drain after $response', () async {
      const gateway = 'gw-contract';
      adapter.sessionMode = true;
      adapter.deleteResponse = response;
      final scan = _PauseMutationScan();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(scan),
      );
      final repository = DriftHermesMessengerRepository(db);
      final session = HermesRelaySession(
        repository: repository,
        relay: client,
        identityGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('synthetic-delete'),
          currentSupabaseUserId: () => 'synthetic-delete',
        ),
      );
      final releaseSnapshot = Completer<void>();
      final releaseDelete = Completer<void>();
      final cancel = Completer<void>();
      addTearDown(() async {
        if (!cancel.isCompleted) cancel.complete();
        if (!scan.release.isCompleted) scan.release.complete();
        if (!releaseSnapshot.isCompleted) releaseSnapshot.complete();
        if (!releaseDelete.isCompleted) releaseDelete.complete();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        await db.close();
      });
      await session.start(localDeviceId: device);
      await session.waitForIdle();
      final bound = (await db.select(db.hermesChannelBindings).get())
          .singleWhere((row) => row.channelId == conversation);
      expect(repository.deleteAdmissions.current(gateway), isNotNull);

      adapter.gatewayListed = false;
      await session.synchronizeNow();
      expect(repository.deleteAdmissions.current(gateway), isNull);
      expect(repository.hasUsableConversationRoot(gateway), isFalse);

      final waiting = Completer<void>();
      final explicitFlush = Completer<void>();
      var now = DateTime.utc(2026);
      final dispatchBlocked = response == 'fenced' || response == 'expired';
      final actions = ConversationListActions(
        ConversationListProjection(db),
        repository,
        (gatewayId) {
          explicitFlush.complete();
          return session.flushConversationMutations(gatewayId);
        },
        canWaitForDeleteAdmission: () => session.usesConversationThreads,
        now: () => now,
      );
      var ownerCurrent = true;
      final deleting = actions.delete(
        bound.conversationId,
        allowAdmissionWait: true,
        ownerCancelled: cancel.future,
        ownerIsCurrent: () => ownerCurrent,
        onWaiting: waiting.complete,
      );
      await waiting.future.timeout(const Duration(seconds: 3));
      final snapshotRead = Completer<void>();
      adapter.beforeConversationList = () {
        if (!snapshotRead.isCompleted) snapshotRead.complete();
        return releaseSnapshot.future;
      };
      final deleteSent = Completer<void>();
      adapter.beforeDelete = () {
        if (!deleteSent.isCompleted) deleteSent.complete();
        return releaseDelete.future;
      };
      scan.armed = true;
      adapter.gatewayListed = true;
      final refreshing = session.synchronizeNow();
      addTearDown(() async {
        if (!scan.release.isCompleted) scan.release.complete();
        if (!releaseSnapshot.isCompleted) releaseSnapshot.complete();
        if (!releaseDelete.isCompleted) releaseDelete.complete();
        await refreshing;
      });
      await snapshotRead.future.timeout(const Duration(seconds: 3));
      expect(repository.deleteAdmissions.current(gateway), isNull);
      expect(await db.select(db.hermesConversationMutations).get(), isEmpty);
      expect(explicitFlush.isCompleted, isFalse);
      releaseSnapshot.complete();

      await scan.entered.future.timeout(const Duration(seconds: 3));
      await explicitFlush.future.timeout(const Duration(seconds: 3));
      final cancelled = response == 'fenced'
          ? expectLater(
              deleting,
              throwsA(isA<AsyncOperationCancelledException>()),
            )
          : null;
      if (response == 'fenced') ownerCurrent = false;
      if (response == 'expired') now = now.add(const Duration(seconds: 8));
      scan.release.complete();
      if (!dispatchBlocked) {
        await deleteSent.future.timeout(const Duration(seconds: 3));
        expect(scan.count, 1);
      }
      releaseDelete.complete();

      if (cancelled != null) {
        await cancelled;
      } else {
        final result = await deleting;
        if (response == 'expired') {
          expect(result.code, hermesThreadsUnavailable);
        }
        expect(result.outcome, switch (response) {
          'ok' => HermesConversationOutcome.accepted,
          'uncertain' => HermesConversationOutcome.unknown,
          _ => HermesConversationOutcome.rejected,
        });
      }
      await refreshing;
      await session.waitForIdle();
      expect(scan.count, greaterThanOrEqualTo(2));
      final wire = adapter.requests.where(
        (request) => request.method == 'DELETE',
      );
      final mutation = await db
          .select(db.hermesConversationMutations)
          .getSingle();
      if (dispatchBlocked) {
        expect(wire, isEmpty);
      } else {
        expect(
          (wire.single.data as Map)['clientActionId'],
          mutation.clientActionId,
        );
      }
      expect(mutation.lastOutcome, switch (response) {
        'ok' => 'accepted',
        'uncertain' => 'unknown',
        _ => 'rejected',
      });
      if (response == 'ok') expect(mutation.stage, 'submitted');
      final tombstone = await db.select(db.hermesChannelBindings).get();
      expect(
        tombstone
            .singleWhere((row) => row.channelId == conversation)
            .remoteDeletedAt,
        response == 'ok' ? isNotNull : isNull,
      );
      expect(await db.select(db.hermesGatewayAccounts).get(), hasLength(1));
    });
  }

  for (final timing in [
    'before handoff',
    'after token rotation',
    'after selection',
    'after handoff',
    'after uncertain handoff',
    'before an old bearer failure',
    'before its own cancellation',
  ]) {
    test(
      'chatapp-1jdr6: retry saved $timing owns the next DELETE',
      () async {
        const gateway = 'gw-contract';
        final logs = _captureSessionLogs();
        adapter.sessionMode = true;
        final scan = _PauseMutationScan(afterSelect: true);
        final db = AppDatabase.forTesting(
          NativeDatabase.memory().interceptWith(scan),
        );
        final repository = DriftHermesMessengerRepository(db);
        final session = HermesRelaySession(
          repository: repository,
          relay: client,
          identityGuard: SyncIdentityGuard(
            identity: LocalDataIdentity.authenticated('synthetic-retry'),
            currentSupabaseUserId: () => 'synthetic-retry',
          ),
        );
        final firstParked = Completer<void>();
        final releaseFirst = Completer<void>();
        final secondParked = Completer<void>();
        final releaseSecond = Completer<void>();
        final secondSaved = Completer<void>();
        final unexpectedDelete = Completer<String>();
        final afterSelection = timing == 'after selection';
        final uncertain = timing == 'after uncertain handoff';
        final afterHandoff = timing == 'after handoff' || uncertain;
        final rotating = timing == 'after token rotation';
        final bearerFails = timing == 'before an old bearer failure';
        final cancelRetry = timing == 'before its own cancellation';
        final expectedFirstDeletes = afterHandoff ? 1 : 0;
        addTearDown(() async {
          if (!releaseFirst.isCompleted) releaseFirst.complete();
          if (!releaseSecond.isCompleted) releaseSecond.complete();
          if (!scan.release.isCompleted) scan.release.complete();
          await session.dispose(cause: HermesSocketRetireCause.lifecycle);
          await db.close();
        });
        await session.start(localDeviceId: device);
        await session.waitForIdle();
        final bound = (await db.select(db.hermesChannelBindings).get())
            .singleWhere((row) => row.channelId == conversation);
        final admission = repository.deleteAdmissions.current(gateway);
        final socket = sockets.connections.single;
        expect(admission, isNotNull);
        final originalRequests = adapter.requests.where(
          (r) => r.method == 'DELETE',
        );
        final projection = ConversationListProjection(db);
        final first = ConversationListActions(
          projection,
          repository,
          session.flushConversationMutations,
        );
        final second = ConversationListActions(projection, repository, (
          gatewayId,
        ) {
          secondSaved.complete();
          return session.flushConversationMutations(gatewayId);
        });
        var firstCurrent = true;
        scan.armed = afterSelection;
        if (afterHandoff) {
          if (uncertain) adapter.deleteResponse = 'uncertain';
          adapter.beforeDelete = () {
            firstParked.complete();
            return releaseFirst.future;
          };
        } else if (!afterSelection) {
          auth.beforeToken = () {
            firstParked.complete();
            return releaseFirst.future;
          };
        }
        final firstResult = first.delete(
          bound.conversationId,
          allowAdmissionWait: true,
          ownerIsCurrent: () => firstCurrent,
        );
        final firstDone = expectLater(
          firstResult,
          throwsA(isA<AsyncOperationCancelledException>()),
        );
        await (afterSelection ? scan.entered.future : firstParked.future);
        expect(originalRequests, hasLength(expectedFirstDeletes));
        final old = await db.select(db.hermesConversationMutations).getSingle();
        firstCurrent = false;
        Future<void>? refreshing;
        if (rotating) {
          final admissions = repository.deleteAdmissions;
          final replaced = admissions.changesFor(gateway).firstWhere((_) {
            final current = admissions.current(gateway);
            return current != null && !identical(current, admission);
          });
          refreshing = session.synchronizeNow();
          refreshing.ignore();
          await replaced;
          await refreshing;
        }
        var retryCurrent = true;
        final retry = second.delete(
          bound.conversationId,
          allowAdmissionWait: true,
          ownerIsCurrent: () => retryCurrent,
        );
        final retryDone = cancelRetry
            ? expectLater(
                retry,
                throwsA(isA<AsyncOperationCancelledException>()),
              )
            : null;
        retry.ignore();
        await secondSaved.future;
        final saved = await db
            .select(db.hermesConversationMutations)
            .getSingle();
        expect(saved.clientActionId, old.clientActionId);
        final current = repository.deleteAdmissions.current(gateway);
        expect(current, rotating ? isNot(same(admission)) : same(admission));
        expect(current?.deviceGeneration, admission?.deviceGeneration);
        expect(current?.capabilityRevision, admission?.capabilityRevision);
        expect(sockets.connections.single, same(socket));

        if (afterHandoff) {
          adapter.beforeDelete = null;
        } else {
          adapter.beforeDelete = () async {
            if (!secondParked.isCompleted && !unexpectedDelete.isCompleted) {
              unexpectedDelete.complete('first sent');
            }
          };
        }
        auth.beforeToken = () {
          // With a selected stale row, a bearer check in scan 1 is itself proof
          // that the first invocation still claimed the replacement's row.
          if (afterSelection && scan.count == 1) {
            unexpectedDelete.complete('first claimed the replacement');
            return Future<void>.value();
          }
          secondParked.complete();
          return releaseSecond.future;
        };
        if (afterSelection) scan.release.complete();
        if (bearerFails) auth.failNextToken = true;
        releaseFirst.complete();
        final next = await Future.any([
          secondParked.future.then((_) => 'retry parked'),
          unexpectedDelete.future,
          retry.then((result) => 'retry completed with ${result.outcome}'),
        ]);
        expect(next, 'retry parked');
        expect(originalRequests, hasLength(expectedFirstDeletes));
        final retryClaim = await db
            .select(db.hermesConversationMutations)
            .getSingle();
        expect(retryClaim.lastOutcome, 'unknown');
        expect(
          (jsonDecode(retryClaim.payload) as Map)[hermesDeleteFenceRequired],
          isTrue,
        );
        expect(saved.attemptFence, old.attemptFence + 1);
        expect(retryClaim.attemptFence, saved.attemptFence + 1);
        adapter.deleteResponse = 'ok';
        if (cancelRetry) retryCurrent = false;
        releaseSecond.complete();
        if (retryDone == null) {
          expect((await retry).outcome, HermesConversationOutcome.accepted);
        } else {
          await retryDone;
        }
        await firstDone;
        await refreshing;
        await session.waitForIdle();
        final settled = await db
            .select(db.hermesConversationMutations)
            .getSingle();
        expect(settled.lastOutcome, cancelRetry ? 'rejected' : 'accepted');
        if (!afterSelection && !afterHandoff) {
          expect(
            logs,
            contains(
              _deleteDispatchRefusal(
                bearerFails
                    ? 'before_handoff_transport_failure'
                    : 'admission_revoked',
                attempt: old.attemptFence,
                errorCode: bearerFails
                    ? AppErrorCode.providerAuthenticationFailed
                    : AppErrorCode.hermesDeleteRemoteUnavailable,
              ),
            ),
          );
        }
        if (cancelRetry) {
          expect(
            logs,
            contains(
              _deleteDispatchRefusal(
                'admission_revoked',
                attempt: retryClaim.attemptFence,
              ),
            ),
          );
        }
        final binding = (await db.select(db.hermesChannelBindings).get())
            .singleWhere((row) => row.channelId == conversation);
        expect(binding.remoteDeletedAt, cancelRetry ? isNull : isNotNull);
        if (cancelRetry) {
          expect(originalRequests, isEmpty);
          expect(
            (jsonDecode(settled.payload) as Map)[hermesDeleteFenceRequired],
            isTrue,
          );
        } else {
          expect(originalRequests, hasLength(expectedFirstDeletes + 1));
          expect(
            originalRequests
                .map((r) => (r.data as Map)['clientActionId'])
                .toSet(),
            {old.clientActionId},
          );
        }
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
  }

  test(
    'chatapp-1jdr6: route return cannot send a locally erased delete',
    () async {
      const gateway = 'gw-contract';
      adapter.sessionMode = true;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final scan = _PauseMutationScan(afterSelect: true);
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(scan),
      );
      var repository = DriftHermesMessengerRepository(db);
      HermesRelaySession attach() => HermesRelaySession(
        repository: repository,
        relay: client,
        identityGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('synthetic-route'),
          currentSupabaseUserId: () => 'synthetic-route',
        ),
      );
      var session = attach();
      addTearDown(() async {
        if (!scan.release.isCompleted) scan.release.complete();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        await db.close();
      });
      await session.start(localDeviceId: device);
      await session.waitForIdle();
      final bound = (await db.select(db.hermesChannelBindings).get())
          .singleWhere((row) => row.channelId == conversation);
      final address = (await repository.conversationMutationAddress(
        bound.conversationId,
      ))!;
      scan.armed = true;
      final saved = await repository.persistGuardedConversationDelete(
        bound.conversationId,
        canWrite: () => true,
        expected: (
          address: address,
          admission: repository.deleteAdmissions.current(gateway),
        ),
      );
      expect(saved.outcome, HermesConversationOutcome.pending);
      final retirement = session.dispose(
        cause: HermesSocketRetireCause.lifecycle,
      );
      scan.release.complete();
      await retirement;
      await deleteHermesChat(
        conversationId: bound.conversationId,
        repository: repository,
        remoteDeleteAvailable: (_) async =>
            throw const HermesConversationDeleteUnavailable(
              AppErrorCode.hermesDeleteBindingMissing,
            ),
        usesE2e: (_) async => throw StateError('route unavailable'),
        deleteChannel: (_, _) async => throw StateError('route unavailable'),
        deleteConversation: (_) async => throw StateError('route unavailable'),
        requireCurrent: () {},
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.hermes_chat_action.degraded'),
            contains('operation=delete_remote_copy'),
            contains('errorCode=hermes_delete_binding_missing'),
          ),
        ),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.hermes_chat_action.ok'),
            contains('operation=delete_local_copy'),
          ),
        ),
      );
      repository = DriftHermesMessengerRepository(db);
      session = attach();
      await session.start(localDeviceId: device);
      await session.waitForIdle();
      expect(adapter.requests.where((r) => r.method == 'DELETE'), isEmpty);
      final erased = await db
          .select(db.hermesConversationMutations)
          .getSingle();
      expect(erased.lastOutcome, 'rejected');
      expect(
        (jsonDecode(erased.payload) as Map)[hermesDeleteFenceRequired],
        isTrue,
      );
      expect(
        (await db.select(db.hermesChannelBindings).get())
            .singleWhere((row) => row.channelId == conversation)
            .remoteDeletedAt,
        isNotNull,
      );
    },
  );

  for (final rollback in [false, true]) {
    test(
      rollback
          ? 'chatapp-1jdr6: a failed replacement COMMIT cannot revive the old handoff'
          : 'a replacement committing after cancellation settles its own fence',
      () async {
        const gateway = 'gw-contract';
        final logs = _captureSessionLogs();
        adapter.sessionMode = true;
        final commit = _PauseMutationCommit(
          replacement: true,
          failCommit: rollback,
        );
        final db = AppDatabase.forTesting(
          NativeDatabase.memory().interceptWith(commit),
        );
        final repository = DriftHermesMessengerRepository(
          db,
          historyDiagnostics: recordHermesHistoryDiagnostic,
        );
        final session = HermesRelaySession(
          repository: repository,
          relay: client,
          identityGuard: SyncIdentityGuard(
            identity: LocalDataIdentity.authenticated('synthetic-commit-retry'),
            currentSupabaseUserId: () => 'synthetic-commit-retry',
          ),
        );
        final bearerPending = Completer<void>();
        final releaseBearer = Completer<void>();
        final bearerReturned = Completer<void>();
        addTearDown(() async {
          if (!commit.release.isCompleted) commit.release.complete();
          if (!releaseBearer.isCompleted) releaseBearer.complete();
          await session.dispose(cause: HermesSocketRetireCause.lifecycle);
          await db.close();
        });
        await session.start(localDeviceId: device);
        await session.waitForIdle();
        final socket = sockets.connections.single;
        final bound = (await db.select(db.hermesChannelBindings).get())
            .singleWhere((row) => row.channelId == conversation);
        final projection = ConversationListProjection(db);
        final first = ConversationListActions(
          projection,
          repository,
          session.flushConversationMutations,
        );
        var firstCurrent = true;
        auth.beforeToken = () {
          bearerPending.complete();
          return releaseBearer.future;
        };
        final firstDone = expectLater(
          first.delete(
            bound.conversationId,
            allowAdmissionWait: true,
            ownerIsCurrent: () => firstCurrent,
          ),
          throwsA(isA<AsyncOperationCancelledException>()),
        );
        await bearerPending.future;
        final old = await db.select(db.hermesConversationMutations).getSingle();
        firstCurrent = false;
        var retryWakeCount = 0;
        var retryCurrent = true;
        final second = ConversationListActions(projection, repository, (
          gatewayId,
        ) {
          retryWakeCount++;
          return session.flushConversationMutations(gatewayId);
        });
        commit.armed = true;
        final secondDone = expectLater(
          second.delete(
            bound.conversationId,
            allowAdmissionWait: true,
            ownerIsCurrent: () => retryCurrent,
          ),
          rollback
              ? throwsA(isA<StateError>())
              : throwsA(isA<AsyncOperationCancelledException>()),
        );
        await commit.entered.future;
        auth.onBearerRead = bearerReturned.complete;
        releaseBearer.complete();
        await bearerReturned.future;
        // The guard runs immediately after the bearer continuation, with COMMIT
        // still held. Give Dio's adapter dispatch a turn before cancelling B.
        await Future<void>(() {});
        expect(adapter.requests.where((r) => r.method == 'DELETE'), isEmpty);
        retryCurrent = false;
        commit.release.complete();

        await firstDone;
        await secondDone;
        await session.waitForIdle();
        expect(retryWakeCount, 0);
        expect(commit.replacementUpdateSeen, isTrue);
        expect(sockets.connections.single, same(socket));
        expect(repository.deleteAdmissions.current(gateway), isNotNull);
        expect(adapter.requests.where((r) => r.method == 'DELETE'), isEmpty);
        final settled = await db
            .select(db.hermesConversationMutations)
            .getSingle();
        expect(settled.clientActionId, old.clientActionId);
        expect(settled.attemptFence, old.attemptFence + (rollback ? 0 : 2));
        expect(
          logs,
          contains(
            _deleteDispatchRefusal(
              'admission_revoked',
              attempt: settled.attemptFence,
            ),
          ),
        );
        expect(settled.lastOutcome, 'rejected');
        expect(
          (jsonDecode(settled.payload) as Map)[hermesDeleteFenceRequired],
          isTrue,
        );
        expect(
          (await repository.loadConversationAddress(
            bound.conversationId,
          )).outcome,
          HermesConversationOutcome.accepted,
        );
        expect(
          (await db.select(db.hermesChannelBindings).get())
              .singleWhere((row) => row.channelId == conversation)
              .remoteDeletedAt,
          isNull,
        );
        if (rollback) {
          final retried = await second.delete(
            bound.conversationId,
            allowAdmissionWait: true,
          );
          expect(retried.outcome, HermesConversationOutcome.accepted);
          expect(retried.value?.clientActionId, isNot(old.clientActionId));
          expect(
            adapter.requests.where((r) => r.method == 'DELETE'),
            hasLength(1),
          );
        }
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
  }

  test(
    'chatapp-1jdr6: re-guarding revokes an ordinary replay before HTTP',
    () async {
      adapter.sessionMode = true;
      final scan = _PauseMutationScan(afterSelect: true);
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(scan),
      );
      final repository = DriftHermesMessengerRepository(db);
      HermesRelaySession attach() => HermesRelaySession(
        repository: repository,
        relay: client,
        identityGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('synthetic-replay'),
          currentSupabaseUserId: () => 'synthetic-replay',
        ),
      );
      var session = attach();
      final releaseReplay = Completer<void>();
      final replayParked = Completer<void>();
      addTearDown(() async {
        if (!scan.release.isCompleted) scan.release.complete();
        if (!releaseReplay.isCompleted) releaseReplay.complete();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        await db.close();
      });
      await session.start(localDeviceId: device);
      await session.waitForIdle();
      final bound = (await db.select(db.hermesChannelBindings).get())
          .singleWhere((row) => row.channelId == conversation);
      final projection = ConversationListProjection(db);
      final first = ConversationListActions(
        projection,
        repository,
        session.flushConversationMutations,
      );
      adapter.deleteResponse = 'uncertain';
      expect(
        (await first.delete(
          bound.conversationId,
          allowAdmissionWait: true,
        )).outcome,
        HermesConversationOutcome.unknown,
      );
      final requests = adapter.requests.where((r) => r.method == 'DELETE');
      final uncertain = await db
          .select(db.hermesConversationMutations)
          .getSingle();
      expect(requests, hasLength(1));
      expect(
        (jsonDecode(uncertain.payload) as Map)[hermesDeleteFenceRequired],
        isNull,
      );
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);

      session = attach();
      adapter.deleteResponse = 'ok';
      scan.armed = true;
      final starting = session.start(localDeviceId: device);
      starting.ignore();
      await scan.entered.future;
      await starting;
      auth.beforeToken = () {
        replayParked.complete();
        return releaseReplay.future;
      };
      scan.release.complete();
      await replayParked.future;
      final retrySaved = Completer<void>();
      final retryParked = Completer<void>();
      final unexpectedReplay = Completer<void>();
      final releaseRetry = Completer<void>();
      addTearDown(() {
        if (!releaseRetry.isCompleted) releaseRetry.complete();
      });
      final retry = ConversationListActions(projection, repository, (
        gatewayId,
      ) {
        retrySaved.complete();
        return session.flushConversationMutations(gatewayId);
      }).delete(bound.conversationId, allowAdmissionWait: true);
      retry.ignore();
      await retrySaved.future;
      auth.beforeToken = () {
        retryParked.complete();
        return releaseRetry.future;
      };
      adapter.beforeDelete = () async {
        if (!retryParked.isCompleted) unexpectedReplay.complete();
      };
      releaseReplay.complete();
      expect(
        await Future.any([
          retryParked.future.then((_) => 'retry parked'),
          unexpectedReplay.future.then((_) => 'ordinary replay sent'),
          retry.then((result) => 'retry completed with ${result.outcome}'),
        ]),
        'retry parked',
      );
      expect(requests, hasLength(1));
      releaseRetry.complete();
      expect((await retry).outcome, HermesConversationOutcome.accepted);
      await starting;
      expect(requests, hasLength(2));
      expect(requests.map((r) => (r.data as Map)['clientActionId']).toSet(), {
        uncertain.clientActionId,
      });
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  for (final (label, reconnect, replayUncertain) in [
    ('replays after early reconnect catch-up', true, false),
    ('replays after the same socket resumes topology', false, false),
    ('deduplicates an uncertain handoff after topology resumes', false, true),
  ]) {
    test('ordinary DELETE $label', () async {
      const gateway = 'gw-contract';
      final logs = _captureSessionLogs();
      adapter.sessionMode = true;
      var now = DateTime.utc(2026);
      final scan = _PauseMutationScan(afterSelect: true);
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(scan),
      );
      final repository = DriftHermesMessengerRepository(db, now: () => now);
      HermesRelaySession attach() => HermesRelaySession(
        repository: repository,
        relay: client,
        identityGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('synthetic-replay'),
          currentSupabaseUserId: () => 'synthetic-replay',
        ),
        reconnectDelays: const [Duration.zero],
        topologyRefreshInterval: const Duration(days: 1),
      );
      var session = attach();
      final recoveryParked = Completer<void>();
      final releaseRecovery = Completer<void>();
      final bearerParked = Completer<void>();
      final releaseBearer = Completer<void>();
      addTearDown(() async {
        if (!scan.release.isCompleted) scan.release.complete();
        if (!releaseRecovery.isCompleted) releaseRecovery.complete();
        if (!releaseBearer.isCompleted) releaseBearer.complete();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        await db.close();
      });
      await session.start(localDeviceId: device);
      await session.waitForIdle();
      final bound = (await db.select(db.hermesChannelBindings).get())
          .singleWhere((row) => row.channelId == conversation);
      final mutations = db.select(db.hermesConversationMutations);
      final requests = adapter.requests.where((r) => r.method == 'DELETE');
      adapter.deleteResponse = 'uncertain';
      expect(
        (await ConversationListActions(
          ConversationListProjection(db),
          repository,
          session.flushConversationMutations,
        ).delete(bound.conversationId, allowAdmissionWait: true)).outcome,
        HermesConversationOutcome.unknown,
      );
      final uncertain = await mutations.getSingle();
      expect(
        (jsonDecode(uncertain.payload) as Map)[hermesDeleteFenceRequired],
        isNull,
      );
      expect(requests, hasLength(1));

      now = now.add(const Duration(seconds: 1));
      final refused = mutations.watchSingle().firstWhere(
        (row) => row.updatedAt.isAfter(uncertain.updatedAt),
      );
      adapter.deleteResponse = 'ok';
      Future<void> parkRecovery() {
        if (recoveryParked.isCompleted) return Future<void>.value();
        recoveryParked.complete();
        return releaseRecovery.future;
      }

      Future<void>? refreshing;
      if (reconnect) {
        adapter.beforeEvents = parkRecovery;
        await sockets.connections.single.close();
      } else {
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        session = attach();
        scan.armed = true;
        final starting = session.start(localDeviceId: device);
        starting.ignore();
        await scan.entered.future;
        await starting;
        auth.beforeToken = () {
          bearerParked.complete();
          return releaseBearer.future;
        };
        scan.release.complete();
        await bearerParked.future;
        adapter.beforeConversationList = parkRecovery;
        refreshing = session.synchronizeNow();
        refreshing.ignore();
      }
      await recoveryParked.future;
      final pausedSocket = sockets.connections.last;
      expect(sockets.connections, hasLength(2));
      if (!reconnect) releaseBearer.complete();
      final duringPause = await refused;
      expect(duringPause.lastOutcome, 'unknown');
      expect(duringPause.attemptFence, uncertain.attemptFence + 1);
      expect(
        logs,
        contains(
          _deleteDispatchRefusal(
            'recovery_paused',
            attempt: duringPause.attemptFence,
          ),
        ),
      );
      expect(requests, hasLength(1));

      if (replayUncertain) adapter.deleteResponse = 'uncertain';
      releaseRecovery.complete();
      await refreshing;
      await session.waitForIdle();
      expect(sockets.connections, hasLength(2));
      expect(sockets.connections.last, same(pausedSocket));
      expect(
        (await mutations.getSingle()).lastOutcome,
        replayUncertain ? 'unknown' : 'accepted',
      );
      expect(
        (await db.select(db.hermesChannelBindings).get())
            .singleWhere((row) => row.channelId == conversation)
            .remoteDeletedAt,
        replayUncertain ? isNull : isNotNull,
      );
      expect(requests, hasLength(2));
      await session.flushConversationMutations(gateway);
      expect(requests, hasLength(2));
      expect(requests.map((r) => (r.data as Map)['clientActionId']).toSet(), {
        uncertain.clientActionId,
      });
    }, timeout: const Timeout(Duration(seconds: 20)));
  }

  for (final switchOwner in [false, true]) {
    test(
      switchOwner
          ? 'chatapp-1jdr6: real session retirement revokes the old account handoff'
          : 'chatapp-1jdr6: a reopened journal cannot dispatch a saved consent',
      () async {
        const gateway = 'gw-contract';
        const firstOwner = 'synthetic-first-account';
        const nextOwner = 'synthetic-next-account';
        var account = firstOwner;
        final logs = _captureSessionLogs();
        adapter.sessionMode = true;
        final directory = await Directory.systemTemp.createTemp(
          'hermes-delete-journal-',
        );
        final file = File('${directory.path}/journal.sqlite');
        final scan = _PauseMutationScan(afterSelect: true);
        var db = AppDatabase.forTesting(
          NativeDatabase(file).interceptWith(scan),
        );
        var repository = DriftHermesMessengerRepository(db);
        HermesRelaySession attach(String owner) => HermesRelaySession(
          repository: repository,
          relay: client,
          identityGuard: SyncIdentityGuard(
            identity: LocalDataIdentity.authenticated(owner),
            currentSupabaseUserId: () => account,
          ),
        );
        var session = attach(firstOwner);
        final parked = Completer<void>();
        final releaseBearer = Completer<void>();
        addTearDown(() async {
          if (!scan.release.isCompleted) scan.release.complete();
          if (!releaseBearer.isCompleted) releaseBearer.complete();
          await session.dispose(cause: HermesSocketRetireCause.lifecycle);
          await db.close();
          await directory.delete(recursive: true);
        });
        await session.start(localDeviceId: device);
        await session.waitForIdle();
        final bound = (await db.select(db.hermesChannelBindings).get())
            .singleWhere((row) => row.channelId == conversation);
        final address = (await repository.conversationMutationAddress(
          bound.conversationId,
        ))!;
        if (switchOwner) {
          auth.beforeToken = () {
            parked.complete();
            return releaseBearer.future;
          };
        } else {
          scan.armed = true;
        }
        final saved = await repository.persistGuardedConversationDelete(
          bound.conversationId,
          canWrite: () => true,
          expected: (
            address: address,
            admission: repository.deleteAdmissions.current(gateway),
          ),
        );
        expect(saved.outcome, HermesConversationOutcome.pending);
        final draining = session.flushConversationMutations(gateway);
        draining.ignore();
        await (switchOwner ? parked.future : scan.entered.future);
        final before = await db
            .select(db.hermesConversationMutations)
            .getSingle();
        expect(before.lastOutcome, switchOwner ? 'unknown' : 'pending');
        if (switchOwner) account = nextOwner;
        final retiring = session.dispose(
          cause: HermesSocketRetireCause.lifecycle,
        );
        releaseBearer.complete();
        scan.release.complete();
        await retiring;
        await db.close();

        // Even when a test exposes the exact old journal to the new repository,
        // readiness plus a marked row cannot authorize a DELETE.
        db = AppDatabase.forTesting(NativeDatabase(file));
        repository = DriftHermesMessengerRepository(db);
        session = attach(account);
        await session.start(localDeviceId: device);
        await session.waitForIdle();
        final refused = await db
            .select(db.hermesConversationMutations)
            .getSingle();
        expect(adapter.requests.where((r) => r.method == 'DELETE'), isEmpty);
        expect(refused.clientActionId, before.clientActionId);
        expect(refused.lastOutcome, 'rejected');
        expect(
          logs,
          contains(
            _deleteDispatchRefusal(
              'admission_revoked',
              attempt: refused.attemptFence,
            ),
          ),
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=api.hermes_live_socket.observed'),
              contains('operation=socket_retire'),
              contains('cause=lifecycle'),
            ),
          ),
        );
        expect(
          (jsonDecode(refused.payload) as Map)[hermesDeleteFenceRequired],
          isTrue,
        );
        final retry = await ConversationListActions(
          ConversationListProjection(db),
          repository,
          session.flushConversationMutations,
        ).delete(bound.conversationId, allowAdmissionWait: true);
        expect(retry.outcome, HermesConversationOutcome.accepted);
        expect(retry.value?.clientActionId, isNot(before.clientActionId));
        expect(
          adapter.requests.where((r) => r.method == 'DELETE'),
          hasLength(1),
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
  }

  for (final retire in [false, true]) {
    test(
      retire
          ? 'chatapp-e48lb: an owner retiring during the token check stops the DELETE'
          : 'chatapp-e48lb: a current owner sends one DELETE after the token check',
      () async {
        const gateway = 'gw-contract';
        adapter.sessionMode = true;
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final repository = DriftHermesMessengerRepository(db);
        final session = HermesRelaySession(
          repository: repository,
          relay: client,
          identityGuard: SyncIdentityGuard(
            identity: LocalDataIdentity.authenticated('synthetic-handoff'),
            currentSupabaseUserId: () => 'synthetic-handoff',
          ),
        );
        final release = Completer<void>();
        addTearDown(() async {
          if (!release.isCompleted) release.complete();
          await session.dispose(cause: HermesSocketRetireCause.lifecycle);
          await db.close();
        });
        await session.start(localDeviceId: device);
        await session.waitForIdle();
        final bound = (await db.select(db.hermesChannelBindings).get())
            .singleWhere((row) => row.channelId == conversation);
        expect(repository.deleteAdmissions.current(gateway), isNotNull);
        final actions = ConversationListActions(
          ConversationListProjection(db),
          repository,
          session.flushConversationMutations,
          canWaitForDeleteAdmission: () => session.usesConversationThreads,
        );
        // The drain's own fence has passed once the bearer check is awaited.
        final tokenPending = Completer<void>();
        auth.beforeToken = () {
          tokenPending.complete();
          return release.future;
        };
        var ownerCurrent = true;
        final deleting = actions.delete(
          bound.conversationId,
          allowAdmissionWait: true,
          ownerCancelled: Completer<void>().future,
          ownerIsCurrent: () => ownerCurrent,
        );
        final cancelled = retire
            ? expectLater(
                deleting,
                throwsA(isA<AsyncOperationCancelledException>()),
              )
            : null;
        await tokenPending.future.timeout(const Duration(seconds: 3));
        final pending = await db
            .select(db.hermesConversationMutations)
            .getSingle();
        expect(pending.lastOutcome, 'unknown');
        expect(adapter.requests.where((r) => r.method == 'DELETE'), isEmpty);
        if (retire) ownerCurrent = false;
        release.complete();
        if (cancelled != null) {
          await cancelled;
        } else {
          expect((await deleting).outcome, HermesConversationOutcome.accepted);
        }
        await session.waitForIdle();
        final wire = adapter.requests.where((r) => r.method == 'DELETE');
        final mutation = await db
            .select(db.hermesConversationMutations)
            .getSingle();
        expect(wire, hasLength(retire ? 0 : 1));
        // A refusal at the HTTP handoff is the drain's own refusal: rejected,
        // with the saved fence marker kept, and the history left intact.
        expect(mutation.lastOutcome, retire ? 'rejected' : 'accepted');
        expect(
          (jsonDecode(mutation.payload) as Map)[hermesDeleteFenceRequired],
          retire ? isTrue : anything,
        );
        expect(
          (await db.select(db.hermesChannelBindings).get())
              .singleWhere((row) => row.channelId == conversation)
              .remoteDeletedAt,
          retire ? isNull : isNotNull,
        );
      },
    );
  }

  for (final scenario in [
    'account retirement',
    'waiting owner retirement',
    'journal failure after waiting owner retirement',
    'journal failure on readiness change',
    'journal failure at deadline',
    'snapshot confirmation',
    'snapshot confirmation after readiness deadline',
    'deadline',
    'readiness',
    'valid',
  ]) {
    test('chatapp-22m61: guarded delete COMMIT with $scenario', () async {
      const gateway = 'gw-contract';
      const firstOwner = 'synthetic-commit';
      final journalFailure =
          scenario == 'journal failure after waiting owner retirement';
      // #1636: the caller is still waiting when the settlement fails.
      final waitingJournalFailure =
          scenario == 'journal failure on readiness change' ||
          scenario == 'journal failure at deadline';
      final settlementFails = journalFailure || waitingJournalFailure;
      final snapshotAfterDeadline =
          scenario == 'snapshot confirmation after readiness deadline';
      final snapshotConfirms =
          scenario == 'snapshot confirmation' || snapshotAfterDeadline;
      final retires =
          journalFailure ||
          scenario == 'account retirement' ||
          scenario == 'waiting owner retirement';
      final waitsForReadiness =
          snapshotAfterDeadline ||
          journalFailure ||
          scenario == 'waiting owner retirement' ||
          scenario == 'journal failure on readiness change' ||
          scenario == 'readiness';
      final identity = LocalDataIdentity.authenticated(firstOwner);
      final barrier = LocalDataWorkAdmissionBarrier(identity);
      final ownerGeneration = barrier.captureGeneration(identity);
      final ownerCancelled = Completer<void>();
      final removeHook = barrier.addCloseHook(
        () async => ownerCancelled.complete(),
      );
      addTearDown(removeHook);
      adapter.sessionMode = true;
      final commit = _PauseMutationCommit()..failSettlement = settlementFails;
      final directory = await Directory.systemTemp.createTemp(
        'hermes-guarded-delete-commit-',
      );
      final journal = File('${directory.path}/journal.sqlite');
      var db = AppDatabase.forTesting(
        NativeDatabase(journal).interceptWith(commit),
      );
      final repository = DriftHermesMessengerRepository(
        db,
        historyDiagnostics: recordHermesHistoryDiagnostic,
      );
      var account = firstOwner;
      HermesRelaySession attach(DriftHermesMessengerRepository repository) =>
          HermesRelaySession(
            repository: repository,
            relay: client,
            identityGuard: SyncIdentityGuard(
              identity: identity,
              currentSupabaseUserId: () => account,
            ),
          );
      var session = attach(repository);
      addTearDown(() async {
        if (!commit.release.isCompleted) commit.release.complete();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        await barrier.closeAndWait();
        await db.close();
        await directory.delete(recursive: true);
      });
      await session.start(localDeviceId: device);
      await session.waitForIdle();
      final bound = (await db.select(db.hermesChannelBindings).get())
          .singleWhere((row) => row.channelId == conversation);
      final admissions = repository.deleteAdmissions;
      final ready = admissions.current(gateway);
      expect(ready, isNotNull);
      if (waitsForReadiness) admissions.publish(gateway, null);
      final logs = _captureSessionLogs();
      var now = DateTime.utc(2026);
      var waits = 0;
      var wakes = 0;
      final actions = ConversationListActions(
        ConversationListProjection(db),
        repository,
        (gatewayId) {
          wakes++;
          return session.flushConversationMutations(gatewayId);
        },
        canWaitForDeleteAdmission: () => session.usesConversationThreads,
        deleteWriteAdmission: PartitionWriteAdmission(
          identity: identity,
          barrier: barrier,
        ),
        now: () => now,
      );
      commit.armed = true;
      final deleting = actions.delete(
        bound.conversationId,
        allowAdmissionWait: true,
        ownerCancelled: ownerCancelled.future,
        ownerIsCurrent: () =>
            account == firstOwner &&
            barrier.isCurrentGeneration(identity, ownerGeneration),
        onWaiting: () {
          waits++;
          admissions.publish(gateway, ready);
        },
      );
      final cancelled = retires
          ? expectLater(
              deleting,
              throwsA(
                isA<AsyncOperationCancelledException>().having(
                  (error) => error.reason,
                  'reason',
                  'conversation_owner_changed',
                ),
              ),
            )
          : null;
      final settlementFailure = waitingJournalFailure
          ? expectLater(
              deleting,
              throwsA(
                isA<StateError>().having(
                  (error) => error.message,
                  'message',
                  'synthetic journal settlement I/O failure',
                ),
              ),
            )
          : null;
      await commit.entered.future.timeout(const Duration(seconds: 3));
      Future<void>? drained;
      Future<HermesConversationResult<void>>? snapshot;
      switch (scenario) {
        case 'account retirement':
        case 'waiting owner retirement':
        case 'journal failure after waiting owner retirement':
          account = 'synthetic-next-account';
          var closed = false;
          drained = barrier.closeAndWait().then((_) => closed = true);
          await ownerCancelled.future;
          await session.dispose(cause: HermesSocketRetireCause.lifecycle);
          if (waitsForReadiness) await cancelled;
          expect(closed, isFalse);
          expect(admissions.current(gateway), isNull);
        case 'snapshot confirmation':
        case 'snapshot confirmation after readiness deadline':
          if (snapshotAfterDeadline) now = now.add(const Duration(seconds: 9));
          admissions.publish(gateway, null);
          // A separate snapshot is queued while the delete transaction is
          // committing. Let it finish before the foreground save resumes.
          final applying = repository.applyConversationSnapshot(
            HermesConversationSnapshot(
              gatewayId: gateway,
              deviceGeneration: generation,
              capabilityRevision: ready!.capabilityRevision,
              topologyRevision: 2,
              conversations: [
                HermesConversationSnapshotEntry(
                  address: const HermesConversationAddress(
                    gatewayId: gateway,
                    rootChannelId: device,
                    remoteConversationId: conversation,
                  ),
                  threadId: conversation,
                  legacyChannelId: null,
                  parentConversationId: null,
                  title: null,
                  origin: HermesConversationOrigin.user,
                  jobId: null,
                  deleted: true,
                  createdAt: now,
                  updatedAt: now,
                  revision: bound.remoteRevision + 1,
                ),
              ],
            ),
          );
          snapshot = applying;
          commit.afterCommit = () async {
            await applying;
          };
        case 'deadline':
        case 'journal failure at deadline':
          now = now.add(const Duration(seconds: 9));
        case 'readiness':
        case 'journal failure on readiness change':
          admissions.publish(gateway, null);
      }

      commit.release.complete();
      if (snapshot != null) {
        expect((await snapshot).outcome, HermesConversationOutcome.accepted);
      }
      HermesConversationMutation? accepted;
      if (cancelled != null) {
        await cancelled;
        await drained;
      } else if (settlementFailure != null) {
        await settlementFailure;
      } else {
        final result = await deleting;
        if (scenario == 'valid' || snapshotConfirms) {
          expect(result.outcome, HermesConversationOutcome.accepted);
          accepted = result.value;
        } else {
          // The current owner's existing unreachable/Retry feedback uses
          // this reason. A committed refusal must not enter readiness wait.
          expect(result, hermesCommittedDeleteRefusal);
          expect(result.code, hermesThreadsUnavailable);
        }
      }
      final valid = scenario == 'valid';
      final mutation = await db
          .select(db.hermesConversationMutations)
          .getSingle();
      final requests = adapter.requests.where((r) => r.method == 'DELETE');
      expect(requests, hasLength(valid ? 1 : 0));
      expect(waits, waitsForReadiness ? 1 : 0);
      expect(wakes, valid ? 1 : 0);
      expect(
        mutation.lastOutcome,
        settlementFails
            ? 'pending'
            : (valid || snapshotConfirms ? 'accepted' : 'rejected'),
      );
      final binding = (await db.select(db.hermesChannelBindings).get())
          .singleWhere((row) => row.channelId == conversation);
      expect(
        binding.remoteDeletedAt,
        valid || snapshotConfirms ? isNotNull : isNull,
      );
      if (valid || snapshotConfirms) {
        expect(accepted?.clientActionId, mutation.clientActionId);
        return;
      }
      if (journalFailure) {
        expect(commit.settlementFailed, isTrue);
        expect(
          logs,
          contains(
            allOf(
              contains('event=sync.hermes_session.failed'),
              contains('operation=conversation_delete_dispatch'),
              contains('reason=journal_settlement_failed'),
              contains('errorCode=${AppErrorCode.localDatabaseFailed}'),
            ),
          ),
        );
        return;
      }
      if (waitingJournalFailure) {
        // The store owns this failure; the waiting caller's bounded wrapper
        // must not report the same error a second time.
        expect(commit.settlementFailed, isTrue);
        expect(
          logs.where(
            (line) =>
                line.contains('event=sync.hermes_session.failed') &&
                line.contains('reason=journal_settlement_failed'),
          ),
          hasLength(1),
        );
        expect(
          logs.where(
            (line) =>
                line.contains('event=performance.bounded_operation.failed'),
          ),
          isEmpty,
        );
        return;
      }

      expect(
        (await repository.loadConversationAddress(bound.conversationId)).value,
        isNotNull,
      );
      expect(
        (jsonDecode(mutation.payload) as Map)[hermesDeleteFenceRequired],
        isTrue,
      );
      expect(
        logs,
        contains(
          _deleteDispatchRefusal(
            'admission_revoked',
            attempt: mutation.attemptFence,
          ),
        ),
      );
      if (retires) {
        await db.close();
        account = firstOwner;
        db = AppDatabase.forTesting(NativeDatabase(journal));
        session = attach(DriftHermesMessengerRepository(db));
        await session.start(localDeviceId: device);
        await session.waitForIdle();
        final reopened = await db
            .select(db.hermesConversationMutations)
            .getSingle();
        expect(reopened.clientActionId, mutation.clientActionId);
        expect(reopened.lastOutcome, 'rejected');
        expect(requests, isEmpty);
        return;
      }

      if (scenario == 'readiness') admissions.publish(gateway, ready);
      await session.flushConversationMutations(gateway);
      expect(requests, isEmpty);
      final retry = await actions.delete(
        bound.conversationId,
        allowAdmissionWait: true,
      );
      expect(retry.outcome, HermesConversationOutcome.accepted);
      expect(retry.value?.clientActionId, isNot(mutation.clientActionId));
      expect(requests, hasLength(1));
    });
  }

  test('#1636: the delete failure marker never throws', () {
    final reported = StateError('reported');
    markHermesDeleteFailureReported(reported);
    expect(hermesDeleteFailureReported(reported), isTrue);
    expect(hermesDeleteFailureReported(StateError('unmarked')), isFalse);
    // An Expando cannot hold these; they stay unmarked.
    for (final Object error in ['text', 1, true, (1, 2)]) {
      markHermesDeleteFailureReported(error);
      expect(hermesDeleteFailureReported(error), isFalse);
    }
  });

  test(
    'chatapp-e48lb: a delete COMMIT landing after the owner changed is refused '
    'at dispatch with no DELETE on the wire',
    () async {
      const gateway = 'gw-contract';
      adapter.sessionMode = true;
      final commit = _PauseMutationCommit();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(commit),
      );
      final repository = DriftHermesMessengerRepository(db);
      final session = HermesRelaySession(
        repository: repository,
        relay: client,
        identityGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('synthetic-commit'),
          currentSupabaseUserId: () => 'synthetic-commit',
        ),
      );
      addTearDown(() async {
        if (!commit.release.isCompleted) commit.release.complete();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        await db.close();
      });
      await session.start(localDeviceId: device);
      await session.waitForIdle();
      final bound = (await db.select(db.hermesChannelBindings).get())
          .singleWhere((row) => row.channelId == conversation);
      expect(repository.deleteAdmissions.current(gateway), isNotNull);
      final actions = ConversationListActions(
        ConversationListProjection(db),
        repository,
        session.flushConversationMutations,
        canWaitForDeleteAdmission: () => session.usesConversationThreads,
      );
      var ownerCurrent = true;
      commit.armed = true;
      final deleting = actions.delete(
        bound.conversationId,
        allowAdmissionWait: true,
        ownerCancelled: Completer<void>().future,
        ownerIsCurrent: () => ownerCurrent,
      );
      final cancelled = expectLater(
        deleting,
        throwsA(isA<AsyncOperationCancelledException>()),
      );
      // The transaction callback, with its own fence, has finished; only the
      // asynchronous COMMIT is still outstanding when the owner changes.
      await commit.entered.future.timeout(const Duration(seconds: 3));
      ownerCurrent = false;
      commit.release.complete();
      await cancelled;
      await session.flushConversationMutations(gateway);
      await session.waitForIdle();
      final mutation = await db
          .select(db.hermesConversationMutations)
          .getSingle();
      expect(adapter.requests.where((r) => r.method == 'DELETE'), isEmpty);
      expect(mutation.lastOutcome, 'rejected');
      expect(
        (jsonDecode(mutation.payload) as Map)[hermesDeleteFenceRequired],
        isTrue,
      );
      expect(
        (await db.select(db.hermesChannelBindings).get())
            .singleWhere((row) => row.channelId == conversation)
            .remoteDeletedAt,
        isNull,
      );
    },
  );

  for (final failure in ['bearer', 'legacy route', 'wire after send']) {
    final left = failure == 'wire after send';
    test(
      left
          ? 'chatapp-e48lb: a fenced delete that left and failed on the wire '
                'is retried with the same action id by a later drain'
          : 'chatapp-e48lb: a fenced delete whose $failure step fails before '
                'it leaves keeps its fence, so a later drain sends no DELETE',
      () async {
        const gateway = 'gw-contract';
        adapter.sessionMode = true;
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final repository = DriftHermesMessengerRepository(db);
        HermesRelaySession newSession() => HermesRelaySession(
          repository: repository,
          relay: client,
          identityGuard: SyncIdentityGuard(
            identity: LocalDataIdentity.authenticated('synthetic-unsent'),
            currentSupabaseUserId: () => 'synthetic-unsent',
          ),
        );
        var session = newSession();
        addTearDown(() async {
          await session.dispose(cause: HermesSocketRetireCause.lifecycle);
          await db.close();
        });
        await session.start(localDeviceId: device);
        await session.waitForIdle();
        final bound = (await db.select(db.hermesChannelBindings).get())
            .singleWhere((row) => row.channelId == conversation);
        expect(repository.deleteAdmissions.current(gateway), isNotNull);
        final actions = ConversationListActions(
          ConversationListProjection(db),
          repository,
          session.flushConversationMutations,
          canWaitForDeleteAdmission: () => session.usesConversationThreads,
        );
        // Each failure hits the DELETE after the drain's fence has passed.
        switch (failure) {
          case 'bearer':
            auth.failNextToken = true;
          case 'legacy route':
            legacyFailure = const HermesLegacyRouteBlocked();
          default:
            adapter.deleteResponse = 'uncertain';
        }
        var ownerCurrent = true;
        final cancel = Completer<void>();
        final deleting = actions.delete(
          bound.conversationId,
          allowAdmissionWait: true,
          ownerCancelled: cancel.future,
          ownerIsCurrent: () => ownerCurrent,
        );
        await deleting.then<void>((_) {}, onError: (Object _) {});
        await session.waitForIdle();
        wireDeletes() => adapter.requests.where((r) => r.method == 'DELETE');
        expect(wireDeletes(), hasLength(left ? 1 : 0));
        final first = await db
            .select(db.hermesConversationMutations)
            .getSingle();
        if (!left) {
          // The person leaves; the fence must still see that on a later drain.
          ownerCurrent = false;
          cancel.complete();
        }

        // A later attachment drains the outbox again.
        adapter.deleteResponse = 'ok';
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        session = newSession();
        await session.start(localDeviceId: device);
        await session.waitForIdle();
        final mutation = await db
            .select(db.hermesConversationMutations)
            .getSingle();
        final marker =
            (jsonDecode(mutation.payload) as Map)[hermesDeleteFenceRequired];
        if (left) {
          expect(first.lastOutcome, 'unknown');
          expect(wireDeletes(), hasLength(2));
          expect(
            wireDeletes().map((r) => (r.data as Map)['clientActionId']).toSet(),
            {mutation.clientActionId},
          );
          expect(mutation.lastOutcome, 'accepted');
        } else {
          // Never an unfenced `unknown` delete that a later drain would send.
          expect(wireDeletes(), isEmpty);
          expect(mutation.lastOutcome, 'rejected');
          expect(marker, isTrue);
          expect(
            (await db.select(db.hermesChannelBindings).get())
                .singleWhere((row) => row.channelId == conversation)
                .remoteDeletedAt,
            isNull,
          );
        }
      },
    );
  }

  test(
    'v3 session settles a prompt receipt by its conversation scope',
    () async {
      adapter.sessionMode = true;
      adapter.promptMode = true;
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final repository = DriftHermesMessengerRepository(db);
      final session = HermesRelaySession(
        repository: repository,
        relay: client,
        identityGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('synthetic-v3-prompt'),
          currentSupabaseUserId: () => 'synthetic-v3-prompt',
        ),
      );
      addTearDown(() async {
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        await db.close();
      });
      await session.start(localDeviceId: device);
      final message = await db.select(db.messages).getSingle();
      final owner = (await prepareHermesSubmission(
        'gw-contract',
        conversation,
        deviceId: device,
        deviceGeneration: generation,
      )).owner;
      final result = await owner.dispatch(
        () => session.answerPrompt(
          promptLocalMessageId: message.id,
          optionId: 'once',
        ),
      );
      expect(result.state, HermesPromptAnswerActionState.submitted);
      final prompt = await db.select(db.hermesMessagePromptStates).getSingle();
      expect(prompt.serverState, HermesStoredPromptState.submitted);
      expect(prompt.pendingAnswerId, isNull);
      expect(prompt.selectedOptionId, 'once');
    },
  );

  test(
    'v3 restart replays a saved prompt answer with its original identity',
    () async {
      adapter.sessionMode = true;
      adapter.promptMode = true;
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final repository = DriftHermesMessengerRepository(db);
      HermesRelaySession openSession() => HermesRelaySession(
        repository: repository,
        relay: client,
        identityGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated(
            'synthetic-v3-prompt-restart',
          ),
          currentSupabaseUserId: () => 'synthetic-v3-prompt-restart',
        ),
      );
      var session = openSession();
      addTearDown(() async {
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        await db.close();
      });
      await session.start(localDeviceId: device);
      final message = await db.select(db.messages).getSingle();
      final target = await repository.loadPromptAnswerTarget(message.id);
      final attempt = await repository.preparePromptAnswer(
        target: target,
        optionId: 'once',
        deviceId: device,
        deviceGeneration: generation,
      );
      await repository.finishPromptAnswerAttempt(
        attempt,
        const HermesPromptAnswerOutcome.unknown(),
      );
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      session = openSession();
      await session.start(localDeviceId: device);
      sockets.connections.last.controller.add({'type': 'event', 'event': {}});
      for (var i = 0; i < 100; i++) {
        if (adapter.requests.any((r) => r.uri.path.endsWith('/actions'))) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await session.waitForIdle();
      final answers = adapter.requests
          .where((r) => r.uri.path.endsWith('/actions'))
          .toList();
      expect(answers, hasLength(1));
      expect((answers.single.data as Map)['answerId'], attempt.answerId);
      expect((answers.single.data as Map)['conversationId'], conversation);
      expect(
        (await db.select(db.hermesMessagePromptStates).getSingle())
            .pendingAnswerId,
        isNull,
      );
    },
  );

  test(
    'v3 recipient profile requests threads without changing v2 defaults',
    () {
      final protocol = HermesRelayProtocolDescriptor.fromJson(
        sample('protocol'),
      );
      expect(
        hermesDesiredOptionalCapabilities(protocol),
        contains(HermesRelayProtocolCapability.conversationThreads),
      );
      expect(
        hermesRelayDesiredOptionalCapabilityOrder,
        isNot(contains(HermesRelayProtocolCapability.conversationThreads)),
      );
    },
  );

  test(
    'v3 discovery, paging and ACK stay bound to one recipient profile',
    () async {
      final protocol = await client.discoverProtocol();
      expect(protocol.protocolVersion, 3);
      expect(adapter.requests.first.uri.queryParameters['maxVersion'], '3');
      final page = await client.pageRichEventsV2(
        gatewayId: 'gw-contract',
        deviceId: device,
        deviceGeneration: generation,
        capabilityRevision: 1,
        effectiveCapabilities: protocol.capabilities,
        afterCursor: 0,
        protocol: protocol,
      );
      final event = page.events.single.toRemoteEvent();
      expect(event.channelId, conversation);
      expect(event.conversation!.address.rootChannelId, device);
      final scope = HermesRelayConversationScope(
        gatewayId: 'gw-contract',
        deviceId: device,
        deviceGeneration: generation,
        capabilityRevision: 1,
        protocol: protocol,
      );
      final ack = await client.acknowledgeConversations(scope, 1);
      expect(ack.throughCursor, 1);
      expect(adapter.requests.last.uri.queryParameters['deviceId'], device);
      expect(
        adapter.requests.last.uri.queryParameters['capabilityRevision'],
        '1',
      );
    },
  );

  test(
    'topology_changed discards all pages and restarts before returning a complete list',
    () async {
      adapter.changeOnSecondPage = true;
      final protocol = await client.discoverProtocol();
      final scope = HermesRelayConversationScope(
        gatewayId: 'gw-contract',
        deviceId: device,
        deviceGeneration: generation,
        capabilityRevision: 1,
        protocol: protocol,
      );
      final snapshot = await client.listConversations(scope);
      expect(snapshot.conversations.length, 2);
      expect(
        snapshot.conversations
            .map((r) => r.address.remoteConversationId)
            .toSet()
            .length,
        2,
      );
      final reads = adapter.requests
          .where((r) => r.uri.path.endsWith('/conversations'))
          .toList();
      expect(reads.map((r) => r.uri.queryParameters['after']), [
        '0',
        '2',
        '0',
        '2',
      ]);
      expect(reads[1].uri.queryParameters['topologyRevision'], '1');
    },
  );

  test(
    'send keeps both IDs and refuses a receipt for another conversation',
    () async {
      final protocol = await client.discoverProtocol();
      final owner = (await prepareHermesSubmission(
        'gw-contract',
        conversation,
        deviceId: device,
        deviceGeneration: generation,
      )).owner;
      Future<HermesRelayMessageAccepted> send() => owner.dispatch(
        () => client.submitAction(
          gatewayId: 'gw-contract',
          deviceId: device,
          deviceGeneration: generation,
          capabilityRevision: 1,
          protocol: protocol,
          action: const HermesRelaySendTextAction(
            channelId: device,
            conversationId: conversation,
            clientMessageId: device,
            text: 'Synthetic message',
          ),
        ),
      );
      final accepted = await send();
      expect(accepted.conversationId, conversation);
      final action = adapter.requests.last.data as Map;
      expect(action['conversationId'], conversation);
      expect(action['clientMessageId'], device);
      adapter.wrongConversation = true;
      await expectLater(send(), throwsA(isA<HermesRelayWireException>()));
    },
  );

  test(
    'v3 prompt answers and live Stop keep the exact conversation address',
    () async {
      final json = sample('protocol');
      json['capabilities'] = [
        ...json['capabilities'] as List,
        'interactive_prompts',
        'live_stop',
      ];
      json['actions'] = ['send_text', 'answer_prompt', 'stop_run'];
      final protocol = HermesRelayProtocolDescriptor.fromJson(json);
      final prompt = sample('answer-prompt');
      final owner = (await prepareHermesSubmission(
        'gw-contract',
        conversation,
        deviceId: device,
        deviceGeneration: generation,
      )).owner;
      final answer = await owner.dispatch(
        () => client.answerPrompt(
          gatewayId: 'gw-contract',
          deviceId: device,
          deviceGeneration: generation,
          capabilityRevision: 1,
          protocol: protocol,
          action: HermesRelayAnswerPromptAction(
            channelId: device,
            conversationId: conversation,
            answerId: prompt['answerId'] as String,
            promptMessageId: prompt['promptMessageId'] as String,
            promptId: prompt['promptId'] as String,
            optionId: prompt['optionId'] as String,
          ),
        ),
      );
      expect(answer.conversationId, conversation);
      // Stop is a typed, non-content control and must not require a send owner.
      final stopped = await client.requestLiveStop(
        gatewayId: 'gw-contract',
        deviceId: device,
        deviceGeneration: generation,
        capabilityRevision: 1,
        protocol: protocol,
        action: const HermesRelayStopRunAction(
          channelId: device,
          conversationId: conversation,
          clientActionId: device,
        ),
      );
      expect(stopped.conversationId, conversation);
      expect(
        (adapter.requests.last.data as Map)['conversationId'],
        conversation,
      );
    },
  );

  test(
    'v3 live hints are read only after negotiation and point at the conversation',
    () {
      final frame = HermesRelayLiveFrame.parse(
        sample('live-frame'),
        gatewayId: 'gw-contract',
        now: DateTime.utc(2026),
        protocolVersion: 3,
      );
      expect(frame, isA<HermesRelayTransientStatusFrame>());
      expect(
        () => HermesRelayLiveFrame.parse(
          sample('live-frame'),
          gatewayId: 'gw-contract',
          now: DateTime.utc(2026),
        ),
        throwsA(isA<HermesRelayWireException>()),
      );
    },
  );

  test(
    'v3 media headers, journal and acceptance all bind the same conversation',
    () {
      final intent = HermesRelayMediaUploadIntent.fromJson(
        sample('media-upload-intent'),
      );
      expect(intent.headers(device)['X-Hermes-Conversation-Id'], conversation);
      final committed = HermesRelayMediaActionStatus.fromJson(
        sample('media-status'),
      );
      expect(committed.acceptedResult!.conversationId, conversation);
      final wrong = sample('media-status');
      (wrong['acceptedResult'] as Map)['conversationId'] = generation;
      expect(
        () => HermesRelayMediaActionStatus.fromJson(wrong),
        throwsA(isA<HermesRelayWireException>()),
      );
    },
  );

  group('legacy conversation mutations', () {
    const gateway = 'gw-contract';
    const title = 'Private rename sentinel';
    const mediaName = 'Private receipt sentinel';
    late AppDatabase db;
    late DriftHermesMessengerRepository repository;
    late HermesRelaySession session;
    late _PauseMutationScan scan;
    late HermesChannelBinding bound;
    late int savedMessageId;
    late int mediaLinkId;
    late String actionId;
    late List<int> dispatchFences;
    late List<String> logs;

    Future<HermesConversationMutationData> mutation() =>
        db.select(db.hermesConversationMutations).getSingle();
    Future<Conversation> chat() => (db.select(
      db.conversations,
    )..where((row) => row.id.equals(bound.conversationId))).getSingle();
    Future<HermesChannelBinding> binding() => (db.select(
      db.hermesChannelBindings,
    )..where((row) => row.id.equals(bound.id))).getSingle();
    Future<List<int?>> children() async => [
      (await (db.select(
        db.messages,
      )..where((row) => row.id.equals(savedMessageId))).getSingleOrNull())?.id,
      (await (db.select(
        db.hermesMessageMedia,
      )..where((row) => row.id.equals(mediaLinkId))).getSingleOrNull())?.id,
    ];
    Iterable<RequestOptions> patches() =>
        adapter.requests.where((request) => request.method == 'PATCH');
    int topologyRequests() => adapter.requests
        .where((request) => request.uri.path.endsWith('/conversations'))
        .length;
    Iterable<Map> titleActions() => adapter.requests
        .where((request) => request.uri.path.endsWith('/actions'))
        .map((request) => request.data as Map)
        .where((data) => data['clientMessageId'] == actionId);
    Future<List<HermesMessageBinding>> titleMessages() => (db.select(
      db.hermesMessageBindings,
    )..where((row) => row.clientMessageId.equals(actionId))).get();
    Iterable<String> lifecycleRefusals() => logs.where(
      (line) =>
          line.contains('event=sync.hermes_session.degraded') &&
          line.contains('reason=descriptor_lifecycle_mismatch'),
    );
    Future<void> flush() async {
      await session.flushConversationMutations(gateway);
      await session.waitForIdle();
    }

    Future<void> expectLiveChat({
      int revision = 1,
      String name = 'A conversation',
    }) async {
      expect(
        await children(),
        [savedMessageId, mediaLinkId],
        reason: 'saved message and media receipt must both survive',
      );
      final local = await chat();
      expect(local.title, name);
      expect(local.isDeleted, isFalse);
      final remote = await binding();
      expect(remote.remoteDeletedAt, isNull);
      expect(remote.remoteRevision, revision);
    }

    Future<void> expectMutation(String stage, String outcome, int fence) async {
      final row = await mutation();
      expect(row.clientActionId, actionId);
      expect(row.stage, stage);
      expect(row.lastOutcome, outcome);
      expect(row.attemptFence, fence);
    }

    Future<void> expectTitleCommand() async {
      final journal = (await titleMessages()).single;
      final command = await (db.select(
        db.messages,
      )..where((row) => row.id.equals(journal.localMessageId))).getSingle();
      expect(command.content, '/title $title');
      expect(titleActions().single['text'], command.content);
    }

    void replyWithActivePatch() {
      adapter.patchReply = (options) async {
        dispatchFences.add((await mutation()).attemptFence);
        return (
          status: 200,
          body: sample('descriptor-thread')
            ..['revision'] = 2
            ..['title'] = title,
        );
      };
    }

    void replyWithTimeout() {
      adapter.patchReply = (options) async {
        dispatchFences.add((await mutation()).attemptFence);
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.receiveTimeout,
        );
      };
    }

    setUp(() async {
      logs = _captureSessionLogs();
      adapter.sessionMode = true;
      scan = _PauseMutationScan();
      db = AppDatabase.forTesting(NativeDatabase.memory().interceptWith(scan));
      repository = DriftHermesMessengerRepository(db);
      session = HermesRelaySession(
        repository: repository,
        relay: client,
        identityGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('synthetic-rename'),
          currentSupabaseUserId: () => 'synthetic-rename',
        ),
      );
      addTearDown(() async {
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        await db.close();
      });
      await session.start(localDeviceId: device);
      await session.waitForIdle();
      bound = (await db.select(db.hermesChannelBindings).get()).singleWhere(
        (row) => row.channelId == conversation,
      );
      final saved =
          await (db.select(db.messages)..where(
                (row) => row.conversationId.equals(bound.conversationId),
              ))
              .getSingle();
      savedMessageId = saved.id;
      expect(saved.content, 'Synthetic message');
      mediaLinkId = await _seedConversationReceipt(db, bound.id, mediaName);
      await expectLiveChat();
      final rename = await repository.renameConversation(
        bound.conversationId,
        title: title,
      );
      actionId = rename.value!.clientActionId;
      dispatchFences = [];
      scan.release.complete();
      scan.armed = true;
    });

    for (final tombstone in [true, false]) {
      test(
        tombstone
            ? 'legacy PATCH tombstone preserves local children and keeps the rename unknown'
            : 'legacy PATCH timeout retries the saved rename after a later flush',
        () async {
          if (tombstone) {
            adapter.patchReply = (_) async {
              dispatchFences.add((await mutation()).attemptFence);
              return (status: 200, body: sample('descriptor-deleted'));
            };
          } else {
            replyWithTimeout();
          }
          final socket = sockets.connections.single;
          final topologyBefore = topologyRequests();
          await flush();
          await expectLiveChat();
          await expectMutation(
            'metadataPending',
            'unknown',
            dispatchFences.single,
          );
          expect(jsonDecode((await mutation()).payload), {'title': title});
          expect(await titleMessages(), isEmpty);
          expect(titleActions(), isEmpty);
          expect(scan.count, 1);
          final first = patches().single.data as Map;
          expect(sockets.connections, [same(socket)]);
          expect(topologyRequests(), topologyBefore);
          final different = await repository.renameConversation(
            bound.conversationId,
            title: 'Different requested title',
          );
          expect(different.outcome, HermesConversationOutcome.rejected);
          expect(different.code, 'conversation_mutation_pending');
          if (tombstone) {
            expect(
              lifecycleRefusals().single,
              allOf([
                contains('operation=conversation_mutation_response'),
                contains('method=patch'),
                contains('wireFault=invalid_id'),
                contains('errorCode=provider_api_error'),
                contains('requestStage=response_validation'),
                contains('actionRef=${LogRef.uuid(actionId).token}'),
                matches(RegExp(r'elapsedMs=\d+')),
                isNot(contains(actionId)),
              ]),
            );
            expect(
              logs.join('\n'),
              isNot(
                anyOf(
                  contains(title),
                  contains('A conversation'),
                  contains('Synthetic message'),
                  contains(mediaName),
                ),
              ),
            );
          } else {
            expect(lifecycleRefusals(), isEmpty);
          }

          replyWithActivePatch();
          await flush();
          expect(scan.count, 2);
          expect(sockets.connections, [same(socket)]);
          expect(topologyRequests(), topologyBefore);
          expect(patches().map((request) => request.data), [first, first]);
          expect(first, containsPair('clientActionId', actionId));
          expect(first, containsPair('expectedRevision', 1));
          expect(first, containsPair('title', title));
          expect(dispatchFences, [
            dispatchFences.first,
            dispatchFences.first + 1,
          ]);
          await expectMutation('submitted', 'accepted', dispatchFences.last);
          await expectLiveChat(revision: 2, name: title);
          await expectTitleCommand();
          expect(lifecycleRefusals(), hasLength(tombstone ? 1 : 0));
        },
      );
    }

    for (final (status, error) in [
      (404, 'conversation_not_found'),
      (409, 'revision_conflict'),
      (410, 'conversation_deleted'),
    ]) {
      test('legacy PATCH HTTP $status rejects the rename', () async {
        adapter.patchReply = (_) async {
          dispatchFences.add((await mutation()).attemptFence);
          return (status: status, body: {'error': error});
        };
        await flush();
        await expectLiveChat();
        await expectMutation(
          'metadataPending',
          'rejected',
          dispatchFences.single,
        );
        expect(patches(), hasLength(1));
        expect(await titleMessages(), isEmpty);
        expect(titleActions(), isEmpty);
        expect(lifecycleRefusals(), isEmpty);
      });
    }

    for (final deleted in [true, false]) {
      test(
        deleted
            ? 'legacy topology tombstone deletes the chat and rejects an unknown rename'
            : 'legacy active topology settles an unknown rename with the requested title',
        () async {
          replyWithTimeout();
          await flush();
          final fence = dispatchFences.single;
          await expectMutation('metadataPending', 'unknown', fence);
          adapter.parentDescriptors = [
            deleted
                ? sample('descriptor-deleted')
                : (sample('descriptor-thread')
                    ..['revision'] = 2
                    ..['title'] = title),
          ];
          adapter.parentTopologyRevision = 2;
          await session.synchronizeNow();
          await session.waitForIdle();
          expect(patches(), hasLength(1));
          expect(await titleMessages(), isEmpty);
          expect(titleActions(), isEmpty);
          if (deleted) {
            expect(await children(), [null, null]);
            expect((await chat()).isDeleted, isTrue);
            final remote = await binding();
            expect(remote.remoteDeletedAt, isNotNull);
            expect(remote.remoteRevision, 2);
            final settled = await mutation();
            expect(settled.attemptFence, greaterThan(fence));
            await expectMutation('submitted', 'rejected', settled.attemptFence);
            expect(jsonDecode(settled.payload), isEmpty);
          } else {
            await expectLiveChat(revision: 2, name: title);
            await expectMutation('commandPending', 'pending', fence);
            await flush();
            expect(patches(), hasLength(1));
            await expectMutation('submitted', 'accepted', fence);
            await expectTitleCommand();
          }
        },
      );
    }
  });

  test('legacy DELETE refuses an active success descriptor', () async {
    adapter.deleteReturnsActive = true;
    final scope = HermesRelayConversationScope(
      gatewayId: 'gw-contract',
      deviceId: device,
      deviceGeneration: generation,
      capabilityRevision: 1,
      protocol: await client.discoverProtocol(),
    );
    await expectLater(
      client.mutateConversation(
        scope,
        address: const HermesConversationAddress(
          gatewayId: 'gw-contract',
          rootChannelId: device,
          remoteConversationId: conversation,
        ),
        clientActionId: device,
        expectedRevision: 1,
        delete: true,
      ),
      throwsA(
        isA<HermesRelayWireException>().having(
          (error) => error.failure,
          'failure',
          HermesRelayWireFailure.invalidId,
        ),
      ),
    );
    expect(adapter.requests.last.method, 'DELETE');
  });

  test(
    'PATCH retry retains its action ID; DELETE validates its own full descriptor',
    () async {
      final protocol = await client.discoverProtocol();
      final scope = HermesRelayConversationScope(
        gatewayId: 'gw-contract',
        deviceId: device,
        deviceGeneration: generation,
        capabilityRevision: 1,
        protocol: protocol,
      );
      const address = HermesConversationAddress(
        gatewayId: 'gw-contract',
        rootChannelId: device,
        remoteConversationId: conversation,
      );
      for (var attempt = 0; attempt < 2; attempt++) {
        final patched = await client.mutateConversation(
          scope,
          address: address,
          clientActionId: generation,
          expectedRevision: 1,
          delete: false,
          title: 'A conversation',
        );
        expect(patched.deleted, isFalse);
        expect(patched.revision, 2);
        expect(patched.title, 'A conversation');
        expect(adapter.requests.last.method, 'PATCH');
        expect(
          (adapter.requests.last.data as Map)['clientActionId'],
          generation,
        );
      }
      final deleted = await client.mutateConversation(
        scope,
        address: address,
        clientActionId: device,
        expectedRevision: 1,
        delete: true,
      );
      expect(deleted.deleted, isTrue);
      expect(adapter.requests.last.method, 'DELETE');
      expect((adapter.requests.last.data as Map)['clientActionId'], device);
    },
  );
}

Future<int> _seedConversationReceipt(
  AppDatabase db,
  int bindingId,
  String displayName,
) async {
  final now = DateTime.utc(2026);
  await db
      .into(db.hermesMediaAssets)
      .insert(
        HermesMediaAssetsCompanion.insert(
          assetId: conversation,
          generation: 1,
          direction: HermesMessageDirection.inbound,
          kind: HermesMediaKind.document,
          mimeType: 'application/octet-stream',
          displayName: displayName,
          localName: '$conversation.uhm',
          state: HermesMediaAssetState.staging,
          createdAt: now,
          updatedAt: now,
        ),
      );
  return db
      .into(db.hermesMessageMedia)
      .insert(
        HermesMessageMediaCompanion.insert(
          assetId: conversation,
          assetGeneration: 1,
          channelBindingId: bindingId,
          role: HermesMediaLinkRole.receipt,
          relayMediaId: const Value(conversation),
          eventId: const Value(device),
          eventSequence: const Value(1),
          relayAccountGeneration: const Value(device),
          relayGatewayGeneration: const Value(device),
          appDeviceId: const Value(device),
          appDeviceGeneration: const Value(generation),
          capabilityRevisionAtEvent: const Value(1),
          responsibility: const Value(HermesMediaResponsibility.mediaRequired),
          inboundAttemptCount: const Value(0),
          direction: HermesMessageDirection.inbound,
          transferState: HermesMediaTransferState.pending,
          cancelState: HermesMediaCancelState.none,
          createdAt: now,
          updatedAt: now,
        ),
      );
}

List<String> _captureSessionLogs() {
  final logs = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  return logs;
}

Matcher _deleteDispatchRefusal(
  String reason, {
  required int attempt,
  String errorCode = AppErrorCode.hermesDeleteRemoteUnavailable,
}) => allOf(
  contains('event=sync.hermes_session.degraded'),
  contains('operation=conversation_delete_dispatch'),
  contains('reason=$reason'),
  contains('attemptCount=$attempt '),
  contains('errorCode=$errorCode'),
);

/// Holds the COMMIT of the first transaction that inserts a mutation row.
class _PauseMutationCommit extends QueryInterceptor {
  _PauseMutationCommit({this.replacement = false, this.failCommit = false});

  final bool replacement;
  final bool failCommit;
  bool replacementUpdateSeen = false;
  bool failSettlement = false;
  bool settlementFailed = false;
  Future<void> Function()? afterCommit;
  final entered = Completer<void>();
  final release = Completer<void>();
  bool armed = false;
  bool _inserted = false;
  bool _selectedExisting = false;

  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (armed && statement.contains('"hermes_conversation_mutations"')) {
      _inserted = true;
    }
    return executor.runInsert(statement, args);
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (armed &&
        replacement &&
        statement.contains('FROM "hermes_conversation_mutations"') &&
        statement.contains('"last_outcome" IN') &&
        statement.contains('LIMIT 1')) {
      // The pinned implementation only registers a callback in this transaction.
      _selectedExisting = true;
    }
    return executor.runSelect(statement, args);
  }

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (failSettlement &&
        release.isCompleted &&
        statement.startsWith('UPDATE "hermes_conversation_mutations"') &&
        statement.contains('"restore_quarantined"') &&
        args.contains('rejected')) {
      settlementFailed = true;
      return Future.error(
        StateError('synthetic journal settlement I/O failure'),
      );
    }
    if (armed &&
        replacement &&
        statement.startsWith('UPDATE "hermes_conversation_mutations"') &&
        statement.contains('"restore_quarantined"') &&
        statement.contains('"payload"')) {
      replacementUpdateSeen = true;
    }
    return executor.runUpdate(statement, args);
  }

  @override
  Future<void> commitTransaction(TransactionExecutor inner) async {
    if ((_inserted || _selectedExisting || replacementUpdateSeen) &&
        !entered.isCompleted) {
      entered.complete();
      await release.future;
      if (failCommit) throw StateError('synthetic COMMIT failure');
      await inner.send();
      await afterCommit?.call();
      return;
    }
    return inner.send();
  }
}

class _PauseMutationScan extends QueryInterceptor {
  _PauseMutationScan({this.afterSelect = false});

  final bool afterSelect;
  final entered = Completer<void>();
  final release = Completer<void>();
  bool armed = false;
  int count = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (armed &&
        statement.contains('FROM "hermes_conversation_mutations"') &&
        statement.contains('JOIN "hermes_gateway_accounts"') &&
        statement.contains('ORDER BY') &&
        statement.contains('restore_quarantined')) {
      count++;
      if (count == 1) {
        final selected = afterSelect
            ? await executor.runSelect(statement, args)
            : null;
        entered.complete();
        await release.future;
        if (selected != null) return selected;
      }
    }
    return executor.runSelect(statement, args);
  }
}
