// SPDX-License-Identifier: MIT
import '../../../helpers/hermes_runtime_fixture.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:drift/native.dart';
import 'package:drift/drift.dart' show BooleanExpressionOperators, Value;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:test/test.dart' as checks;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/utils/log_ref.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/hermes/hermes_agent_credentials_client.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger_provider.dart';
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/e2e/e2e_binding_removal_provider.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import '../../features/byoc/fixtures.dart';
import '../e2e/desktop_stream/runtime_mailbox_fixture.dart';
import 'package:drift/drift.dart' show OrderingTerm;
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'encrypted device-change hold survives retained refusal recovery',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
      });
      const otherChannel = '33333333-3333-4333-8333-333333333333';
      f.mailbox.conversationDescriptors = [
        mailboxDescriptor(mailboxRoot),
        mailboxDescriptor(otherChannel),
      ];
      await _startManually(f.runtime);
      final repo = f.runtime.repository;
      final conversation = (await repo.findConversationId(
        gatewayId: 'gw-vector',
        channelId: mailboxRoot,
      ))!;
      final otherConversation = (await repo.findConversationId(
        gatewayId: 'gw-vector',
        channelId: otherChannel,
      ))!;
      await repo.queueText(
        conversationId: conversation,
        text: 'PRIVATE_SENTINEL',
      );
      final attempt = (await repo.claimEligibleOutboxAttempts(
        'gw-vector',
      )).attempts.single;
      await repo.finishOutboxAttempt(
        attempt,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.networkUnavailable,
          retryAt: DateTime.now().subtract(const Duration(seconds: 1)),
        ),
      );
      await repo.queueText(conversationId: otherConversation, text: 'refused');
      final refused = (await repo.claimEligibleOutboxAttempts(
        'gw-vector',
        excludedChannelIds: {mailboxRoot},
      )).attempts.single;
      final actor = await f.runtime.gateway('gw-vector');
      f.mailbox.dropOperation = 'actions';
      final request = await repo.e2eTextRequestId(refused.clientMessageId);
      await actor.transport.enqueue('actions', {
        'type': 'send_text',
        'channelId': refused.rootChannelId,
        'conversationId': refused.channelId,
        'clientMessageId': refused.clientMessageId,
        'text': refused.text,
      }, requestId: request);
      await actor.transport.flush();
      final row =
          ((await actor.transport.protocol.store.readSnapshot())['outbox']
                  as List)
              .singleWhere((row) => row['requestId'] == request);
      final ack = await f.mailbox.connector.queue({
        'kind': 'delivery_ack',
        'epoch': 1,
        'sender': actor.transport.protocol.endpoint,
        'through': row['seq'],
        'envelope_id': row['id'],
        'envelope_hash': row['hash'],
      }, now: 1);
      f.mailbox.envelopes.add(protocolMap(parseCanonical(ack)));
      await actor.poll();
      await actor.transport.protocol.store.transaction((state) async {
        state['deviceChange'] = {
          'endpoint': 'ff' * 16,
          'planId': 'ee' * 16,
          // This pending candidate has not been pinned or confirmed.
          'candidate': {
            ...protocolMap(state['list']),
            'body': {...protocolMap(state['list']['body']), 'epoch': 2},
          },
        };
      });
      final held = <String>[];
      repo.historyDiagnostics = (event, {required fields}) {
        if (event.id == 'sync.hermes_outbox_held.observed') {
          held.add(fields.toString());
        }
      };
      await f.runtime.tick();
      await Future<void>.delayed(Duration.zero);
      expect(held, [contains('recovery_blocked')]);
      await repo.finishOutboxAttempt(
        refused,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.interruptedAttempt,
          retryAt: DateTime.now().subtract(const Duration(seconds: 1)),
        ),
      );
      await f.mailbox.reply('error', {
        'code': 'idempotency_conflict',
        'retry_after_ms': null,
      }, requestId: request);
      await f.runtime.tick();
      await Future<void>.delayed(Duration.zero);
      final rows = await f.db.select(f.db.hermesOutboxItems).get();
      expect(
        rows.singleWhere((row) => row.id == refused.outboxId).state,
        HermesOutboxState.failed,
      );
      expect(
        rows.singleWhere((row) => row.id == attempt.outboxId).state,
        HermesOutboxState.backoff,
      );
      expect(held, [contains('recovery_blocked')]);
      expect(held.join(), isNot(contains('PRIVATE_SENTINEL')));
    },
  );

  test(
    'runtime publishes admission, failure and recovery without retiring a binding',
    () async {
      final f = await runtimeTestFixture();
      final observations = <bool?>[];
      var admissionFails = false;
      final runtime = HermesE2eRuntime(
        identity: const LocalDataIdentity.guest(),
        repository: f.runtime.repository,
        requireCurrent: () {},
        onConnectivity: (_, value) => observations.add(value),
        connect:
            ({
              required url,
              required binding,
              required endpoint,
              required sign,
              required epoch,
              required routing,
              pairId,
              now,
            }) async {
              if (admissionFails) throw const FormatException('forbidden');
              return f.mailbox;
            },
      );
      addTearDown(() async {
        await runtime.close();
        await f.runtime.close();
        await f.db.close();
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await runtime.start(runtimeTestRoutes);
      expect(observations.last, isTrue);
      f.mailbox.failNextFetch = true;
      await runtime.tick();
      expect(observations.last, isFalse);
      admissionFails = true;
      await runtime.tick();
      expect(observations.last, isFalse);
      expect(runtime.ownsGateway('gw-vector'), isTrue);
      expect(
        (await SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-vector',
          requireCurrent: () {},
        ).readSnapshot())['mode'],
        'e2e_v1',
      );
      expect(
        logs.join(),
        allOf(
          contains('api.hermes_connect.degraded'),
          contains('errorRuntimeType='),
          contains('errorCode='),
        ),
      );
      admissionFails = false;
      await runtime.tick();
      expect(observations.last, isTrue);
    },
  );

  test(
    'quota backlog drains and erases before any new encrypted request',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      f.mailbox.requireEraseBeforePublish = true;
      await f.mailbox.seedReplies(
        'live',
        List.generate(
          269,
          (_) => {
            'type': 'live',
            'event': {
              'version': 2,
              'type': 'transient_status',
              'channelId': mailboxRoot,
              'conversationId': mailboxRoot,
              'status': 'working',
              'expiresAt': DateTime.now()
                  .add(const Duration(seconds: 30))
                  .millisecondsSinceEpoch,
            },
          },
        ),
      );
      expect(f.mailbox.envelopes, hasLength(270));
      expect(
        (await f.mailbox.connector.store.readSnapshot())['outbox'],
        hasLength(270),
      );
      await _startManually(f.runtime);
      expect(f.mailbox.erasedThrough, greaterThanOrEqualTo(270));
      expect(f.mailbox.firstRequestErasedThrough, greaterThanOrEqualTo(270));
      final connectorState = await f.mailbox.connector.store.readSnapshot();
      expect(
        (connectorState['acked'] as Map).values,
        contains(greaterThanOrEqualTo(270)),
      );
      expect(
        f.mailbox.requests.any((p) => p['operation'] == 'protocol'),
        isTrue,
      );
      final operations = f.mailbox.mailboxOperations;
      expect(
        operations.indexOf('fetch'),
        lessThan(operations.indexOf('publish')),
      );
      expect(
        operations.indexOf('erase'),
        lessThan(operations.indexOf('publish')),
      );
      expect(f.connections(), 1);
    },
    // Real encryption, signature checks and durable admission of 270 envelopes
    // need a host-work budget separate from the protocol's request deadlines.
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('erase refusal is logged and prevents the following publish', () async {
    final f = await runtimeTestFixture();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    addTearDown(() async {
      await f.runtime.close();
      await f.db.close();
    });
    f.mailbox.eraseErrorCode = 'quota_exceeded';
    await f.runtime.start(runtimeTestRoutes);
    expect(f.mailbox.publishedWires, isEmpty);
    expect(
      logs,
      contains(
        allOf(
          contains('stage=mailbox_reply'),
          contains('errorCode=hermes_mailbox_full'),
          contains('errorRuntimeType='),
        ),
      ),
    );
    expect(logs, contains(contains('stage=mailbox_backoff')));
  });

  for (final relayCode in [
    'quota_exceeded',
    'mailbox_unavailable',
    'mailbox_drain_limit',
  ]) {
    test(
      'persistent $relayCode is specific and backs off reconnects',
      () async {
        final f = await runtimeTestFixture();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        addTearDown(() async {
          await f.runtime.close();
          await f.db.close();
        });
        f.mailbox.fetchErrorCode = relayCode;
        await f.runtime.start(runtimeTestRoutes);
        final attempts = f.connections();
        for (var i = 0; i < 5; i++) {
          await f.runtime.tick();
        }
        expect(f.connections(), attempts);
        expect(
          logs,
          contains(
            allOf(
              contains('stage=mailbox_reply'),
              contains('relayCode=$relayCode'),
              contains('errorCode=hermes_mailbox_'),
              contains('errorRuntimeType='),
            ),
          ),
        );
        expect(
          logs,
          contains(
            allOf(
              contains('stage=mailbox_backoff'),
              contains('errorCode=hermes_mailbox_'),
              contains('errorRuntimeType='),
            ),
          ),
        );
      },
    );
  }

  for (final persistedScope in [false, true]) {
    test(
      'qa204 scope before lost membership result unblocks bootstrap persisted=$persistedScope',
      () async {
        final f = await runtimeTestFixture();
        addTearDown(() async {
          await f.runtime.close();
          await f.db.close();
        });
        final store = SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-vector',
          requireCurrent: () {},
        );
        if (persistedScope) {
          final keys = BindingKeys(store.related(ProtocolRecord.authority));
          final previous = ProtocolClient(
            store: store,
            keys: keys,
            endpoint: (await keys.publicDevice())['id'],
            recipientKey: await keys.recipient(),
            sign: keys.sign,
            validatePayload: (_, _) {},
          );
          await previous.receive(canonical(f.mailbox.envelopes.single));
        }
        // Restart at the crash boundary: the signed chain is durable, but the
        // first new-epoch connector envelope and revoke cleanup are not.
        await store.transaction((s) async {
          s['deviceChange'] = {
            'endpoint': 'ff' * 16,
            'planId': 'ee' * 16,
            'candidate': s['list'],
          };
          if (persistedScope) s['appScope'] = mailboxScope;
          if (persistedScope) s['inbox'] = <Object?>[];
        });
        if (persistedScope) f.mailbox.envelopes.clear();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await f.runtime.start(runtimeTestRoutes);
        final state = await store.readSnapshot();
        expect(state['deviceChange'], isNull);
        expect(state['membershipConfirmed'], state['listHash']);
        expect(
          f.mailbox.requests.any((p) => p['operation'] == 'protocol'),
          isTrue,
        );
        expect(logs.join(), contains('state=membership_reconciled'));
        expect(logs.join(), isNot(contains('reason=revision_conflict')));
      },
    );
  }
  for (final multi in [false, true]) {
    test(
      'native clarify multiSelect=$multi sends exact text in encrypted answer and awaits settlement',
      () async {
        final f = await runtimeTestFixture();
        addTearDown(() async {
          await f.runtime.close();
          await f.db.close();
        });
        await f.runtime.start(runtimeTestRoutes);
        final event = mailboxApprovalEvent(1, 'a');
        final prompt = event['metadata']['prompt'] as Map;
        prompt['kind'] = 'clarify';
        prompt['multiSelect'] = multi;
        prompt['options'] = [
          {'id': 'c0', 'label': 'Blue'},
          {'id': 'other', 'label': '✏️ Other (type your answer)'},
        ];
        await f.mailbox.reply('event', event);
        await f.runtime.tick();
        final repository = f.runtime.repository;
        final conversation = (await repository.findLatestE2eConversationId(
          'gw-vector',
        ))!;
        final entry =
            (await repository.watchRichConversationMessages(conversation).first)
                .single;
        expect(entry.prompt!.multiSelect, multi);
        final text = multi
            ? '["Blue","private, own answer"]'
            : 'private, own answer';
        final result = await withHermesShownPrompt(
          entry.prompt!,
          () => f.runtime.answerPrompt(
            promptLocalMessageId: entry.message.id,
            optionId: 'other',
          ),
          answerText: text,
        );
        expect(result.state, HermesPromptAnswerActionState.submitUnknown);
        expect(result.reason, 'native_settlement_pending');
        final action = f.mailbox.requests.singleWhere(
          (p) => p['operation'] == 'actions',
        )['body'];
        expect(action['type'], 'answer_prompt');
        expect(action['answerText'], text);
        expect(action['promptId'], 'abcdef.12345678');
        expect(action['promptVersion'], 'a' * 64);
        expect(
          f.mailbox.requests.where((p) => p['operation'] == 'actions'),
          hasLength(1),
        );
      },
    );
  }

  test(
    'unavailable crash decision owner is visible in exported diagnostics',
    () async {
      final pending = Completer<HermesE2eRuntime>();
      final container = ProviderContainer(
        overrides: [
          hermesE2eRuntimeProvider.overrideWith((ref) => pending.future),
        ],
      );
      addTearDown(container.dispose);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await expectLater(
        container.read(hermesDiscardRecoveryProvider)(7),
        throwsStateError,
      );
      expect(logs.join(), contains('api.hermes_crash_discard.degraded'));
      expect(logs.join(), contains('stage=crash_discard_owner'));
      expect(logs.join(), contains('errorCode=async_read_failed'));
    },
  );

  for (final result in ['interrupted', 'unknown', 'refused']) {
    test(
      'crash discard $result is an explicit exact decision with diagnostics',
      () async {
        final f = await runtimeTestFixture();
        addTearDown(() async {
          await f.runtime.close();
          await f.db.close();
        });
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await f.runtime.start(runtimeTestRoutes);
        final repository = f.runtime.repository;
        final conversation = (await repository.findLatestE2eConversationId(
          'gw-vector',
        ))!;
        final queued = await repository.queueText(
          conversationId: conversation,
          text: 'private-crash-canary',
        );
        await f.runtime.tick();
        final original = f.mailbox.history.firstWhere(
          (e) => e['direction'] == 'app_to_hermes',
        );
        final requestId = 'ab' * 32;
        await f.mailbox.reply('event', {
          ...original,
          'sequence': 3,
          'eventId': '44444444-4444-4444-8444-444444444444',
          'type': 'message_edited',
          'metadata': {
            ...protocolMap(original['metadata']),
            'unfinished': requestId,
          },
        });
        await f.runtime.tick();
        final delivery =
            (await repository.watchConversationDelivery(conversation).first)
                .messages[queued.localMessageId]!;
        expect(delivery.recoveryState, HermesUnfinishedState.awaitingDecision);
        expect(
          f.mailbox.requests.where((p) => p['operation'] == 'recovery_discard'),
          isEmpty,
        );
        f.mailbox.crashDiscardResult = result;
        if (result == 'refused') {
          f.mailbox.operationRefusals['recovery_discard'] = 'stale_device';
          await expectLater(
            f.runtime.discardRecovery(queued.localMessageId),
            throwsA(isA<HermesE2eRemoteRefusal>()),
          );
        } else {
          await f.runtime.discardRecovery(queued.localMessageId);
        }
        final sent = f.mailbox.requests
            .where((p) => p['operation'] == 'recovery_discard')
            .single;
        expect(sent['body'], {
          'conversationId': original['conversationId'],
          'requestId': requestId,
        });
        expect(logs.join(), contains('api.hermes_crash_discard.started'));
        expect(
          logs,
          contains(
            allOf(
              contains('api.hermes_crash_discard.started'),
              contains('messageId='),
            ),
          ),
        );
        expect(
          logs.join(),
          contains(
            result == 'interrupted'
                ? 'api.hermes_crash_discard.ok'
                : 'api.hermes_crash_discard.degraded',
          ),
        );
        if (result != 'interrupted') {
          expect(logs.join(), contains('errorRuntimeType='));
          expect(logs.join(), contains('errorCode='));
        }
        expect(
          logs,
          contains(
            allOf(
              contains('api.hermes_crash_discard.'),
              contains('messageId='),
              contains('elapsedMs='),
            ),
          ),
        );
        if (result == 'refused') {
          expect(logs.join(), contains('connectorCode=stale_device'));
        }
        expect(logs.join(), isNot(contains('private-crash-canary')));
        final settled =
            (await repository.watchConversationDelivery(conversation).first)
                .messages[queued.localMessageId]!;
        // Receipt paging, rather than the RPC's claim, owns terminal presentation.
        expect(settled.recoveryState, HermesUnfinishedState.unconfirmed);
      },
    );
  }

  testWidgets(
    'crash discard timeout remains unknown without a second mutation',
    (tester) async {
      final f = (await tester.runAsync(runtimeTestFixture))!;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      try {
        await _advance(tester, () async {
          await f.runtime.start(runtimeTestRoutes);
          final repository = f.runtime.repository;
          final conversation = (await repository.findLatestE2eConversationId(
            'gw-vector',
          ))!;
          final queued = await repository.queueText(
            conversationId: conversation,
            text: 'private-crash-timeout-canary',
          );
          await f.runtime.tick();
          final original = f.mailbox.history.firstWhere(
            (e) => e['direction'] == 'app_to_hermes',
          );
          await f.mailbox.reply('event', {
            ...original,
            'sequence': 3,
            'eventId': '44444444-4444-4444-8444-444444444444',
            'type': 'message_edited',
            'metadata': {
              ...protocolMap(original['metadata']),
              'unfinished': 'ab' * 32,
            },
          });
          await f.runtime.tick();
          f.mailbox.dropOperation = 'recovery_discard';
          await checks.expectLater(
            f.runtime.discardRecovery(queued.localMessageId),
            throwsA(isA<TimeoutException>()),
          );
          final delivery =
              (await repository.watchConversationDelivery(conversation).first)
                  .messages[queued.localMessageId]!;
          checks.expect(
            delivery.recoveryState,
            HermesUnfinishedState.unconfirmed,
          );
          await f.runtime.tick();
          checks.expect(
            f.mailbox.requests.where(
              (p) => p['operation'] == 'recovery_discard',
            ),
            hasLength(1),
          );
        });
        expect(logs.join(), contains('api.hermes_crash_discard.timed_out'));
        expect(
          logs,
          contains(
            allOf(
              contains('api.hermes_crash_discard.timed_out'),
              contains('errorRuntimeType='),
              contains('errorCode=async_read_failed'),
            ),
          ),
        );
        expect(logs.join(), contains('errorCode=async_read_failed'));
        expect(logs.join(), isNot(contains('private-crash-timeout-canary')));
      } finally {
        await _advance(tester, f.runtime.close);
        await tester.runAsync(f.db.close);
        AppLogger.instance.clearSessionSink();
      }
    },
  );

  test(
    'one mailbox batch applies a response once and reconnect drains each queued send once',
    () async {
      final f = await runtimeTestFixture();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final conversation = (await f.runtime.repository
          .findLatestE2eConversationId('gw-vector'))!;
      await f.runtime.repository.queueText(
        conversationId: conversation,
        text: 'private-runtime-canary',
      );
      f.mailbox.liveTail = 12;
      await f.runtime.tick();
      expect(
        logs
            .where(
              (line) =>
                  line.contains('stage=request_reply operation=actions_result'),
            )
            .length,
        1,
      );
      expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
      f.mailbox.failNextFetch = true;
      await f.runtime.repository.queueText(
        conversationId: conversation,
        text: 'next-private-canary',
      );
      await f.runtime.tick();
      await f.runtime.tick();
      await f.runtime.tick();
      expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
      final sends = f.mailbox.requests
          .where(
            (p) =>
                p['operation'] == 'actions' && p['body']['type'] == 'send_text',
          )
          .toList();
      expect(sends, hasLength(2));
      expect(
        sends.map((p) => p['body']['clientMessageId']).toSet(),
        hasLength(2),
      );
      expect(logs.join(), contains('stage=tick'));
      expect(logs.join(), isNot(contains('next-private-canary')));
    },
  );

  test(
    'reconnect backlog yields after one batch and queued sends drain once',
    () async {
      final f = await runtimeTestFixture();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      f.mailbox.requireEraseBeforePublish = true;
      for (var i = 0; i < 40; i++) {
        await f.mailbox.reply('app_ack_result', {
          'protocolVersion': 3,
          'deviceGeneration': mailboxGeneration,
          'throughCursor': i,
        });
      }
      final before = f.mailbox.fetchAfters.length;
      await actor.poll();
      expect(f.mailbox.fetchAfters.length - before, 1);
      final conversation = (await f.runtime.repository
          .findLatestE2eConversationId('gw-vector'))!;
      for (var i = 0; i < 2; i++) {
        await f.runtime.repository.queueText(
          conversationId: conversation,
          text: 'queued-$i',
        );
      }
      f.mailbox.failNextFetch = true;
      await f.runtime.tick();
      await f.runtime.tick();
      await f.runtime.tick();
      await f.runtime.tick();
      expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
      final sends = f.mailbox.requests
          .where((p) => p['operation'] == 'actions')
          .toList();
      expect(sends, hasLength(2));
      expect(
        sends.map((p) => p['body']['clientMessageId']).toSet(),
        hasLength(2),
      );
      expect(logs.join(), contains('stage=mailbox_batch'));
      expect(logs.join(), contains('stage=tick'));
    },
  );

  test(
    'encrypted readiness refusal reserves nothing before one session answer',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      await f.mailbox.reply('event', mailboxApprovalEvent(1, 'a'));
      await f.runtime.tick();
      final repository = f.runtime.repository;
      final conversation = (await repository.findLatestE2eConversationId(
        'gw-vector',
      ))!;
      final entry =
          (await repository.watchRichConversationMessages(conversation).first)
              .single;
      await f.db
          .update(f.db.hermesGatewayAccounts)
          .write(
            const HermesGatewayAccountsCompanion(
              recoveryState: Value(HermesRecoveryState.missingAckProof),
            ),
          );
      final blocked = await withHermesShownPrompt(
        entry.prompt!,
        () => f.runtime.answerPrompt(
          promptLocalMessageId: entry.message.id,
          optionId: 'session',
        ),
      );
      expect(blocked.state, HermesPromptAnswerActionState.notAttempted);
      expect(blocked.reason, 'readiness_not_ready');
      expect(blocked.answerId, isNull);
      expect(
        f.mailbox.requests.where((r) => r['operation'] == 'actions'),
        isEmpty,
      );
      expect(
        (await repository.loadPromptAnswerTarget(
          entry.message.id,
        )).prompt.pendingAnswer,
        isNull,
      );
      await f.db
          .update(f.db.hermesGatewayAccounts)
          .write(
            const HermesGatewayAccountsCompanion(
              recoveryState: Value(HermesRecoveryState.normal),
            ),
          );
      final result = await withHermesShownPrompt(
        entry.prompt!,
        () => f.runtime.answerPrompt(
          promptLocalMessageId: entry.message.id,
          optionId: 'session',
        ),
      );
      expect(result.state, HermesPromptAnswerActionState.submitted);
      final sends = f.mailbox.requests
          .where((r) => r['operation'] == 'actions')
          .toList();
      expect(sends, hasLength(1));
      expect(sends.single['body']['optionId'], 'session');
      final target = await repository.loadPromptAnswerTarget(entry.message.id);
      expect(target.prompt.pendingAnswer, isNull);
      expect(target.prompt.state, HermesPromptState.submitted);
      expect(target.prompt.selectedOptionId, 'session');
    },
  );

  for (final ours in [false, true]) {
    testWidgets('prompt timeout settles only its own late ACK ours=$ours', (
      tester,
    ) async {
      final f = (await tester.runAsync(runtimeTestFixture))!;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      try {
        await _advance(tester, () async {
          await f.runtime.start(runtimeTestRoutes);
          await f.mailbox.reply('event', mailboxApprovalEvent(1, 'a'));
          await f.runtime.tick();
          final repository = f.runtime.repository;
          final conversation = (await repository.findLatestE2eConversationId(
            'gw-vector',
          ))!;
          final entry =
              (await repository
                      .watchRichConversationMessages(conversation)
                      .first)
                  .single;
          f.mailbox.dropOperation = 'actions';
          final result = await withHermesShownPrompt(
            entry.prompt!,
            () => f.runtime.answerPrompt(
              promptLocalMessageId: entry.message.id,
              optionId: 'once',
            ),
          );
          checks.expect(
            result.state,
            HermesPromptAnswerActionState.submitUnknown,
          );
          final request = f.mailbox.requests.singleWhere(
            (r) => r['operation'] == 'actions',
          );
          final actor = await f.runtime.gateway('gw-vector');
          Map<String, dynamic> ack(String answerId) => {
            'protocolVersion': 3,
            'type': 'prompt_answer_accepted',
            'gatewayId': 'gw-vector',
            'channelId': mailboxRoot,
            'conversationId': mailboxRoot,
            'promptMessageId': mailboxGeneration,
            'promptId': 'abcdef.12345678',
            'answerId': answerId,
            'optionId': 'once',
            'promptVersion': 'a' * 64,
            'state': 'submitted',
            'bufferId': mailboxRoot,
            'eventId': '33333333-3333-4333-8333-333333333333',
            'sequence': 2,
          };
          await f.mailbox.reply(
            'actions_result',
            ack(
              ours ? result.answerId! : '44444444-4444-4444-8444-444444444444',
            ),
            requestId: request['request_id'],
          );
          await actor.poll();
          final target = await repository.loadPromptAnswerTarget(
            entry.message.id,
          );
          if (ours) {
            checks.expect(target.prompt.pendingAnswer, isNull);
            checks.expect(target.prompt.state, HermesPromptState.submitted);
            checks.expect(
              logs,
              contains(contains('event=api.hermes_prompt_reconciliation.ok')),
            );
          } else {
            checks.expect(
              target.prompt.pendingAnswer?.state,
              HermesPromptPendingState.submitUnknown,
            );
            checks.expect(
              logs,
              contains(
                allOf(
                  contains('event=api.hermes_prompt_reconciliation.blocked'),
                  contains('reason=answer_identity_mismatch'),
                  contains('errorCode=hermes_send_refused'),
                ),
              ),
            );
          }
          checks.expect(
            f.mailbox.requests.where((r) => r['operation'] == 'actions'),
            hasLength(1),
          );
        });
      } finally {
        await _advance(tester, f.runtime.close);
        await tester.runAsync(f.db.close);
        AppLogger.instance.clearSessionSink();
      }
    });
  }
  for (final (code, failRefresh, prefetched) in [
    ('prompt_outdated', false, false),
    ('idempotency_conflict', false, false),
    ('prompt_outdated', true, false),
    ('prompt_outdated', false, true),
  ]) {
    test(
      'prompt refusal $code is definitive, refresh failure=$failRefresh prefetched=$prefetched',
      () async {
        final f = await runtimeTestFixture();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(() async {
          await f.runtime.close();
          await f.runtime.repository.settleIconAssignments();
          await f.db.close();
          AppLogger.instance.clearSessionSink();
        });
        await f.runtime.start(runtimeTestRoutes);
        await f.mailbox.reply('event', mailboxApprovalEvent(1, 'a'));
        await f.runtime.tick();
        final repository = f.runtime.repository;
        final conversation = (await repository.findLatestE2eConversationId(
          'gw-vector',
        ))!;
        final entry =
            (await repository.watchRichConversationMessages(conversation).first)
                .single;
        f.mailbox.refusalOperation = 'actions';
        f.mailbox.refusalCode = code;
        if (failRefresh) {
          f.mailbox.operationRefusals['events'] = 'invalid_shape';
        }
        final reads = f.mailbox.requests
            .where((r) => r['operation'] == 'events')
            .length;
        if (code == 'prompt_outdated') {
          f.mailbox.history.add(mailboxApprovalEvent(2, 'b'));
        }
        if (prefetched) {
          final actor = await f.runtime.gateway('gw-vector');
          await actor.request('events', {
            'query': {
              'protocolVersion': 3,
              'accept':
                  'typed_text_actions,typed_text_events,history_gaps,conversation_threads,interactive_prompts',
              ...mailboxScope,
              'after': 1,
              'limit': 100,
            },
          });
        }
        final result = await withHermesShownPrompt(
          entry.prompt!,
          () => f.runtime.answerPrompt(
            promptLocalMessageId: entry.message.id,
            optionId: 'once',
          ),
        );
        expect(
          result.state,
          code == 'prompt_outdated'
              ? HermesPromptAnswerActionState.unavailable
              : HermesPromptAnswerActionState.failed,
        );
        expect(
          logs,
          contains(
            allOf(contains('connectorCode=$code'), contains('degraded')),
          ),
        );
        final target = await repository.loadPromptAnswerTarget(
          entry.message.id,
        );
        expect(
          target.prompt.pendingAnswer?.state,
          isNot(HermesPromptPendingState.submitUnknown),
        );
        if (failRefresh) {
          expect(target.prompt.state, HermesPromptState.outdated);
          expect(
            target.prompt.pendingAnswer?.state,
            HermesPromptPendingState.failed,
          );
          expect(
            logs,
            contains(
              allOf(
                contains('event=api.hermes_prompt_refresh.failed'),
                contains('connectorCode=invalid_shape'),
                contains('errorRuntimeType='),
                contains('errorCode=hermes_connector_refused'),
              ),
            ),
          );
        } else if (code == 'prompt_outdated') {
          expect(
            f.mailbox.requests.where((r) => r['operation'] == 'events').length,
            greaterThan(reads),
          );
          expect(target.prompt.promptVersion, 'b' * 64);
          expect(target.prompt.pendingAnswer, isNull);
          f.mailbox.refusalOperation = null;
          final retry = await withHermesShownPrompt(
            target.prompt,
            () => f.runtime.answerPrompt(
              promptLocalMessageId: entry.message.id,
              optionId: 'once',
            ),
          );
          expect(retry.state, HermesPromptAnswerActionState.submitted);
          expect(retry.answerId, isNot(result.answerId));
          expect(
            f.mailbox.requests.where((r) => r['operation'] == 'actions'),
            hasLength(2),
          );
        } else {
          expect(
            target.prompt.pendingAnswer?.state,
            HermesPromptPendingState.failed,
          );
        }
      },
    );
  }
  test(
    'durable topology hint refreshes on a later mailbox poll without live',
    () async {
      final f = await runtimeTestFixture();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(() async {
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
        AppLogger.instance.clearSessionSink();
      });
      await f.runtime.start(runtimeTestRoutes);
      final reads = f.mailbox.conversationReads;
      final fetches = f.mailbox.fetchAfters.length;
      f.mailbox.descriptorRevision = 2;
      f.mailbox.descriptorTitle = 'PRIVATE-DURABLE-TITLE';
      // This mailbox has no live lane. reply queues an encrypted envelope; only
      // a subsequent fetch can deliver it, even with an empty poll in between.
      await f.mailbox.reply('live', {
        'type': 'live',
        'event': {
          'version': 2,
          'type': 'topology_changed',
          'topologyRevision': 2,
        },
      });
      f.mailbox.emptyFetches = 1;
      await f.runtime.tick();
      expect(f.mailbox.conversationReads, reads);
      await f.runtime.tick();
      expect(f.mailbox.fetchAfters.length, greaterThan(fetches));
      expect(f.mailbox.conversationReads, reads + 1);
      expect(
        (await f.db.select(f.db.conversations).getSingle()).title,
        'PRIVATE-DURABLE-TITLE',
      );
      final binding = await f.db.select(f.db.hermesChannelBindings).getSingle();
      expect(binding.remoteRevision, 2);
      expect(
        logs,
        contains(contains('event=api.hermes_conversation_refresh.ok')),
      );
      expect(logs.join(), isNot(contains('PRIVATE-DURABLE-TITLE')));
      expect(f.connections(), 1);
      expect(f.mailbox.history, isEmpty);
    },
  );
  testWidgets(
    'default conversation refresh clock keeps real-time retry semantics',
    (tester) async {
      final f = (await tester.runAsync(runtimeTestFixture))!;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      try {
        await tester.runAsync(() async {
          await _startManually(f.runtime);
          f.mailbox.operationRefusals['conversations'] = 'invalid_shape';
          await f.mailbox.reply('live', {
            'type': 'live',
            'event': {
              'version': 2,
              'type': 'topology_changed',
              'topologyRevision': 2,
            },
          });
          await f.runtime.tick();
        });
        expect(
          logs,
          contains(contains('event=api.hermes_conversation_refresh.failed')),
        );
        final reads = f.mailbox.conversationReads;
        final attempts = f.mailbox.requests
            .where((request) => request['operation'] == 'conversations')
            .length;
        f.mailbox.operationRefusals.clear();
        // Advancing timer time does not expire a DateTime.now deadline.
        await tester.pump(const Duration(seconds: 31));
        await tester.runAsync(f.runtime.tick);
        expect(f.mailbox.conversationReads, reads);
        expect(
          f.mailbox.requests.where(
            (request) => request['operation'] == 'conversations',
          ),
          hasLength(attempts),
        );
      } finally {
        await tester.runAsync(() async {
          await f.runtime.close();
          await f.runtime.repository.settleIconAssignments();
          await f.db.close();
        });
        AppLogger.instance.clearSessionSink();
      }
    },
  );
  test(
    'topology hint refreshes with an injected clock earlier than real time',
    () async {
      final f = await runtimeTestFixture();
      final runtime = HermesE2eRuntime(
        identity: f.runtime.identity,
        repository: f.runtime.repository,
        requireCurrent: f.runtime.requireCurrent,
        connect: f.runtime.connect,
        conversationRefreshNow: () => DateTime.utc(2020),
      );
      addTearDown(() async {
        await runtime.close();
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
      });
      await _startManually(runtime);
      final reads = f.mailbox.conversationReads;
      f.mailbox.descriptorRevision = 2;
      f.mailbox.descriptorTitle = 'Updated descriptor';
      await f.mailbox.reply('live', {
        'type': 'live',
        'event': {
          'version': 2,
          'type': 'topology_changed',
          'topologyRevision': 2,
        },
      });
      await runtime.tick();
      expect(f.mailbox.conversationReads, reads + 1);
      expect(
        (await f.db.select(f.db.conversations).getSingle()).title,
        'Updated descriptor',
      );
      final binding = await f.db.select(f.db.hermesChannelBindings).getSingle();
      expect(binding.remoteRevision, 2);
    },
  );
  for (final failsFirst in [false, true]) {
    test(
      'topology hint alone refreshes descriptors retry=$failsFirst',
      () async {
        final f = await runtimeTestFixture();
        var refreshClockOffset = Duration.zero;
        final runtime = HermesE2eRuntime(
          identity: f.runtime.identity,
          repository: f.runtime.repository,
          requireCurrent: f.runtime.requireCurrent,
          connect: f.runtime.connect,
          conversationRefreshNow: () => DateTime.now().add(refreshClockOffset),
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(() async {
          await runtime.close();
          await f.runtime.close();
          await f.runtime.repository.settleIconAssignments();
          await f.db.close();
          AppLogger.instance.clearSessionSink();
        });
        await _startManually(runtime);
        expect(
          (await f.db.select(f.db.conversations).getSingle()).title,
          'Agent chat',
        );
        final reads = f.mailbox.conversationReads;
        f.mailbox.descriptorRevision = 2;
        f.mailbox.descriptorTitle = 'PRIVATE-NEW-DESCRIPTOR-TITLE';
        if (failsFirst) {
          f.mailbox.operationRefusals['conversations'] = 'invalid_shape';
        }
        await f.mailbox.reply('live', {
          'type': 'live',
          'event': {
            'version': 2,
            'type': 'topology_changed',
            'topologyRevision': 2,
          },
        });
        await runtime.tick();
        expect(f.mailbox.conversationReads, failsFirst ? reads : reads + 1);
        expect(
          logs,
          contains(contains('event=api.hermes_conversation_refresh.started')),
        );
        if (failsFirst) {
          expect(
            logs,
            contains(
              allOf(
                contains('event=api.hermes_conversation_refresh.failed'),
                contains('errorCode=hermes_connector_refused'),
                contains('errorRuntimeType='),
              ),
            ),
          );
          expect(
            (await f.db.select(f.db.conversations).getSingle()).title,
            'Agent chat',
          );
          f.mailbox.operationRefusals.clear();
          await runtime.tick();
          expect(f.mailbox.conversationReads, reads);
          // Production backoff must recover without another hint or restart.
          refreshClockOffset = const Duration(seconds: 31);
          await runtime.tick();
        }
        expect(
          (await f.db.select(f.db.conversations).getSingle()).title,
          'PRIVATE-NEW-DESCRIPTOR-TITLE',
        );
        expect(
          logs,
          contains(contains('event=api.hermes_conversation_refresh.ok')),
        );
        expect(f.mailbox.history, isEmpty);
        expect(f.connections(), 1);
        expect(logs.join(), isNot(contains('PRIVATE-NEW-DESCRIPTOR-TITLE')));
        // A replayed descriptor cannot roll the newer saved title back.
        f.mailbox.descriptorRevision = 1;
        f.mailbox.descriptorTitle = 'OLD-TITLE';
        await f.mailbox.reply('live', {
          'type': 'live',
          'event': {
            'version': 2,
            'type': 'topology_changed',
            'topologyRevision': 2,
          },
        });
        await runtime.tick();
        expect(
          (await f.db.select(f.db.conversations).getSingle()).title,
          'PRIVATE-NEW-DESCRIPTOR-TITLE',
        );
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );
  }
  test(
    'rename title command uses a separate request and settles before text',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      f.mailbox.echoActions = false;
      final conversation = await f.runtime.repository
          .findLatestE2eConversationId('gw-vector');
      final mutation = await f.runtime.repository.renameConversation(
        conversation!,
        title: 'private-title-canary',
      );
      expect(mutation.value, isNotNull);
      await f.runtime.tick();
      final patches = f.mailbox.requests.where(
        (p) => p['operation'] == 'patch_conversation',
      );
      final actions = f.mailbox.requests.where(
        (p) => p['operation'] == 'actions',
      );
      expect(patches, hasLength(1));
      expect(actions, hasLength(1));
      expect(actions.single['body']['text'], '/title private-title-canary');
      expect(
        actions.single['body']['clientMessageId'],
        mutation.value!.clientActionId,
      );
      expect(actions.single['request_id'], isNot(patches.single['request_id']));
      expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
      await f.runtime.repository.queueText(
        conversationId: conversation,
        text: 'following text',
      );
      await f.runtime.tick();
      expect(f.mailbox.sentText, 'following text');
      expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
      expect(f.connections(), 1);
    },
  );

  for (final reader in _MutationReplyReader.values) {
    for (final reply in _MutationReplyCase.values) {
      final name = reply == _MutationReplyCase.patchTombstone
          ? 'encrypted PATCH tombstone preserves local children and the pending rename'
          : 'encrypted mutation reply parity for ${reply.name}';
      test(
        '$name (${reader.name})',
        () => _exerciseMutationReply(reader, reply),
      );
    }
  }

  test(
    'repeated encrypted PATCH mismatches back off and recover at the same request ID',
    _repeatMutationMismatch,
  );

  for (final media in [false, true]) {
    final owner = media ? 'media intent' : 'rename';
    test(
      'signed $owner refusal survives an interrupted rejection commit',
      () => _exerciseInterruptedRefusal(media: media),
    );
  }

  for (final fenced in [false, true]) {
    test(
      'durable result replays an accepted rename after a failed write with '
      '${fenced ? 'a changed mutation fence' : 'the original mutation fence'}',
      () => _renameResultSurvivesFailedWrite(fenced: fenced),
    );
  }
  for (final fenced in [false, true]) {
    test(
      'durable result handles media acceptance with '
      '${fenced ? 'a changed transfer fence' : 'interrupted inbox cleanup'}',
      () => _mediaAcceptanceRecovery(fenced: fenced),
    );
  }
  test(
    'durable result settles a late media acceptance as obsolete after its '
    'upload is retired',
    () => _mediaAcceptanceRecovery(fenced: false, retiredUpload: true),
  );
  for (final changed in [false, true]) {
    test(
      'durable result checks an older cursor ACK with '
      '${changed ? 'changed' : 'matching'} media dispositions',
      () => _olderCursorAck(changed: changed),
    );
    test(
      'durable result checks a master-written cursor ACK with '
      '${changed ? 'changed' : 'matching'} media dispositions',
      () => _olderCursorAck(changed: changed, legacy: true),
    );
  }

  for (final code in ['revision_conflict', 'invalid_shape']) {
    test(
      'rename $code settles and never starves text, including restart',
      () async {
        final f = await runtimeTestFixture();
        HermesE2eRuntime? restarted;
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(() async {
          AppLogger.instance.clearSessionSink();
          await restarted?.close();
          await f.runtime.close();
          await f.runtime.repository.settleIconAssignments();
          await restarted?.repository.settleIconAssignments();
          await f.db.close();
        });
        await f.runtime.start(runtimeTestRoutes);
        f.mailbox.echoActions = false;
        final repository = f.runtime.repository;
        final conversation = (await repository.findLatestE2eConversationId(
          'gw-vector',
        ))!;
        final rename = await repository.renameConversation(
          conversation,
          title: 'private-refused-title',
        );
        final first = await repository.queueText(
          conversationId: conversation,
          text: 'same conversation',
        );
        final other = await repository.createConversationWithText(
          'gw-vector',
          'other conversation',
        );
        expect(other.value, isNotNull);
        f.mailbox.refusalOperation = 'patch_conversation';
        f.mailbox.refusalCode = code;
        f.mailbox.descriptorRevision = 2;
        f.mailbox.descriptorTitle = 'real remote title';
        for (var i = 0; i < 3; i++) {
          await f.runtime.tick();
        }
        expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
        final row = await f.db
            .select(f.db.hermesConversationMutations)
            .getSingle();
        expect(row.lastOutcome, 'rejected');
        expect(
          f.mailbox.requests.where(
            (r) => r['operation'] == 'patch_conversation',
          ),
          hasLength(1),
        );
        final delivered = await repository
            .watchConversationDelivery(conversation)
            .first;
        expect(
          delivered.messages[first.localMessageId]!.status,
          HermesMessageDeliveryStatus.sent,
        );
        final saved = await (f.db.select(
          f.db.conversations,
        )..where((t) => t.id.equals(conversation))).getSingle();
        expect(saved.title, 'real remote title');
        expect(logs.join(), contains('stage=conversation_mutation'));
        expect(logs.join(), contains('connectorCode=$code'));
        expect(logs.join(), contains('expectedRevision=1'));
        expect(logs.join(), contains('actualRevision=2'));
        expect(logs.join(), isNot(contains('private-refused-title')));
        await f.runtime.close();
        restarted = HermesE2eRuntime(
          identity: const LocalDataIdentity.guest(),
          repository: DriftHermesMessengerRepository(f.db),
          requireCurrent: () {},
          connect:
              ({
                required url,
                required binding,
                required endpoint,
                required sign,
                required epoch,
                required routing,
                pairId,
                now,
              }) async => f.mailbox,
        );
        await restarted.start(runtimeTestRoutes);
        await restarted.tick();
        expect(
          f.mailbox.requests.where(
            (r) => r['operation'] == 'patch_conversation',
          ),
          hasLength(1),
        );
        final again = await restarted.repository.renameConversation(
          conversation,
          title: 'try again',
        );
        expect(
          again.value!.clientActionId,
          isNot(rename.value!.clientActionId),
        );
        expect(again.value!.expectedRevision, 2);
      },
    );
  }

  test(
    'failed conflict refresh logs and retries without replaying the mutation',
    () async {
      final f = await runtimeTestFixture();
      HermesE2eRuntime? restarted;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(() async {
        AppLogger.instance.clearSessionSink();
        await restarted?.close();
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await restarted?.repository.settleIconAssignments();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      f.mailbox.echoActions = false;
      final repository = f.runtime.repository;
      final conversation = (await repository.findLatestE2eConversationId(
        'gw-vector',
      ))!;
      await repository.renameConversation(
        conversation,
        title: 'private-refresh-title',
      );
      await repository.queueText(
        conversationId: conversation,
        text: 'independent text',
      );
      f.mailbox.refusalOperation = 'patch_conversation';
      f.mailbox.refusalCode = 'invalid_shape';
      f.mailbox.operationRefusals['conversations'] = 'invalid_shape';
      await f.runtime.tick();
      expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
      final refreshes = f.mailbox.requests
          .where((p) => p['operation'] == 'conversations')
          .length;
      await f.runtime.tick();
      expect(
        f.mailbox.requests.where((p) => p['operation'] == 'conversations'),
        hasLength(refreshes),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('stage=mutation_refresh'),
            contains('errorCode=hermes_connector_refused'),
            contains('errorRuntimeType='),
          ),
        ),
      );
      expect(
        (await f.db.select(f.db.hermesConversationMutations).getSingle())
            .lastOutcome,
        'rejected',
      );
      await f.runtime.close();
      f.mailbox.operationRefusals.clear();
      f.mailbox.descriptorRevision = 2;
      f.mailbox.descriptorTitle = 'real remote title';
      restarted = HermesE2eRuntime(
        identity: const LocalDataIdentity.guest(),
        repository: DriftHermesMessengerRepository(f.db),
        requireCurrent: () {},
        connect:
            ({
              required url,
              required binding,
              required endpoint,
              required sign,
              required epoch,
              required routing,
              pairId,
              now,
            }) async => f.mailbox,
      );
      await restarted.start(runtimeTestRoutes);
      expect(
        f.mailbox.requests.where((p) => p['operation'] == 'patch_conversation'),
        hasLength(1),
      );
      expect(
        (await f.db.select(f.db.conversations).getSingle()).title,
        'real remote title',
      );
    },
  );

  test(
    'mutation close failure logs and leaves independent text usable',
    () async {
      final f = await runtimeTestFixture();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(() async {
        AppLogger.instance.clearSessionSink();
        f.mailbox.failClose = false;
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      f.mailbox.echoActions = false;
      final repository = f.runtime.repository;
      final conversation = (await repository.findLatestE2eConversationId(
        'gw-vector',
      ))!;
      await repository.renameConversation(
        conversation,
        title: 'private-close-title',
      );
      await repository.queueText(
        conversationId: conversation,
        text: 'independent text',
      );
      f.mailbox.refusalOperation = 'patch_conversation';
      f.mailbox.refusalCode = 'work_busy';
      f.mailbox.failClose = true;
      await f.runtime.tick();
      expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
      expect(
        logs,
        contains(
          allOf(
            contains('stage=conversation_mutation'),
            contains('errorRuntimeType=StateError'),
            contains('errorCode=async_read_failed'),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('private-close-title')));
    },
  );

  test(
    'transient rename backs off across restart while text progresses',
    () async {
      final f = await runtimeTestFixture();
      HermesE2eRuntime? restarted;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(() async {
        AppLogger.instance.clearSessionSink();
        await restarted?.close();
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await restarted?.repository.settleIconAssignments();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      f.mailbox.echoActions = false;
      final repository = f.runtime.repository;
      final conversation = (await repository.findLatestE2eConversationId(
        'gw-vector',
      ))!;
      await repository.renameConversation(
        conversation,
        title: 'private-transient-title',
      );
      await repository.queueText(
        conversationId: conversation,
        text: 'independent text',
      );
      f.mailbox.refusalOperation = 'patch_conversation';
      f.mailbox.refusalCode = 'work_busy';
      await f.runtime.tick();
      expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
      expect(
        (await f.db.select(f.db.hermesConversationMutations).getSingle())
            .lastOutcome,
        'unknown',
      );
      for (var i = 0; i < 3; i++) {
        await f.runtime.tick();
      }
      expect(
        f.mailbox.requests.where((p) => p['operation'] == 'patch_conversation'),
        hasLength(1),
      );
      expect(logs.join(), contains('state=unknown'));
      expect(logs.join(), contains('retryDelaySeconds=60'));
      expect(logs.join(), contains('connectorCode=work_busy'));
      await f.runtime.close();
      restarted = HermesE2eRuntime(
        identity: const LocalDataIdentity.guest(),
        repository: DriftHermesMessengerRepository(f.db),
        requireCurrent: () {},
        connect:
            ({
              required url,
              required binding,
              required endpoint,
              required sign,
              required epoch,
              required routing,
              pairId,
              now,
            }) async => f.mailbox,
      );
      await restarted.start(runtimeTestRoutes);
      expect(
        f.mailbox.requests.where((p) => p['operation'] == 'patch_conversation'),
        hasLength(1),
      );
    },
  );

  test('a mismatched media result leaves the same channel usable', () async {
    var now = DateTime.now();
    var elapsed = Duration.zero;
    final f = await runtimeTestFixture(
      now: () => now,
      outboxElapsed: () => elapsed,
      mediaVault: _SendVault(),
    );
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final repository = f.runtime.repository;
    addTearDown(() async {
      await f.runtime.close();
      await repository.settleIconAssignments();
      await f.db.close();
    });
    await _startManually(f.runtime);
    final conversation = (await repository.findLatestE2eConversationId(
      'gw-vector',
    ))!;
    await _queueRefusedMedia(f.db, repository, conversation);
    const followingText = 'Following synthetic text';
    final text = await repository.queueText(
      conversationId: conversation,
      text: followingText,
    );
    final actor = await f.runtime.gateway('gw-vector');
    Iterable<Map<String, dynamic>> actions() => f.mailbox.requests
        .where((request) => request['operation'] == 'actions')
        .map((request) => protocolMap(request['body']));
    String? wrongMediaId;
    f.mailbox
      ..echoActions = false
      ..nextMediaStatusId = (mediaId, requestId) async {
        await _acknowledgePublishedResultRequest(f.mailbox, actor, requestId);
        return wrongMediaId = mediaId == 'ad' * 16 ? 'bc' * 16 : 'ad' * 16;
      };

    await f.runtime.tick();
    final rejected = await f.db.select(f.db.hermesMessageMedia).getSingle();
    final pending = await f.db.select(f.db.hermesOutboxItems).get();
    expect(wrongMediaId, isNotNull);
    expect(logs, contains(contains('reason=unmatched_owner')));
    expect(rejected.relayMediaId, isNull);
    expect(f.mailbox.mailboxOperations, isNot(contains('blob_reserve')));
    expect(actions(), isEmpty);

    const retryWindow = Duration(minutes: 1);
    now = now.add(retryWindow);
    elapsed += retryWindow;
    for (var tick = 0; tick < 3; tick++) {
      await f.runtime.tick();
    }

    expect(
      actions().where((body) => body['type'] == 'send_text'),
      contains(containsPair('text', followingText)),
      reason: 'The following text must publish on the same channel',
    );
    expect(pending, hasLength(2));
    expect(
      pending.map((row) => row.state),
      isNot(contains(HermesOutboxState.attempting)),
    );
    expect(rejected.transferState, isNot(HermesMediaTransferState.attempting));
    final ready = await f.db.select(f.db.hermesMessageMedia).getSingle();
    expect(ready.transferState, HermesMediaTransferState.ready);
    final state = await actor.transport.protocol.store.readSnapshot();
    final media = actions().singleWhere((body) => body['type'] == 'send_media');
    expect(ready.relayMediaId, isNotNull);
    expect(state['mediaWireIds'][ready.relayMediaId], media['mediaId']);
    expect(media['mediaId'], isNot(wrongMediaId));
    expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
    final delivery = await repository
        .watchConversationDelivery(conversation)
        .first;
    expect(
      delivery.messages[text.localMessageId]!.status,
      HermesMessageDeliveryStatus.sent,
    );
    expect(logs, contains(contains('outboxSettlement=settled_active')));
  });

  test(
    'exact signed acceptance commits an in-flight media send the user cancelled',
    () async {
      final f = await runtimeTestFixture(mediaVault: _SendVault());
      final repository = f.runtime.repository;
      addTearDown(() async {
        await f.runtime.close();
        await repository.settleIconAssignments();
        await f.db.close();
      });
      await _startManually(f.runtime);
      f.mailbox.echoActions = false;
      final conversation = (await repository.findLatestE2eConversationId(
        'gw-vector',
      ))!;
      await _queueRefusedMedia(f.db, repository, conversation);
      final actor = await f.runtime.gateway('gw-vector');
      int? cancelledMessage;
      HermesMessageMediaData? beforeAcceptance;
      f.mailbox.beforeActionsReply = (body) async {
        if (body['type'] != 'send_media') return;
        // The connector committed and ACKed delivery; its signed acceptance is
        // queued only after the user's cancellation has returned.
        await _acknowledgePublishedResultRequest(
          f.mailbox,
          actor,
          f.mailbox.requests.last['request_id'] as String,
        );
        final binding =
            await (f.db.select(f.db.hermesMessageBindings)..where(
                  (row) => row.clientMessageId.equals(
                    body['clientMessageId'] as String,
                  ),
                ))
                .getSingle();
        cancelledMessage = binding.localMessageId;
        await repository.cancelMessage(binding.localMessageId);
        beforeAcceptance = await f.db
            .select(f.db.hermesMessageMedia)
            .getSingle();
      };

      await f.runtime.tick();

      expect(beforeAcceptance?.cancelState, HermesMediaCancelState.requested);
      expect(
        beforeAcceptance?.transferState,
        HermesMediaTransferState.attempting,
      );
      final media = await f.db.select(f.db.hermesMessageMedia).getSingle();
      expect(media.transferState, HermesMediaTransferState.ready);
      expect(media.cancelState, HermesMediaCancelState.rejectedCommitted);
      expect(media.relayMediaId, isNotNull);
      expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
      final delivery = await repository
          .watchConversationDelivery(conversation)
          .first;
      expect(
        delivery.messages[cancelledMessage]!.status,
        HermesMessageDeliveryStatus.sent,
      );

      // The settled cancellation leaves no debt for a later tick to review.
      await f.runtime.tick();
      expect(
        f.mailbox.requests.where((p) => p['operation'] == 'media_cancel'),
        isEmpty,
      );
      expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
    },
  );

  group('a user cancel during a media send', () {
    late List<String> logs;
    late List<bool?> reachability;
    late _SendVault vault;
    late DriftHermesMessengerRepository repository;
    late ({
      HermesE2eRuntime runtime,
      RuntimeTestMailbox mailbox,
      AppDatabase db,
      int Function() connections,
    })
    f;

    setUp(() async {
      logs = [];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      reachability = [];
      vault = _SendVault();
      f = await runtimeTestFixture(
        mediaVault: vault,
        onConnectivity: (_, reachable) => reachability.add(reachable),
      );
      repository = f.runtime.repository;
      addTearDown(() async {
        await f.runtime.close();
        await repository.settleIconAssignments();
        await f.db.close();
      });
      await _startManually(f.runtime);
      final conversation = (await repository.findLatestE2eConversationId(
        'gw-vector',
      ))!;
      await _queueRefusedMedia(f.db, repository, conversation);
      f.mailbox.echoActions = false;
    });

    // File B's message, found through its single upload link.
    Future<HermesMessageBinding> fileB() async {
      final link = await f.db.select(f.db.hermesMessageMedia).getSingle();
      return (f.db.select(
        f.db.hermesMessageBindings,
      )..where((row) => row.id.equals(link.messageBindingId!))).getSingle();
    }

    int asked(String operation) =>
        f.mailbox.requests.where((p) => p['operation'] == operation).length;
    int mediaSends() => f.mailbox.requests
        .where(
          (p) =>
              p['operation'] == 'actions' && p['body']['type'] == 'send_media',
        )
        .length;
    Iterable<String> cancelLines() =>
        logs.where((line) => line.contains('reason=user_cancelled'));

    void expectAgentStayedReachable() {
      expect(logs.where((line) => line.contains('stage=tick ')), isEmpty);
      expect(f.mailbox.closes, 0, reason: 'the reader stays open');
      expect(f.connections(), 1);
      expect(reachability, isNot(contains(false)));
    }

    void expectOneCancelLine(HermesMessageBinding b) {
      final requestId = LogRef.opaque(b.clientMessageId!.replaceAll('-', ''));
      expect(cancelLines(), hasLength(1));
      expect(
        cancelLines().single,
        allOf(
          contains('event=api.hermes_path.observed'),
          contains('stage=outbox_send'),
          contains('state=cancelled'),
          contains('requestId=${requestId.token}'),
        ),
      );
    }

    test('during the upload ends the send quietly and leaves the remote '
        'cancel to media_cancel', () async {
      final b = await fileB();
      var cancelled = false;
      f.mailbox.nextMediaStatusId = (mediaId, _) async {
        await repository.cancelMessage(b.localMessageId);
        cancelled = true;
        return mediaId;
      };

      await f.runtime.tick();

      expect(cancelled, isTrue);
      expect(mediaSends(), 0);
      expectAgentStayedReachable();
      final row = await f.db.select(f.db.hermesOutboxItems).getSingle();
      expect(row.state, HermesOutboxState.cancelled);
      final link = await f.db.select(f.db.hermesMessageMedia).getSingle();
      expect(link.cancelState, HermesMediaCancelState.requested);
      expect(link.transferState, HermesMediaTransferState.attempting);
      expectOneCancelLine(b);
      expect(
        await repository.watchMediaCancellationGatewayIds().first,
        contains('gw-vector'),
      );
    });

    test('during the file read ends the send before any upload', () async {
      final b = await fileB();
      var cancelled = false;
      vault.whileReading = () async {
        await repository.cancelMessage(b.localMessageId);
        cancelled = true;
      };

      await f.runtime.tick();

      expect(cancelled, isTrue);
      expect(asked('media_intent'), 0);
      expect(mediaSends(), 0);
      expectAgentStayedReachable();
      final row = await f.db.select(f.db.hermesOutboxItems).getSingle();
      expect(row.state, HermesOutboxState.cancelled);
      final link = await f.db.select(f.db.hermesMessageMedia).getSingle();
      expect(link.cancelState, HermesMediaCancelState.cancelled);
      expect(link.remoteActionStartedAt, isNull);
      expectOneCancelLine(b);
      expect(
        await repository.watchMediaCancellationGatewayIds().first,
        isNot(contains('gw-vector')),
      );
    });

    test(
      'an interrupted-send recovery during the upload is not a cancel',
      () async {
        var recovered = false;
        f.mailbox.nextMediaStatusId = (mediaId, _) async {
          await repository.recoverInterruptedOutbox();
          recovered = true;
          return mediaId;
        };

        await f.runtime.tick();

        expect(recovered, isTrue);
        expect(mediaSends(), 0);
        expect(logs, contains(contains('reason=recovery_blocked')));
        expect(cancelLines(), isEmpty);
        final link = await f.db.select(f.db.hermesMessageMedia).getSingle();
        expect(link.cancelState, HermesMediaCancelState.none);
        expect(link.transferState, HermesMediaTransferState.outcomeUnknown);
      },
    );

    test('a cancel then Retry during the file read is not a finished '
        'cancel', () async {
      final b = await fileB();
      var retried = false;
      vault.whileReading = () async {
        await repository.cancelMessage(b.localMessageId);
        await repository.retryMessage(b.localMessageId);
        retried = true;
      };

      await f.runtime.tick();

      expect(retried, isTrue);
      expect(asked('media_intent'), 0);
      expect(mediaSends(), 0);
      expect(logs, contains(contains('reason=recovery_blocked')));
      expect(cancelLines(), isEmpty);
      final row = await f.db.select(f.db.hermesOutboxItems).getSingle();
      expect(row.state, HermesOutboxState.queued);
      final link = await f.db.select(f.db.hermesMessageMedia).getSingle();
      expect(link.cancelState, HermesMediaCancelState.none);
    });
  });

  test('a refused upload piece waits for Retry-After while the agent stays '
      'connected and its text still arrives', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final reachability = <bool?>[];
    var elapsed = Duration.zero;
    final start = DateTime.now();
    final f = await runtimeTestFixture(
      mediaVault: _SendVault(),
      now: () => start.add(elapsed),
      outboxElapsed: () => elapsed,
      onConnectivity: (_, reachable) => reachability.add(reachable),
    );
    final repository = f.runtime.repository;
    addTearDown(() async {
      await f.runtime.close();
      await repository.settleIconAssignments();
      await f.db.close();
    });
    await _startManually(f.runtime);
    final conversation = (await repository.findLatestE2eConversationId(
      'gw-vector',
    ))!;
    await _queueRefusedMedia(f.db, repository, conversation);
    var puts = 0;
    f.mailbox.beforeBlob = (method, index) {
      if (method == 'PUT' && puts++ == 0) {
        throw const HermesBlobRateLimited(retryAfter: Duration(seconds: 40));
      }
    };
    int intents() => f.mailbox.requests
        .where((p) => p['operation'] == 'media_intent')
        .length;
    // The table keeps whole seconds; 40 s stays well apart from the 30 s floor.
    final before = DateTime.fromMillisecondsSinceEpoch(
      DateTime.now().millisecondsSinceEpoch ~/ 1000 * 1000,
    );

    await f.runtime.tick();

    final parked = (await f.db.select(f.db.hermesOutboxItems).get()).where(
      (row) => row.state == HermesOutboxState.backoff,
    );
    expect(parked, hasLength(1));
    expect(
      parked.single.reasonCode,
      HermesOutboxReasonCode.interruptedAttempt,
      reason: 'the media owner settles the attempt once',
    );
    expect(
      parked.single.nextAttemptAt!.isBefore(
        before.add(const Duration(seconds: 40)),
      ),
      isFalse,
      reason: 'the next upload attempt must not come before Retry-After',
    );
    expect(logs.join(), contains('outboxSettlement=backoff'));
    expect(f.mailbox.closes, 0, reason: 'the reader stays open');
    expect(f.connections(), 1);
    expect(reachability, isNot(contains(false)));
    expect(logs.join(), contains('reason=blob_rate_limited'));
    expect(logs.join(), contains('errorCode=provider_rate_limited'));
    expect(logs.join(), isNot(contains('stage=tick ')));

    // During the wait the agent's text still arrives on the same reader.
    await f.mailbox.reply('event', mailboxTextEvent(1));
    elapsed = const Duration(seconds: 20);
    await f.runtime.tick();

    expect(
      (await repository.loadGatewayRecovery('gw-vector'))!.receiveCursor,
      1,
    );
    expect(puts, 1, reason: 'no piece is sent again before Retry-After');
    expect(intents(), 1);
    expect(f.connections(), 1);
    expect(reachability, isNot(contains(false)));

    // retryAt is real wall time; this fake clock started before the setup.
    elapsed = const Duration(seconds: 90);
    await f.runtime.tick();

    expect(intents(), 2, reason: 'the upload retries after the wait');
    expect(puts, 2);
  });

  group('a connector wait in a media_status refusal', () {
    final bytes = List<int>.generate(2 * 65536 + 10, (i) => i % 253);
    late List<String> logs;
    late List<bool?> reachability;
    late DateTime before;
    var elapsed = Duration.zero;
    var puts = 0;
    late ({
      HermesE2eRuntime runtime,
      RuntimeTestMailbox mailbox,
      AppDatabase db,
      int Function() connections,
    })
    f;
    int asked(String operation) =>
        f.mailbox.requests.where((p) => p['operation'] == operation).length;
    int mediaSends() => f.mailbox.requests
        .where(
          (p) =>
              p['operation'] == 'actions' && p['body']['type'] == 'send_media',
        )
        .length;

    // Uploads three pieces; the connector refuses [operation] once.
    Future<void> refuseOnce(String operation, String code, int? wait) async {
      logs = [];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      reachability = [];
      elapsed = Duration.zero;
      puts = 0;
      final start = DateTime.now();
      f = await runtimeTestFixture(
        mediaVault: _SendVault(bytes),
        now: () => start.add(elapsed),
        outboxElapsed: () => elapsed,
        onConnectivity: (_, reachable) => reachability.add(reachable),
      );
      final repository = f.runtime.repository;
      addTearDown(() async {
        await f.runtime.close();
        await repository.settleIconAssignments();
        await f.db.close();
      });
      await _startManually(f.runtime);
      final conversation = (await repository.findLatestE2eConversationId(
        'gw-vector',
      ))!;
      await _queueRefusedMedia(f.db, repository, conversation, bytes: bytes);
      f.mailbox
        ..echoActions = false
        ..beforeBlob = (method, _) {
          if (method == 'PUT') puts++;
        }
        ..nextRefusals[operation] = (code: code, retryAfterMs: wait);
      before = DateTime.fromMillisecondsSinceEpoch(
        DateTime.now().millisecondsSinceEpoch ~/ 1000 * 1000,
      );
      await f.runtime.tick();
    }

    test('parks the upload for the wait, keeps the agent connected and '
        'resumes without sending a piece again', () async {
      await refuseOnce('media_status', 'media_incomplete', 40000);

      expect(f.mailbox.closes, 0, reason: 'the reader stays open');
      expect(f.connections(), 1);
      expect(reachability, isNot(contains(false)));
      final parked = await f.db.select(f.db.hermesOutboxItems).getSingle();
      expect(parked.state, HermesOutboxState.backoff);
      expect(
        parked.nextAttemptAt!.isBefore(before.add(const Duration(seconds: 40))),
        isFalse,
        reason: 'the next upload attempt must not come before the wait',
      );
      expect(logs.join(), isNot(contains('stage=tick ')));
      expect(logs.join(), contains('reason=blob_rate_limited'));
      expect(
        logs,
        contains(
          allOf(
            contains('operation=media_status'),
            contains('connectorCode=media_incomplete'),
            contains('retryAfterMs=40000'),
          ),
        ),
      );
      expect(puts, 3);

      elapsed = const Duration(seconds: 90);
      await f.runtime.tick();

      expect(puts, 3, reason: 'accepted pieces are not sent again');
      expect(asked('media_status'), 2);
      expect(mediaSends(), 1);
      final media = await f.db.select(f.db.hermesMessageMedia).getSingle();
      expect(media.transferState, HermesMediaTransferState.ready);
      expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
    });

    for (final c in [
      for (final wait in [null, 0, 3600001])
        (op: 'media_status', code: 'media_incomplete', wait: wait, puts: 6),
      (
        op: 'media_status',
        code: 'blob_transport_refused',
        wait: 40000,
        puts: 3,
      ),
      (op: 'media_intent', code: 'media_incomplete', wait: 40000, puts: 3),
    ]) {
      test('${c.op} ${c.code} with retry_after_ms ${c.wait} is handled as '
          'before', () async {
        final deterministic = c.code == 'blob_transport_refused';
        await refuseOnce(c.op, c.code, c.wait);

        expect(logs.join(), isNot(contains('reason=blob_rate_limited')));
        expect(
          logs,
          isNot(
            contains(
              allOf(contains('connectorCode='), contains('retryAfterMs=')),
            ),
          ),
        );
        expect(f.mailbox.closes, deterministic ? 0 : greaterThan(0));

        elapsed = const Duration(seconds: 90);
        for (var tick = 0; tick < 3; tick++) {
          await f.runtime.tick();
        }

        expect(puts, c.puts);
        expect(asked(c.op), deterministic ? 1 : 2);
        final media = await f.db.select(f.db.hermesMessageMedia).getSingle();
        expect(
          media.transferState,
          deterministic
              ? HermesMediaTransferState.failed
              : HermesMediaTransferState.ready,
        );
      });
    }
  });

  test(
    'a late signed refusal settles a media send that timed out in session',
    () async {
      // A frozen outbox clock keeps the parked row's 30 s backoff unexpired,
      // so no claim scan retries the send between the ticks below.
      final f = await runtimeTestFixture(
        mediaVault: _SendVault(),
        outboxElapsed: () => Duration.zero,
      );
      final repository = f.runtime.repository;
      addTearDown(() async {
        await f.runtime.close();
        await repository.settleIconAssignments();
        await f.db.close();
      });
      await _startManually(f.runtime);
      final conversation = (await repository.findLatestE2eConversationId(
        'gw-vector',
      ))!;
      await _queueRefusedMedia(f.db, repository, conversation);
      late final ({int attempt, int transfer}) sent;
      final requestId = _timeOutAfterDelivery(
        f.mailbox,
        await f.runtime.gateway('gw-vector'),
        operation: 'media_intent',
        delivered: (_) async => sent = await _sentFences(f.db),
      );

      await f.runtime.tick();

      _resumeAfterTimeout(f.mailbox);
      // The abandoned request parks its row in this session at the same
      // attempt fence; only the transfer fence moves.
      final parked = await f.db.select(f.db.hermesOutboxItems).getSingle();
      expect(parked.state, HermesOutboxState.backoff);
      expect(parked.reasonCode, HermesOutboxReasonCode.interruptedAttempt);
      expect(parked.attemptFence, sent.attempt);
      final abandoned = await f.db.select(f.db.hermesMessageMedia).getSingle();
      expect(abandoned.transferState, HermesMediaTransferState.outcomeUnknown);
      expect(abandoned.transferFence, sent.transfer + 1);
      expect(
        (await _durableResultStore()
            .readSnapshot())['pendingRequests'][requestId()],
        isNotNull,
      );

      await f.mailbox.reply('error', {
        'code': 'idempotency_conflict',
        'retry_after_ms': null,
      }, requestId: requestId());
      await f.runtime.tick();

      final media = await f.db.select(f.db.hermesMessageMedia).getSingle();
      expect(media.transferState, HermesMediaTransferState.failed);
      expect(media.transferReasonCode, HermesMediaReasonCode.remoteRejected);
      final item = await f.db.select(f.db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.failed);
      expect(item.reasonCode, HermesOutboxReasonCode.remoteRejected);
      expect(
        f.mailbox.requests.where((p) => p['operation'] == 'media_intent'),
        hasLength(1),
      );
    },
  );

  for (final cancelState in [
    HermesMediaCancelState.attempting,
    HermesMediaCancelState.outcomeUnknown,
    HermesMediaCancelState.cancelled,
  ]) {
    test('exact signed acceptance commits a media send whose cancellation '
        'is ${cancelState.name}', () async {
      final f = await runtimeTestFixture(mediaVault: _SendVault());
      final repository = f.runtime.repository;
      addTearDown(() async {
        await f.runtime.close();
        await repository.settleIconAssignments();
        await f.db.close();
      });
      await _startManually(f.runtime);
      f.mailbox.echoActions = false;
      final conversation = (await repository.findLatestE2eConversationId(
        'gw-vector',
      ))!;
      await _queueRefusedMedia(f.db, repository, conversation);
      final actor = await f.runtime.gateway('gw-vector');
      int? cancelledMessage;
      int? sentFence;
      f.mailbox.beforeActionsReply = (body) async {
        if (body['type'] != 'send_media') return;
        await _acknowledgePublishedResultRequest(
          f.mailbox,
          actor,
          f.mailbox.requests.last['request_id'] as String,
        );
        sentFence = (await _sentFences(f.db)).transfer;
        cancelledMessage = await _cancelSendingMedia(
          f.db,
          repository,
          body['clientMessageId'] as String,
        );
        // A cancellation claim, its restart recovery or its confirmed result
        // moves the fence once more before the acceptance is read.
        await f.db
            .update(f.db.hermesMessageMedia)
            .write(
              HermesMessageMediaCompanion(
                cancelState: Value(cancelState),
                transferFence: Value(sentFence! + 2),
              ),
            );
      };

      await f.runtime.tick();

      final media = await f.db.select(f.db.hermesMessageMedia).getSingle();
      expect(media.transferFence, sentFence! + 2);
      expect(media.transferState, HermesMediaTransferState.ready);
      expect(media.cancelState, HermesMediaCancelState.rejectedCommitted);
      expect(media.relayMediaId, isNotNull);
      expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
      final delivery = await repository
          .watchConversationDelivery(conversation)
          .first;
      expect(
        delivery.messages[cancelledMessage]!.status,
        HermesMessageDeliveryStatus.sent,
      );

      await f.runtime.tick();
      expect(
        f.mailbox.requests.where((p) => p['operation'] == 'media_cancel'),
        isEmpty,
      );
      expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
    });
  }

  test(
    'a cancelled media send commits when its acceptance overtakes media_cancel',
    () async {
      final f = await runtimeTestFixture(mediaVault: _SendVault());
      final repository = f.runtime.repository;
      addTearDown(() async {
        await f.runtime.close();
        await repository.settleIconAssignments();
        await f.db.close();
      });
      await _startManually(f.runtime);
      f.mailbox.echoActions = false;
      final conversation = (await repository.findLatestE2eConversationId(
        'gw-vector',
      ))!;
      await _queueRefusedMedia(f.db, repository, conversation);
      int? cancelledMessage;
      // The connector holds the committed send; the user cancels before its
      // acceptance is read, and the send request times out.
      final sendId = _timeOutAfterDelivery(
        f.mailbox,
        await f.runtime.gateway('gw-vector'),
        operation: 'actions',
        delivered: (request) async =>
            cancelledMessage = await _cancelSendingMedia(
              f.db,
              repository,
              request['body']['clientMessageId'] as String,
            ),
      );
      await f.runtime.tick();
      _resumeAfterTimeout(f.mailbox);
      final requested = await f.db.select(f.db.hermesMessageMedia).getSingle();
      expect(requested.cancelState, HermesMediaCancelState.requested);
      expect(requested.transferState, HermesMediaTransferState.attempting);

      // The next tick claims the cancellation first. While media_cancel waits,
      // the send acceptance and then the committed cancel status arrive.
      f.mailbox.dropOperation = 'media_cancel';
      HermesMessageMediaData? beforeCancelResult;
      var stage = 0;
      f.mailbox.afterFetchBatchBuilt = () async {
        final cancel = f.mailbox.requests
            .where((p) => p['operation'] == 'media_cancel')
            .singleOrNull;
        if (cancel == null) return;
        Map<String, dynamic> body(String operation) => protocolMap(
          f.mailbox.requests.singleWhere(
            (p) => p['operation'] == operation,
          )['body'],
        );
        final send = body('actions');
        final accepted = {
          'protocolVersion': 3,
          'type': 'message_accepted',
          'gatewayId': 'gw-vector',
          'channelId': send['channelId'],
          'conversationId': send['conversationId'],
          'messageId': send['clientMessageId'],
          'bufferId': mailboxRoot,
          'eventId': mailboxRoot,
          'sequence': 1,
        };
        switch (stage++) {
          case 0:
            await f.mailbox.reply(
              'actions_result',
              accepted,
              requestId: sendId(),
            );
          case 1:
            await f.mailbox.reply('media_result', {
              'protocolVersion': 3,
              'type': 'media_action_status',
              'gatewayId': 'gw-vector',
              'mediaActionId': cancel['body']['mediaActionId'],
              'mediaId': send['mediaId'],
              'state': 'committed',
              'uploadIntent': body('media_intent')['intent'],
              'sendIntent': send,
              'verifiedSha256': null,
              'acceptedResult': accepted,
            }, requestId: cancel['request_id'] as String);
          default:
            beforeCancelResult = await f.db
                .select(f.db.hermesMessageMedia)
                .getSingle();
            f.mailbox.afterFetchBatchBuilt = null;
        }
      };

      await f.runtime.tick();

      expect(
        beforeCancelResult?.cancelState,
        HermesMediaCancelState.rejectedCommitted,
      );
      final media = await f.db.select(f.db.hermesMessageMedia).getSingle();
      expect(media.transferState, HermesMediaTransferState.ready);
      expect(media.cancelState, HermesMediaCancelState.rejectedCommitted);
      expect(media.relayMediaId, isNotNull);
      expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
      final delivery = await repository
          .watchConversationDelivery(conversation)
          .first;
      expect(
        delivery.messages[cancelledMessage]!.status,
        HermesMessageDeliveryStatus.sent,
      );

      // The obsolete cancel status leaves no review and no further request.
      await f.runtime.tick();
      for (final operation in ['media_cancel', 'actions']) {
        expect(
          f.mailbox.requests.where((p) => p['operation'] == operation),
          hasLength(1),
        );
      }
      expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
    },
  );

  for (final code in [
    'openclaw_rpc_rejected',
    'openclaw_placement_changed',
    'idempotency_conflict',
    'invalid_shape',
    'unsupported_operation',
    'limit_exceeded',
    'local_conflict',
    'media_conflict',
  ]) {
    test(
      'deterministic $code fails only its outbox item without reopening',
      () async {
        // Text and media refusals must retain Retry across clock correction.
        var now = DateTime.utc(2026, 11, 3);
        var elapsed = Duration.zero;
        final media = code == 'media_conflict';
        final f = await runtimeTestFixture(
          now: () => now,
          outboxElapsed: () => elapsed,
          mediaVault: media ? _SendVault() : null,
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        addTearDown(() async {
          await f.runtime.close();
          await f.runtime.repository.settleIconAssignments();
          await f.db.close();
        });
        await _startManually(f.runtime);
        f.mailbox.echoActions = false;
        f.mailbox.refusalOperation = code == 'local_conflict'
            ? null
            : media
            ? 'media_intent'
            : 'actions';
        f.mailbox.refusalCode = media ? 'idempotency_conflict' : code;
        final conversation = await f.runtime.repository
            .findLatestE2eConversationId('gw-vector');
        if (media) {
          await f.db
              .into(f.db.hermesMediaAssets)
              .insert(
                HermesMediaAssetsCompanion.insert(
                  assetId: mailboxGeneration,
                  generation: 1,
                  direction: HermesMessageDirection.outbound,
                  kind: HermesMediaKind.document,
                  mimeType: 'text/plain',
                  displayName: 'Synthetic.txt',
                  plaintextSize: const Value(3),
                  plaintextSha256: Value(hex(await sha256([1, 2, 3]))),
                  localName: '$mailboxGeneration.uhm',
                  localCiphertextSize: const Value(163),
                  localCiphertextSha256: Value('ab' * 32),
                  envelopeVersion: const Value(1),
                  keyVersion: const Value(1),
                  state: HermesMediaAssetState.ready,
                  createdAt: now,
                  updatedAt: now,
                ),
              );
        }
        final first = media
            ? await f.runtime.repository.queueMedia(
                conversationId: conversation!,
                asset: const HermesMediaAssetVersion(mailboxGeneration, 1),
                caption: 'private-refusal-canary',
              )
            : await f.runtime.repository.queueText(
                conversationId: conversation!,
                text: 'private-refusal-canary',
              );
        await f.runtime.repository.queueText(
          conversationId: conversation,
          text: 'following text',
        );
        if (code == 'local_conflict') {
          final actor = await f.runtime.gateway('gw-vector');
          await actor.transport.enqueue(
            'patch_conversation',
            {
              'conversationId': mailboxRoot,
              'request': {
                'channelId': mailboxRoot,
                'clientActionId': first.clientMessageId,
                'expectedRevision': 1,
                'title': 'private-title-canary',
              },
            },
            requestId: first.clientMessageId.replaceAll('-', ''),
          );
        }
        await f.runtime.tick();
        final failed = (await f.db.select(f.db.hermesOutboxItems).get()).first;
        expect(failed.state, HermesOutboxState.failed);
        expect(failed.reasonCode, HermesOutboxReasonCode.remoteRejected);
        now = now.subtract(const Duration(seconds: 2));
        elapsed += const Duration(seconds: 1);
        f.mailbox.refusalOperation = null;
        await f.runtime.tick();
        await f.runtime.tick();
        expect(f.mailbox.sentText, 'following text');
        expect(await f.db.select(f.db.hermesOutboxItems).get(), hasLength(1));
        final projection = await f.runtime.repository
            .watchConversationDelivery(conversation)
            .first;
        expect(
          projection.messages[first.localMessageId]!.status,
          HermesMessageDeliveryStatus.notSent,
        );
        expect(projection.messages[first.localMessageId]!.canRetry, isTrue);
        now = now.add(const Duration(days: 40));
        elapsed += const Duration(seconds: 1);
        final afterForward = await f.runtime.repository
            .watchConversationDelivery(conversation)
            .first;
        expect(
          afterForward.messages[first.localMessageId]!.status,
          HermesMessageDeliveryStatus.notSent,
        );
        expect(afterForward.messages[first.localMessageId]!.canRetry, isTrue);
        expect(f.connections(), 1);
        expect(f.mailbox.closes, 0);
        expect(
          logs,
          contains(
            allOf(
              contains(
                code == 'local_conflict'
                    ? 'errorCode=hermes_request_conflict'
                    : 'connectorCode=${media ? 'idempotency_conflict' : code}',
              ),
              contains('outboxSettlement=failed'),
            ),
          ),
        );
        expect(logs.join(), isNot(contains('private-refusal-canary')));
      },
    );
  }
  for (final alreadyAccepted in [false, true]) {
    test(
      'active text acceptance preserves '
      '${alreadyAccepted ? 'echo idempotency' : 'cancellation race'}',
      () async {
        var accepted = 0;
        final f = await runtimeTestFixture(onAccepted: () => accepted++);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        try {
          await f.runtime.start(runtimeTestRoutes);
          final draft = await f.runtime.repository.createConversationWithText(
            'gw-vector',
            'private-acceptance-race-canary',
          );
          f.mailbox.echoActions = false;
          f.mailbox.beforeActionsReply = (body) async {
            final actor = await f.runtime.gateway('gw-vector');
            final state = await actor.transport.protocol.store.readSnapshot();
            final row = (state['outbox'] as List).last;
            final ack = await f.mailbox.connector.queue({
              'kind': 'delivery_ack',
              'epoch': 1,
              'sender': actor.transport.protocol.endpoint,
              'through': row['seq'],
              'envelope_id': row['id'],
              'envelope_hash': row['hash'],
            }, now: 1);
            f.mailbox.envelopes.add(protocolMap(parseCanonical(ack)));
            if (alreadyAccepted) {
              await f.runtime.repository.markOutboxItemAccepted(
                gatewayId: 'gw-vector',
                channelId: body['conversationId'] as String,
                clientMessageId: body['clientMessageId'] as String,
                relayMessageId: body['clientMessageId'] as String,
                eventId: mailboxRoot,
                sequence: 1,
              );
            } else {
              final messages = await f.db.select(f.db.messages).get();
              await f.runtime.repository.cancelMessage(messages.single.id);
            }
          };
          await f.runtime.tick();
          await Future<void>.delayed(Duration.zero);
          expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
          final projection = await f.runtime.repository
              .watchConversationDelivery(draft.value!.localConversationId)
              .first;
          expect(
            projection.messages.values.single.status,
            HermesMessageDeliveryStatus.sent,
          );
          expect(accepted, alreadyAccepted ? 1 : 0);
          expect(logs.join(), contains('outboxSettlement=settled_active'));
        } finally {
          await f.runtime.close();
          await f.runtime.repository.settleIconAssignments();
          await f.db.close();
        }
      },
    );
  }
  for (final cancelled in [false, true]) {
    test(
      'a signed refusal after restart past the safe window '
      '${cancelled ? 'stays behind a later cancellation' : 'settles the media'}',
      () async {
        var elapsed = Duration.zero;
        final vault = _SendVault();
        final f = await runtimeTestFixture(
          mediaVault: vault,
          outboxElapsed: () => elapsed,
        );
        final repository = f.runtime.repository;
        final replacement = _replaceDurableResultRuntime(
          f.db,
          f.mailbox,
          vault: vault,
        );
        addTearDown(() async {
          await f.runtime.close();
          await replacement.close();
          await repository.settleIconAssignments();
          await replacement.repository.settleIconAssignments();
          await f.db.close();
        });
        await _startManually(f.runtime);
        final conversation = (await repository.findLatestE2eConversationId(
          'gw-vector',
        ))!;
        await _queueRefusedMedia(f.db, repository, conversation);
        // The process exits before the timed-out request can park its row.
        await f.db.customStatement('''
          CREATE TEMP TRIGGER interrupt_media_settlement
          BEFORE UPDATE OF state ON hermes_outbox_items
          WHEN OLD.state = 'attempting' AND NEW.state = 'backoff'
          BEGIN SELECT RAISE(ABORT, 'synthetic_process_exit'); END
        ''');
        late final ({int attempt, int transfer}) sent;
        final requestId = _timeOutAfterDelivery(
          f.mailbox,
          await f.runtime.gateway('gw-vector'),
          operation: 'media_intent',
          delivered: (_) async => sent = await _sentFences(f.db),
        );
        await f.runtime.tick();
        expect(
          (await f.db.select(f.db.hermesOutboxItems).getSingle()).state,
          HermesOutboxState.attempting,
        );

        await f.runtime.close();
        await f.db.customStatement('DROP TRIGGER interrupt_media_settlement');
        _resumeAfterTimeout(f.mailbox);
        SecureStorageReadCache.clearAll();
        elapsed += const Duration(days: 29);
        await _startManually(replacement);
        final review = await f.db.select(f.db.hermesOutboxItems).getSingle();
        expect(review.state, HermesOutboxState.needsReview);
        expect(review.reasonCode, HermesOutboxReasonCode.retryWindowExpired);
        expect(review.attemptFence, sent.attempt + 1);
        final recovered = await f.db
            .select(f.db.hermesMessageMedia)
            .getSingle();
        expect(
          recovered.transferState,
          HermesMediaTransferState.outcomeUnknown,
        );
        expect(recovered.transferFence, sent.transfer + 1);
        if (cancelled) {
          final binding =
              await (f.db.select(f.db.hermesMessageBindings)
                    ..where((row) => row.id.equals(review.messageBindingId)))
                  .getSingle();
          await replacement.repository.cancelMessage(binding.localMessageId);
        }

        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await f.mailbox.reply('error', {
          'code': 'idempotency_conflict',
          'retry_after_ms': null,
        }, requestId: requestId());
        final refusal = f.mailbox.envelopes.last['header']['seq'] as int;
        await (await replacement.gateway('gw-vector')).poll();

        final read = await _durableResultStore().readSnapshot();
        expect(
          read['streams'][f.mailbox.connector.endpoint]['through'],
          greaterThanOrEqualTo(refusal),
          reason: 'The app read the signed refusal',
        );
        // Only a refusal that settles nothing reports an obsolete owner.
        final obsolete = _obsoleteOwnerLine('media_intent', requestId());
        expect(
          logs,
          cancelled ? contains(obsolete) : isNot(contains(obsolete)),
        );
        final media = await f.db.select(f.db.hermesMessageMedia).getSingle();
        final item = await f.db.select(f.db.hermesOutboxItems).getSingle();
        if (cancelled) {
          // The user's cancellation moved both fences: the refusal is obsolete.
          expect(media.transferState, HermesMediaTransferState.outcomeUnknown);
          expect(media.transferReasonCode, HermesMediaReasonCode.cancelled);
          expect(media.cancelState, HermesMediaCancelState.requested);
          expect(item.state, HermesOutboxState.cancelled);
        } else {
          expect(media.transferState, HermesMediaTransferState.failed);
          expect(
            media.transferReasonCode,
            HermesMediaReasonCode.remoteRejected,
          );
          expect(item.state, HermesOutboxState.failed);
          expect(item.reasonCode, HermesOutboxReasonCode.remoteRejected);
        }
        expect(
          f.mailbox.requests.where((p) => p['operation'] == 'media_intent'),
          hasLength(1),
        );
      },
    );
  }
  test('a signed refusal after restart with an inconsistent clock '
      'leaves the media send in review', () async {
    final vault = _SendVault();
    final f = await runtimeTestFixture(
      mediaVault: vault,
      outboxElapsed: () => Duration.zero,
    );
    final repository = f.runtime.repository;
    final replacement = _replaceDurableResultRuntime(
      f.db,
      f.mailbox,
      vault: vault,
    );
    addTearDown(() async {
      await f.runtime.close();
      await replacement.close();
      await repository.settleIconAssignments();
      await replacement.repository.settleIconAssignments();
      await f.db.close();
    });
    await _startManually(f.runtime);
    final conversation = (await repository.findLatestE2eConversationId(
      'gw-vector',
    ))!;
    await _queueRefusedMedia(f.db, repository, conversation);
    // The process exits before the timed-out request can park its row.
    await f.db.customStatement('''
      CREATE TEMP TRIGGER interrupt_media_settlement
      BEFORE UPDATE OF state ON hermes_outbox_items
      WHEN OLD.state = 'attempting' AND NEW.state = 'backoff'
      BEGIN SELECT RAISE(ABORT, 'synthetic_process_exit'); END
    ''');
    late final ({int attempt, int transfer}) sent;
    final requestId = _timeOutAfterDelivery(
      f.mailbox,
      await f.runtime.gateway('gw-vector'),
      operation: 'media_intent',
      delivered: (_) async => sent = await _sentFences(f.db),
    );
    await f.runtime.tick();
    expect(
      (await f.db.select(f.db.hermesOutboxItems).getSingle()).state,
      HermesOutboxState.attempting,
    );

    await f.runtime.close();
    await f.db.customStatement('DROP TRIGGER interrupt_media_settlement');
    _resumeAfterTimeout(f.mailbox);
    // Contradictory persisted timestamps retire the live elapsed witness.
    // Recovery must quarantine the attempted row for review, not expiry.
    await f.db
        .update(f.db.hermesOutboxItems)
        .write(
          HermesOutboxItemsCompanion(
            lastAttemptAt: Value(DateTime.now().add(const Duration(hours: 1))),
          ),
        );
    SecureStorageReadCache.clearAll();
    await _startManually(replacement);
    final review = await f.db.select(f.db.hermesOutboxItems).getSingle();
    expect(review.state, HermesOutboxState.needsReview);
    expect(review.reasonCode, HermesOutboxReasonCode.clockInconsistent);
    expect(review.attemptFence, sent.attempt + 1);
    // The coordinator owns this transfer as recovered, so its signed refusal
    // reaches the media store, which alone decides whether review parks it.
    final recovered = await f.db.select(f.db.hermesMessageMedia).getSingle();
    expect(recovered.transferState, HermesMediaTransferState.outcomeUnknown);
    expect(recovered.transferFence, sent.transfer + 1);
    expect(recovered.cancelState, HermesMediaCancelState.none);
    expect(recovered.remoteActionStartedAt, isNotNull);
    expect(recovered.restoreQuarantined, isFalse);
    expect(
      (await _durableResultStore()
          .readSnapshot())['durableResultOwners'][requestId()],
      isNotNull,
    );
    // The owner saved the transfer fence the request was sent at, so the
    // coordinator's recovered check (that fence + 1) hands the refusal on.
    final saved = await _durableResultStore().readSnapshot();
    final owner = saved['durableResultOwners'][requestId()];
    expect(owner['fence']['transferFence'], sent.transfer);

    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await f.mailbox.reply('error', {
      'code': 'idempotency_conflict',
      'retry_after_ms': null,
    }, requestId: requestId());
    final refusal = f.mailbox.envelopes.last['header']['seq'] as int;
    await (await replacement.gateway('gw-vector')).poll();

    final read = await _durableResultStore().readSnapshot();
    expect(
      read['streams'][f.mailbox.connector.endpoint]['through'],
      greaterThanOrEqualTo(refusal),
      reason: 'The app read the signed refusal',
    );
    // Its owner matched and retired: the refusal was consumed, not dropped as
    // a mismatch, and it is not retained for another delivery.
    expect(_durableInboxRows(read, requestId()), isEmpty);
    expect(read['durableResultOwners'][requestId()], isNull);
    expect(read['pendingRequests'][requestId()], isNull);
    // It settled nothing, and the exported log says so.
    expect(logs, contains(_obsoleteOwnerLine('media_intent', requestId())));
    final media = await f.db.select(f.db.hermesMessageMedia).getSingle();
    expect(media.transferState, HermesMediaTransferState.outcomeUnknown);
    expect(media.transferFence, sent.transfer + 1);
    final item = await f.db.select(f.db.hermesOutboxItems).getSingle();
    expect(item.state, HermesOutboxState.needsReview);
    expect(item.reasonCode, HermesOutboxReasonCode.clockInconsistent);
    expect(
      f.mailbox.requests.where((p) => p['operation'] == 'media_intent'),
      hasLength(1),
    );
  });
  for (final scenario in [
    'acceptance',
    'delivered_acceptance',
    'title_acceptance',
    'refusal',
    'permanent_refusal',
    'message',
    'conversation',
    'channel',
    'request',
    'hash',
    'review_acceptance',
    'review_hash',
    'review_message',
    'review_refusal',
    'review_permanent_refusal',
  ]) {
    final quarantined = scenario.startsWith('review_');
    final responseScenario = scenario.replaceFirst('review_', '');
    final permanent = responseScenario == 'permanent_refusal';
    final refused = responseScenario == 'refusal' || permanent;
    final noMatch =
        ![
          'acceptance',
          'delivered_acceptance',
          'title_acceptance',
        ].contains(responseScenario) &&
        !refused;
    test('restart settles orphaned $scenario '
        'before discovery without an echo', () async {
      // Runtime replacement retains the live database owner and elapsed witness.
      // Outbox tests separately reopen persisted rows without that witness.
      final now = DateTime.utc(2026, 11, 3);
      final f = await runtimeTestFixture(now: () => now);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      HermesE2eRuntime? restarted;
      Future<void>? starting;
      try {
        await _startManually(f.runtime);
        final title = responseScenario == 'title_acceptance';
        final conversation = await f.runtime.repository
            .findLatestE2eConversationId('gw-vector');
        if (title) {
          await f.runtime.repository.renameConversation(
            conversation!,
            title: 'private-orphan-canary',
          );
          await f.runtime.flushConversationMutations('gw-vector');
        } else {
          await f.runtime.repository.queueText(
            conversationId: conversation!,
            text: 'private-orphan-canary',
          );
        }
        final attempt = (await f.runtime.repository.claimEligibleOutboxAttempts(
          'gw-vector',
          maxAttempts: 1,
        )).attempts.single;
        final actor = await f.runtime.gateway('gw-vector');
        final request = await f.runtime.repository.e2eTextRequestId(
          attempt.clientMessageId,
        );
        await actor.transport.enqueue('actions', {
          'type': 'send_text',
          'channelId': attempt.rootChannelId,
          'conversationId': attempt.channelId,
          'clientMessageId': attempt.clientMessageId,
          'text': attempt.text,
        }, requestId: request);
        if (responseScenario == 'hash') {
          await actor.transport.protocol.store.transaction((state) async {
            state['pendingRequests'][request]['requestHash'] = '00' * 32;
          });
        }
        if (responseScenario == 'delivered_acceptance' || quarantined) {
          // Delivery precedes the application result, including across restart.
          f.mailbox.dropOperation = 'actions';
          await actor.transport.flush();
          final row =
              ((await actor.transport.protocol.store.readSnapshot())['outbox']
                      as List)
                  .last;
          final ack = await f.mailbox.connector.queue({
            'kind': 'delivery_ack',
            'epoch': 1,
            'sender': actor.transport.protocol.endpoint,
            'through': row['seq'],
            'envelope_id': row['id'],
            'envelope_hash': row['hash'],
          }, now: 1);
          f.mailbox.envelopes.add(protocolMap(parseCanonical(ack)));
          await actor.poll();
          expect(
            (await actor.transport.protocol.store.readSnapshot())['outbox'],
            isEmpty,
          );
          expect(
            (await actor.transport.protocol.store
                .readSnapshot())['pendingRequests'][request],
            isNotNull,
          );
        }
        await f.runtime.close();
        if (quarantined) {
          // Contradictory persisted timestamps retire the live elapsed witness.
          // Recovery must quarantine the attempted row before reading receipts.
          await f.db
              .update(f.db.hermesOutboxItems)
              .write(
                HermesOutboxItemsCompanion(
                  lastAttemptAt: Value(now.add(const Duration(hours: 1))),
                ),
              );
          await f.runtime.repository.recoverInterruptedOutbox();
          final item = await f.db.select(f.db.hermesOutboxItems).getSingle();
          expect(item.state, HermesOutboxState.needsReview);
          expect(item.reasonCode, HermesOutboxReasonCode.clockInconsistent);
          expect(
            (await f.runtime.repository.claimEligibleOutboxAttempts(
              'gw-vector',
            )).attempts,
            isEmpty,
          );
        }
        f.mailbox.dropOperation = 'actions';
        f.mailbox.holdProtocol = Completer<void>();
        f.mailbox.protocolEntered = Completer<void>();
        await f.mailbox.reply(
          refused ? 'error' : 'actions_result',
          refused
              ? {
                  'code': permanent ? 'idempotency_conflict' : 'stale_epoch',
                  'retry_after_ms': null,
                }
              : {
                  'protocolVersion': 3,
                  'type': 'message_accepted',
                  'gatewayId': 'gw-vector',
                  'channelId': responseScenario == 'channel'
                      ? mailboxGeneration
                      : attempt.rootChannelId,
                  'conversationId': responseScenario == 'conversation'
                      ? mailboxGeneration
                      : attempt.channelId,
                  'messageId': responseScenario == 'message'
                      ? mailboxGeneration
                      : attempt.clientMessageId,
                  'bufferId': mailboxRoot,
                  'eventId': mailboxRoot,
                  'sequence': 1,
                },
          requestId: responseScenario == 'request' ? 'ee' * 16 : request,
        );
        restarted = HermesE2eRuntime(
          identity: const LocalDataIdentity.guest(),
          repository: DriftHermesMessengerRepository(f.db, now: () => now),
          requireCurrent: () {},
          connect:
              ({
                required url,
                required binding,
                required endpoint,
                required sign,
                required epoch,
                required routing,
                pairId,
                now,
              }) async => f.mailbox,
        );
        starting = _startManually(restarted);
        await f.mailbox.protocolEntered!.future;
        final items = await f.db.select(f.db.hermesOutboxItems).get();
        if (noMatch || quarantined && refused) {
          expect(
            items.single.state,
            quarantined
                ? HermesOutboxState.needsReview
                : HermesOutboxState.backoff,
          );
          expect(
            items.single.reasonCode,
            quarantined
                ? HermesOutboxReasonCode.clockInconsistent
                : HermesOutboxReasonCode.interruptedAttempt,
          );
          expect(logs.join(), contains('outboxSettlement=no_match'));
        } else if (refused) {
          expect(
            items.single.state,
            permanent ? HermesOutboxState.failed : HermesOutboxState.backoff,
          );
          expect(
            items.single.reasonCode,
            permanent
                ? HermesOutboxReasonCode.remoteRejected
                : HermesOutboxReasonCode.networkUnavailable,
          );
          expect(
            logs.join(),
            contains('outboxSettlement=${permanent ? 'failed' : 'refused'}'),
          );
          expect(
            logs.join(),
            contains(
              'connectorCode=${permanent ? 'idempotency_conflict' : 'stale_epoch'}',
            ),
          );
          expect(logs.join(), contains('errorCode=hermes_connector_refused'));
        } else {
          expect(items, isEmpty);
          final projection = await restarted.repository
              .watchConversationDelivery(conversation)
              .first;
          expect(
            projection.messages[attempt.localMessageId]!.status,
            HermesMessageDeliveryStatus.sent,
          );
          expect(logs.join(), contains('outboxSettlement=settled_orphaned'));
          final binding =
              await (f.db.select(f.db.hermesMessageBindings)..where(
                    (row) => row.localMessageId.equals(attempt.localMessageId),
                  ))
                  .getSingle();
          expect(binding.clientMessageId, attempt.clientMessageId);
          expect(binding.relayMessageId, attempt.clientMessageId);
          expect(binding.eventId, mailboxRoot);
          expect(binding.sequence, 1);
          expect(await f.db.select(f.db.messages).get(), hasLength(1));
          expect(
            (await restarted.repository.claimEligibleOutboxAttempts(
              'gw-vector',
            )).attempts,
            isEmpty,
          );
        }
        if (quarantined) {
          expect(
            f.mailbox.requests.where((p) => p['operation'] == 'actions'),
            hasLength(1),
          );
        }
        expect(
          logs.join(),
          contains('operation=${refused ? 'error' : 'actions_result'}'),
        );
        expect(logs.join(), isNot(contains('private-orphan-canary')));
      } finally {
        final closing = restarted?.close();
        if (f.mailbox.holdProtocol?.isCompleted == false) {
          f.mailbox.holdProtocol!.complete();
        }
        await starting;
        await closing;
        await f.runtime.close();
        await restarted?.repository.settleIconAssignments();
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
      }
    });
  }
  for (final pendingRemoval in [false, true]) {
    test(
      'fresh protected generation readmits a stopped binding pending=$pendingRemoval',
      () async {
        final protected = _ScopeWriteFault()..removalOnly = true;
        FlutterSecureStorage.setMockInitialValues(protected);
        final f = await runtimeTestFixture(reset: false);
        addTearDown(() async {
          await f.runtime.close();
          await f.db.close();
        });
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-vector',
          record: record,
          requireCurrent: () {},
        );
        final previous = store(ProtocolRecord.state);
        final state = await previous.readSnapshot();
        state['mailbox']['routing'] = 'hosted';
        final authority = await store(ProtocolRecord.authority).readSnapshot();
        await f.runtime.start(runtimeTestRoutes);
        final before = f.connections();
        if (pendingRemoval) {
          protected.armed = true;
          f.mailbox.removed = true;
          await f.runtime.tick();
          expect(protected.failures, 1);
          f.mailbox.removed = false;
        }
        await f.runtime.stopBinding('gw-vector');
        if (!pendingRemoval) await f.runtime.start(runtimeTestRoutes);
        expect(f.runtime.ownsGateway('gw-vector'), isFalse);
        expect(f.connections(), before);
        for (final record in ProtocolRecord.values) {
          await store(record).retire();
        }
        await previous.replaceRetiredForAddCode('ab' * 32);
        await f.runtime.start(runtimeTestRoutes);
        expect(f.runtime.ownsGateway('gw-vector'), isFalse);
        // The cross-stack case verifies fresh signatures/keys. Here restore the
        // verified fixture to isolate runtime admission from enrollment mechanics.
        await store(ProtocolRecord.authority).transaction((s) async {
          s.addAll(authority);
        });
        await store(ProtocolRecord.state).transaction((s) async {
          s.addAll(state);
          s['addCode'] = {'state': 'paired', 'owner': false};
          s['addCodeContentBlocked'] = true;
        });
        await expectLater(previous.readSnapshot(), throwsFormatException);
        await expectLater(
          f.runtime.start(runtimeTestRoutes),
          throwsFormatException,
        );
        expect(f.runtime.ownsGateway('gw-vector'), isFalse);
        expect(
          logs,
          contains(
            allOf(
              contains('event=api.hermes_connect.degraded'),
              contains('stage=binding_readmission'),
              contains('errorRuntimeType=FormatException'),
              contains('errorCode=async_read_failed'),
            ),
          ),
        );
        await store(ProtocolRecord.state).transaction((s) async {
          s.remove('addCode');
          s.remove('addCodeContentBlocked');
        });
        await f.runtime.start(runtimeTestRoutes);
        expect(f.runtime.ownsGateway('gw-vector'), isTrue);
        expect(
          (await store(ProtocolRecord.state).readSnapshot())['mailboxRemoved'],
          isNot(true),
        );
        expect(f.connections(), before + 1);
        expect(
          logs,
          contains(
            allOf(contains('stage=binding_readmission'), contains('state=ok')),
          ),
        );
        if (pendingRemoval) {
          expect(
            logs,
            contains(
              allOf(
                contains('stage=mailbox_removed_commit'),
                contains('state=superseded'),
              ),
            ),
          );
          expect(
            logs,
            contains(
              allOf(
                contains('event=api.e2e_binding_removal.failed'),
                contains('stage=mailbox_removed_commit'),
                contains('errorRuntimeType=FormatException'),
              ),
            ),
          );
        }
      },
    );
  }
  test('raw mailbox deletion text does not retire the saved binding', () async {
    final f = await runtimeTestFixture();
    final runtime = HermesE2eRuntime(
      identity: const LocalDataIdentity.guest(),
      repository: f.runtime.repository,
      requireCurrent: () {},
      connect:
          ({
            required url,
            required binding,
            required endpoint,
            required sign,
            required epoch,
            required routing,
            pairId,
            now,
          }) async => throw const FormatException('mailbox_deleted'),
    );
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    try {
      await f.runtime.start(runtimeTestRoutes);
      await f.runtime.close();
      await runtime.start(runtimeTestRoutes);
      await runtime.tick();
      final rows = await f.db.select(f.db.hermesGatewayAccounts).get();
      expect(
        rows.single.availability,
        isNot(HermesGatewayAvailability.unavailable),
      );
      expect(logs.join(), contains('event=api.hermes_connect.degraded'));
      expect(logs.join(), isNot(contains('event=api.e2e_binding.blocked')));
    } finally {
      await runtime.close();
      await f.runtime.close();
      await f.runtime.repository.settleIconAssignments();
      await f.db.close();
    }
  });
  test(
    'removed mailbox becomes unavailable and never reopens across restart',
    () async {
      final f = await runtimeTestFixture();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      HermesE2eRuntime? reopened;
      try {
        await f.runtime.start(runtimeTestRoutes);
        final before = f.connections();
        f.mailbox.removed = true;
        await f.runtime.tick();
        await f.runtime.start(runtimeTestRoutes);
        await f.runtime.tick();
        expect(f.connections(), before);
        expect(f.runtime.ownsGateway('gw-vector'), isFalse);
        final rows = await f.db.select(f.db.hermesGatewayAccounts).get();
        expect(rows.single.availability, HermesGatewayAvailability.unavailable);
        expect(logs.join(), contains('errorCode=mailbox_deleted'));
        expect(logs.join(), contains('event=api.e2e_binding.blocked'));
        await f.runtime.close();
        var attempts = 0;
        reopened = HermesE2eRuntime(
          identity: const LocalDataIdentity.guest(),
          repository: f.runtime.repository,
          requireCurrent: () {},
          connect:
              ({
                required url,
                required binding,
                required endpoint,
                required sign,
                required epoch,
                required routing,
                pairId,
                now,
              }) async {
                attempts++;
                throw const FormatException('unexpected_reopen');
              },
        );
        await reopened.start(runtimeTestRoutes);
        await reopened.tick();
        expect(attempts, 0);
      } finally {
        await reopened?.close();
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
      }
    },
  );
  test(
    'a refused mailbox upgrade on tick logs upgradeStatus and relay_refused',
    () async {
      final f = await runtimeTestFixture();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      try {
        await f.runtime.start(runtimeTestRoutes);
        logs.clear();
        f.mailbox.removed = true;
        await f.runtime.tick();
        final tick = logs
            .where(
              (line) =>
                  line.contains('event=api.hermes_connect.degraded') &&
                  line.contains('stage=tick'),
            )
            .toList();
        expect(tick, hasLength(1));
        expect(tick.single, contains('upgradeStatus=http_410'));
        expect(tick.single, contains('reason=relay_refused'));
        // The socket message is 'mailbox_deleted'; it must never be copied
        // into the tick line. The later binding-blocked event logs its own
        // errorCode=mailbox_deleted on purpose, so this check stays on the
        // tick line.
        expect(tick.single, isNot(contains('mailbox_deleted')));
        final all = logs.join('\n');
        for (final secret in [
          'wss://',
          'mailbox.example',
          '/e2e/v1',
          'gw-vector',
          f.mailbox.connector.endpoint,
        ]) {
          expect(all, isNot(contains(secret)), reason: secret);
        }
      } finally {
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
      }
    },
  );
  test(
    'removed mailbox commit failure logs and retries without reconnecting',
    () async {
      final protected = _ScopeWriteFault()..removalOnly = true;
      FlutterSecureStorage.setMockInitialValues(protected);
      final f = await runtimeTestFixture(reset: false);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      try {
        await f.runtime.start(runtimeTestRoutes);
        final before = f.connections();
        protected.armed = true;
        f.mailbox.removed = true;
        await f.runtime.tick();
        expect(protected.failures, 1);
        expect(logs.join(), contains('stage=mailbox_removed_commit'));
        expect(logs.join(), contains('event=api.e2e_binding_removal.failed'));
        await f.runtime.tick();
        expect(f.connections(), before);
        final rows = await f.db.select(f.db.hermesGatewayAccounts).get();
        expect(rows.single.availability, HermesGatewayAvailability.unavailable);
      } finally {
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
      }
    },
  );
  test(
    'HTTP 410 on initial native socket open blocks the saved binding',
    () async {
      final f = await runtimeTestFixture();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final serving = server.listen((request) {
        request.response.statusCode = HttpStatus.gone;
        unawaited(request.response.close());
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      HermesE2eRuntime? removed;
      try {
        await f.runtime.start(runtimeTestRoutes);
        await f.runtime.close();
        var attempts = 0;
        removed = HermesE2eRuntime(
          identity: const LocalDataIdentity.guest(),
          repository: f.runtime.repository,
          requireCurrent: () {},
          connect:
              ({
                required url,
                required binding,
                required endpoint,
                required sign,
                required epoch,
                required routing,
                pairId,
                now,
              }) async {
                attempts++;
                final unexpected = await WebSocket.connect(
                  'ws://127.0.0.1:${server.port}/e2e/v1',
                );
                await unexpected.close();
                throw const FormatException('unexpected_upgrade');
              },
        );
        await removed.start(runtimeTestRoutes);
        await removed.tick();
        expect(attempts, 1);
        expect(removed.ownsGateway('gw-vector'), isFalse);
        final rows = await f.db.select(f.db.hermesGatewayAccounts).get();
        expect(rows.single.availability, HermesGatewayAvailability.unavailable);
        expect(logs.join(), contains('errorCode=mailbox_deleted'));
        expect(logs.join(), contains('event=api.e2e_binding.blocked'));
      } finally {
        await removed?.close();
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
        await serving.cancel();
        await server.close(force: true);
      }
    },
  );
  test(
    'route refresh close failure logs and retains cleanup for retry',
    () async {
      SharedPreferences.setMockInitialValues({});
      final f = await runtimeTestFixture();
      var routes = Map<String, dynamic>.of(runtimeTestRoutes);
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          databaseProvider.overrideWithValue(f.db),
          hermesE2eGatewaysProvider.overrideWith((_) async => routes),
          hermesE2eRepositoryProvider.overrideWithValue(f.runtime.repository),
          e2ePushRegistrationProvider.overrideWithValue(null),
          hermesE2eMailboxConnectorProvider.overrideWithValue(
            ({
              required url,
              required binding,
              required endpoint,
              required sign,
              required epoch,
              required routing,
              pairId,
              now,
            }) async => f.mailbox,
          ),
        ],
      );
      final subscription = container.listen(
        hermesE2eRuntimeProvider,
        (_, _) {},
      );
      final runtime = await container.read(hermesE2eRuntimeProvider.future);
      await runtime.gateway('gw-vector');
      addTearDown(() async {
        f.mailbox.failClose = false;
        subscription.close();
        container.dispose();
        await runtime.close();
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
      });
      final logs = <String>[];
      final refreshFailed = Completer<void>();
      AppLogger.instance.installSessionSink((line) {
        logs.add(line);
        if (line.contains('stage=route_refresh') &&
            !refreshFailed.isCompleted) {
          refreshFailed.complete();
        }
      });
      addTearDown(AppLogger.instance.clearSessionSink);
      f.mailbox.failClose = true;
      routes = {};
      container.invalidate(hermesE2eGatewaysProvider);
      await refreshFailed.future.timeout(const Duration(seconds: 5));
      expect(logs.join(), contains('api.e2e_binding_removal.failed'));
      expect(logs.join(), contains('errorCode=e2e_remove_failed'));
      expect(logs.join(), contains('stage=route_refresh'));
      expect(logs.join(), contains('errorCode=async_read_failed'));
      await expectLater(
        container.read(hermesE2eRuntimeProvider.future),
        throwsA(
          isA<HermesRuntimeNotReadyException>().having(
            (error) => error.cause,
            'original route failure',
            isA<StateError>(),
          ),
        ),
      );
      expect(container.read(hermesE2eRuntimeOwnerProvider), same(runtime));
      f.mailbox.failClose = false;
      await runtime.stopBinding('gw-vector');
      expect(f.mailbox.closes, greaterThan(0));
      expect(runtime.ownsGateway('gw-vector'), isFalse);
      container.invalidate(hermesE2eGatewaysProvider);
      expect(
        await container.read(hermesE2eRuntimeProvider.future),
        same(runtime),
      );
    },
  );

  for (final genuineFailure in [false, true]) {
    test(
      'removing binding settles in-flight protocol request failure=$genuineFailure',
      () async {
        final f = await runtimeTestFixture();
        addTearDown(() async {
          f.mailbox.heldFetchFailure = null;
          await f.runtime.close();
          await f.runtime.repository.settleIconAssignments();
          await f.db.close();
        });
        final logs = <String>[];
        final entered = Completer<void>();
        f.mailbox.dropOperation = 'protocol';
        AppLogger.instance.installSessionSink((line) {
          logs.add(line);
          if (line.contains('stage=request state=started operation=protocol')) {
            f.mailbox.holdFetch = Completer<void>();
            f.mailbox.fetchEntered = entered;
            if (genuineFailure) {
              f.mailbox.heldFetchFailure = const FormatException(
                'invalid_shape',
              );
            }
          }
        });
        addTearDown(AppLogger.instance.clearSessionSink);
        final starting = f.runtime.start(runtimeTestRoutes);
        await entered.future;
        await f.runtime.stopBinding('gw-vector');
        await starting;
        final waits = logs
            .where((line) => line.contains('stage=request_wait'))
            .toList();
        expect(waits, hasLength(1));
        if (genuineFailure) {
          expect(
            waits.single,
            contains('event=performance.bounded_operation.failed'),
          );
          expect(waits.single, contains('ERROR'));
          expect(waits.single, isNot(contains('reason=binding_retired')));
        } else {
          expect(logs.where((line) => line.contains('ERROR')), isEmpty);
          expect(
            waits.single,
            contains('event=performance.bounded_operation.cancelled'),
          );
          expect(waits.single, contains('reason=binding_retired'));
          expect(waits.single, contains('errorCode=async_operation_cancelled'));
          expect(
            logs.join(),
            isNot(contains('errorCode=provider_authentication_failed')),
          );
          expect(logs.join(), isNot(contains('errorCode=e2e_remove_failed')));
          expect(logs.join(), isNot(contains('errorCode=async_read_failed')));
        }
      },
    );
  }

  test('stop joins a late open and logs its revoked admission', () async {
    final f = await runtimeTestFixture();
    final entering = Completer<void>();
    final connecting = Completer<HermesMailboxSession>();
    final runtime = HermesE2eRuntime(
      identity: const LocalDataIdentity.guest(),
      repository: f.runtime.repository,
      requireCurrent: () {},
      connect:
          ({
            required url,
            required binding,
            required endpoint,
            required sign,
            required epoch,
            required routing,
            pairId,
            now,
          }) {
            entering.complete();
            return connecting.future;
          },
    );
    addTearDown(() async {
      await runtime.close();
      await f.runtime.close();
      await f.runtime.repository.settleIconAssignments();
      await f.db.close();
    });
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final starting = runtime.start(runtimeTestRoutes);
    await entering.future;
    final stopping = runtime.stopBinding('gw-vector');
    connecting.complete(f.mailbox);
    await stopping;
    await starting;
    expect(f.mailbox.closes, greaterThan(0));
    expect(runtime.ownsGateway('gw-vector'), isFalse);
    expect(logs.join(), contains('api.e2e_binding_removal.degraded'));
    expect(logs.join(), contains('stage=runtime_stop_open'));
    expect(logs.join(), contains('errorCode=async_operation_cancelled'));
  });

  for (final mode in ['success', 'failed', 'recovery']) {
    final deleteFails = mode == 'failed';
    final recovering = mode == 'recovery';
    test('Delete $mode updates production catalog and retained chat', () async {
      SharedPreferences.setMockInitialValues({});
      final setup = SetupFixture();
      final creating = setup.controller();
      await creating.initialize();
      creating.choose(CloudChoice.hetzner);
      await creating.validateToken('fixture-token', remember: false);
      await chooseFixtureModel(creating);
      await creating.confirmCreate(confirmed: true);
      final binding = 'gw-byoc-${creating.operationId}';
      if (recovering) await creating.cancel(confirmed: true);
      final one = await runtimeTestFixture(binding: binding);
      final two = await runtimeTestFixture(
        binding: 'gw-retained',
        reset: false,
      );
      final pins = HermesE2eGatewayStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
      );
      await pins.saveAgentProfile(binding, AgentProfile.hermesDefaults);
      await pins.saveAgentProfile('gw-retained', AgentProfile.hermesDefaults);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(one.db),
          hermesE2eGatewayStoreProvider.overrideWithValue(pins),
          hermesE2eRepositoryProvider.overrideWithValue(one.runtime.repository),
          e2ePushRegistrationProvider.overrideWithValue(null),
          hermesE2eMailboxConnectorProvider.overrideWithValue(
            ({
              required url,
              required binding,
              required endpoint,
              required sign,
              required epoch,
              required routing,
              pairId,
              now,
            }) async =>
                binding.startsWith('gw-byoc-') ? one.mailbox : two.mailbox,
          ),
          modelsProvider.overrideWithValue([]),
          hermesDiscoveredGatewaysProvider.overrideWith((_) => []),
          byocSetupBindingsProvider.overrideWithValue(
            ByocSetupBindings(
              store: setup.store,
              reachability: setup.reachability,
              bootstrap: (_, _) async => '#cloud-config',
            ),
          ),
        ],
      );
      final routes = container.listen(hermesE2eGatewaysProvider, (_, _) {});
      final profiles = container.listen(agentProfilesProvider, (_, _) {});
      final catalog = container.listen(
        availableConversationEnginesProvider,
        (_, _) {},
      );
      final runtime = await container.read(hermesE2eRuntimeProvider.future);
      addTearDown(() async {
        routes.close();
        profiles.close();
        catalog.close();
        creating.dispose();
        container.dispose();
        await runtime.close();
        await one.runtime.close();
        await two.runtime.close();
        await one.runtime.repository.settleIconAssignments();
        await one.db.close();
        await two.db.close();
      });
      final retained = await runtime.gateway('gw-retained');
      await container.read(agentProfilesProvider.future);
      expect(
        (await container.read(
          availableConversationEnginesProvider.future,
        )).length,
        2,
      );
      final row = (await one.db.select(one.db.hermesGatewayAccounts).get())
          .singleWhere((g) => g.gatewayId == binding);
      final chat = (await one.db.select(one.db.hermesChannelBindings).get())
          .singleWhere((b) => b.gatewayAccountId == row.id);
      await one.runtime.repository.settleIconAssignments();
      await one.db
          .into(one.db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: chat.conversationId,
              role: MessageRole.assistant,
              content: 'Saved history remains readable',
              status: MessageStatus.sent,
            ),
          );
      final savedChats = await one.db.select(one.db.conversations).get();
      final removed = recovering
          ? container.read(byocSetupControllerProvider)
          : setup.controller(
              removeEncryptedBinding: container
                  .read(e2eBindingRemovalProvider)
                  .removeBinding,
            );
      if (!recovering) addTearDown(removed.dispose);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await removed.initialize();
      if (!recovering) {
        await removed.validateToken('fixture-token', remember: false);
      }
      if (deleteFails) {
        setup.cloud.deleteFailure = const ByocException(ByocFailure.unknown);
      }
      if (!recovering) await removed.cancel(confirmed: true);
      await pumpEventQueue();
      final engines = await container.read(
        availableConversationEnginesProvider.future,
      );
      expect(
        engines.map((e) => (e.engine as HermesEngine).gatewayId),
        deleteFails ? contains(binding) : isNot(contains(binding)),
      );
      expect(
        (await container.read(
          hermesE2eGatewaysProvider.future,
        )).containsKey(binding),
        deleteFails,
      );
      expect(
        container.read(cachedAgentProfilesProvider).containsKey(binding),
        deleteFails,
      );
      expect(
        await container.read(hermesE2eRuntimeProvider.future),
        same(runtime),
      );
      expect(await runtime.gateway('gw-retained'), same(retained));
      expect(two.mailbox.closes, 0);
      expect(await one.db.select(one.db.conversations).get(), savedChats);
      if (!deleteFails) {
        final rows = await ConversationListProjection(one.db).watch().first;
        expect(
          rows
              .singleWhere((r) => r.localConversationId == chat.conversationId)
              .availability,
          ConversationListAvailability.unavailable,
        );
        await expectLater(
          one.runtime.repository.queueText(
            conversationId: chat.conversationId,
            text: 'must not send',
          ),
          throwsA(isA<Exception>()),
        );
        expect(logs.join(), contains('api.e2e_binding_removal.ok'));
        final production = container.read(byocSetupControllerProvider);
        await production.initialize();
        expect(production.failure, isNull);
        expect(production.stage, SetupStage.choose);
      }
    });
  }
  test(
    'per-binding stop preserves another live session and fences old work',
    () async {
      final one = await runtimeTestFixture();
      final two = await runtimeTestFixture(binding: 'gw-other', reset: false);
      final runtime = HermesE2eRuntime(
        identity: const LocalDataIdentity.guest(),
        repository: one.runtime.repository,
        requireCurrent: () {},
        connect:
            ({
              required url,
              required binding,
              required endpoint,
              required sign,
              required epoch,
              required routing,
              pairId,
              now,
            }) async => binding == 'gw-vector' ? one.mailbox : two.mailbox,
      );
      addTearDown(() async {
        await runtime.close();
        await one.runtime.close();
        await two.runtime.close();
        await one.runtime.repository.settleIconAssignments();
        await one.db.close();
        await two.db.close();
      });
      await runtime.start({
        ...runtimeTestRoutes,
        'gw-other': runtimeTestRoutes['gw-vector'],
      });
      final removed = await runtime.gateway('gw-vector');
      final retained = await runtime.gateway('gw-other');
      final held = one.mailbox.holdFetch = Completer<void>();
      one.mailbox.fetchEntered = Completer<void>();
      final pending = removed.poll();
      final failed = expectLater(
        pending,
        throwsA(isA<AsyncOperationCancelledException>()),
      );
      await one.mailbox.fetchEntered!.future;
      await runtime.stopBinding('gw-vector');
      await failed;
      expect(held.isCompleted, isTrue);
      expect(one.mailbox.closes, greaterThan(0));
      expect(two.mailbox.closes, 0);
      expect(await runtime.gateway('gw-other'), same(retained));
      await retained.poll();
      expect(() => runtime.gateway('gw-vector'), throwsFormatException);
      await runtime.stopBinding('gw-vector');
      await runtime.tick();
      expect(two.mailbox.closes, 0);
    },
  );

  test(
    'blocked recovery is visible and ticks do not reopen its gateway',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      await f.runtime.gateway('gw-vector');
      final saved = (await f.runtime.repository.loadGatewayRecovery(
        'gw-vector',
      ))!;
      await f.runtime.repository.blockRecovery(
        saved.fence,
        state: HermesRecoveryState.missingAckProof,
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      for (var i = 0; i < 3; i++) {
        await f.runtime.tick();
      }
      expect(f.connections(), 1);
      expect(
        logs.where((l) => l.contains('stage=recovery_paused')),
        hasLength(1),
      );
      expect(logs.join(), contains('event=api.hermes_event.blocked'));
      expect(logs.join(), contains('errorCode=hermes_recovery_blocked'));
      expect(logs.join(), contains('errorRuntimeType='));
      final cache = await f.runtime.repository.watchManagementTopology().first;
      expect(cache.gateways.single.recoveryBlocked, isTrue);
    },
  );

  test(
    'conflicting event is quarantined without aborting page or reopening',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      Map<String, dynamic> event(
        int seq, {
        required String message,
        required String direction,
        String kind = 'message_created',
        String content = 'private-canary',
      }) => {
        'eventId': '00000000-0000-4000-8000-${seq.toString().padLeft(12, '0')}',
        'sequence': seq,
        'createdAt': seq,
        'type': kind,
        'gatewayId': 'gw-vector',
        'channelId': mailboxRoot,
        'conversationId': mailboxRoot,
        'messageId': message,
        'direction': direction,
        'content': content,
        'metadata': {
          'version': 2,
          'contentKind': 'text',
          'textFormat': 'plain',
        },
        'conversation': mailboxDescriptor(mailboxRoot),
      };
      f.mailbox.history.addAll([
        event(1, message: mailboxRoot, direction: 'app_to_hermes'),
        event(
          2,
          message: mailboxRoot,
          direction: 'hermes_to_app',
          kind: 'message_edited',
        ),
        event(
          3,
          message: mailboxGeneration,
          direction: 'hermes_to_app',
          content: 'P',
        ),
        event(
          4,
          message: mailboxGeneration,
          direction: 'hermes_to_app',
          kind: 'message_edited',
          content: 'PON',
        ),
        event(
          5,
          message: mailboxGeneration,
          direction: 'hermes_to_app',
          kind: 'message_edited',
          content: 'PONG',
        ),
      ]);
      f.mailbox.history[1]['conversation'] = {
        ...mailboxDescriptor(mailboxRoot),
        'revision': 2,
        'title': 'private-bad-title',
      };
      await actor.request('events', {
        'query': {
          'protocolVersion': 3,
          'accept':
              'typed_text_actions,typed_text_events,history_gaps,conversation_threads',
          ...mailboxScope,
          'after': 0,
          'limit': 100,
        },
      });
      final saved = (await f.runtime.repository.loadGatewayRecovery(
        'gw-vector',
      ))!;
      expect((saved.receiveCursor, saved.pendingAckCursor), (5, 5));
      expect((await f.db.select(f.db.messages).get()).map((m) => m.content), [
        'private-canary',
        'PONG',
      ]);
      final channel = await f.db.select(f.db.hermesChannelBindings).getSingle();
      expect(
        channel.remoteRevision,
        1,
        reason: 'Refused descriptor rolls back with its event',
      );
      final snapshot = await actor.transport.protocol.store.readSnapshot();
      expect(snapshot['quarantinedEvents'], hasLength(1));
      expect(snapshot['quarantinedEvents'][0]['check'], 'author');
      expect(
        jsonEncode(snapshot['quarantinedEvents']),
        isNot(contains('private-canary')),
      );
      expect(logs.join(), contains('event=api.hermes_event.degraded'));
      expect(logs.join(), contains('errorCode=hermes_remote_event_refused'));
      expect(logs.join(), contains('check=author'));
      expect(logs.join(), contains('eventKind=edited'));
      expect(logs.join(), isNot(contains('private-canary')));
      await f.runtime.tick();
      await f.runtime.gateway('gw-vector');
      expect(f.connections(), 1);
      expect(
        (await f.runtime.repository.loadGatewayRecovery(
          'gw-vector',
        ))!.acknowledgedCursor,
        5,
      );
    },
  );

  test(
    'profile get after session open, advertisement, unsolicited update and safe logs',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      f.mailbox.profileSupported = true;
      await _startManually(f.runtime);
      final actor = await f.runtime.gateway('gw-vector');
      expect(f.mailbox.profileGets, 1);
      expect(f.mailbox.acceptedExtensions, contains('agent_profile_v1'));
      expect(f.mailbox.profileScopes, [null]);
      final pins = HermesE2eGatewayStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
      );
      expect(
        (await pins.gateways())['gw-vector']['agentProfile']['engine'],
        'openclaw',
      );
      final beforeUpdateAcks = f.mailbox.deliveryAcks;
      await f.mailbox.reply('agent_profile_v1_result', {
        ...f.mailbox.profileBody,
        'displayName': 'PRIVATE-NEW-DISPLAY',
        'state': 'approval_required',
        'approval': {'requestId': 'PRIVATE_APPROVAL_REQUEST'},
      }, unsolicited: true);
      await actor.poll();
      // Exercise the receipt immediately, independent of the ACK coalescing
      // stopwatch reaching its threshold on a loaded host.
      await actor.transport.acknowledgeDelivery(force: true);
      expect(f.mailbox.deliveryAcks, greaterThan(beforeUpdateAcks));
      expect((await pins.gateways())['gw-vector']['agentProfile']['approval'], {
        'requestId': 'PRIVATE_APPROVAL_REQUEST',
      });
      final profileLines = logs
          .where((line) => line.contains('agent_profile'))
          .join();
      expect(profileLines, contains('engine=openclaw'));
      expect(profileLines, contains('state=approval_required'));
      expect(logs.join(), isNot(contains('PRIVATE-NEW-DISPLAY')));
      expect(logs.join(), isNot(contains('PRIVATE_APPROVAL_REQUEST')));
      expect(logs.join(), isNot(contains('PRIVATE-PROFILE-LABEL')));
      f.mailbox.failNextFetch = true;
      await f.runtime.tick();
      await f.runtime.gateway('gw-vector');
      expect(f.mailbox.profileGets, 2);
      expect(f.mailbox.profileScopes, [null, null]);
    },
  );

  test(
    'start still fences a stale generation after snapshot storage fails',
    () async {
      var current = true;
      final f = await runtimeTestFixture(
        requireOwner: () {
          if (!current) throw StateError('stale_generation');
        },
      );
      addTearDown(() async {
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
      });
      await f.runtime.repository.bindChannel(
        gatewayId: 'gw-vector',
        localDeviceId: mailboxRoot,
        channelId: mailboxRoot,
        displayName: 'Agent',
      );
      await f.db.customStatement('''CREATE TRIGGER fail_snapshot
      BEFORE UPDATE OF agent_settings ON conversations
      BEGIN SELECT RAISE(ABORT, 'snapshot_test_failure'); END''');
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final entered = Completer<void>();
      final release = Completer<void>();
      final blocker = f.db.transaction(() async {
        entered.complete();
        await release.future;
      });
      await entered.future;
      final starting = f.runtime.start({
        'gw-vector': {
          ...runtimeTestRoutes['gw-vector'] as Map<String, dynamic>,
          'agentProfile': f.mailbox.profileBody,
        },
      });
      final rejected = expectLater(
        starting,
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'reason',
            'stale_generation',
          ),
        ),
      );
      current = false;
      release.complete();
      await blocker;
      await rejected;
      expect(f.connections(), 0);
      expect(
        logs.join(),
        contains('errorCode=agent_engine_snapshot_store_failed'),
      );
    },
  );

  for (final onStart in [true, false]) {
    test(
      'snapshot write failure preserves ${onStart ? 'runtime start' : 'profile save'}',
      () async {
        final f = await runtimeTestFixture();
        addTearDown(() async {
          await f.runtime.close();
          await f.runtime.repository.settleIconAssignments();
          await f.db.close();
        });
        await f.runtime.repository.bindChannel(
          gatewayId: 'gw-vector',
          localDeviceId: mailboxRoot,
          channelId: mailboxRoot,
          displayName: 'Agent',
        );
        await f.db.customStatement('''CREATE TRIGGER fail_snapshot
        BEFORE UPDATE OF agent_settings ON conversations
        BEGIN SELECT RAISE(ABORT, 'snapshot_test_failure'); END''');
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        f.mailbox.profileSupported = !onStart;
        final routes = {
          'gw-vector': {
            ...runtimeTestRoutes['gw-vector'] as Map<String, dynamic>,
            if (onStart) 'agentProfile': f.mailbox.profileBody,
          },
        };

        await f.runtime.start(routes);

        expect(f.connections(), 1);
        await f.runtime.gateway('gw-vector');
        expect(
          logs.where((line) => line.contains('reason=snapshot_store_failed')),
          onStart ? isNotEmpty : hasLength(1),
        );
        expect(
          logs.join(),
          contains('errorCode=agent_engine_snapshot_store_failed'),
        );
        expect(
          logs.join(),
          isNot(contains('errorCode=agent_profile_store_failed')),
        );
        if (!onStart) {
          final pins = HermesE2eGatewayStore(
            identity: const LocalDataIdentity.guest(),
            requireCurrent: () {},
          );
          expect(
            (await pins.gateways())['gw-vector']['agentProfile'],
            f.mailbox.profileBody,
          );
          expect(
            logs.where(
              (line) =>
                  line.contains('event=api.agent_profile.ok') &&
                  line.contains('engine=openclaw') &&
                  !line.contains('conversation_engine_snapshot'),
            ),
            hasLength(1),
          );
        }
      },
    );
  }

  test(
    'profile persistence failure is diagnosed without private profile data',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await const FlutterSecureStorage().delete(
        key: 'unboundchat.guest.e2e_gateways_v1',
      );
      f.mailbox.profileSupported = true;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await f.runtime.start(runtimeTestRoutes);
      expect(logs.join(), contains('errorCode=agent_profile_store_failed'));
      expect(logs.join(), isNot(contains('PRIVATE-PROFILE-LABEL')));
      expect(
        await HermesE2eGatewayStore(
          identity: const LocalDataIdentity.guest(),
          requireCurrent: () {},
        ).gateways(),
        isEmpty,
      );
    },
  );

  test(
    'peer upgrade rejection preserves the verified profile and logs its code',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      final pins = HermesE2eGatewayStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
      );
      final prior = AgentProfile.fromJson(f.mailbox.profileBody);
      await pins.saveAgentProfile('gw-vector', prior);
      f.mailbox.profileSupported = false;
      f.mailbox.profileErrorCode = 'agent_profile_peers_upgrade_required';
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await f.runtime.start(runtimeTestRoutes);
      expect(
        (await pins.gateways())['gw-vector']['agentProfile'],
        prior.toJson(),
      );
      expect(
        logs.join(),
        contains('errorCode=agent_profile_peers_upgrade_required'),
      );
      expect(logs.join(), isNot(contains('PRIVATE-PROFILE-LABEL')));
    },
  );

  test(
    'unsupported profile keeps Hermes defaults and logs unsupported once',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      f.mailbox.profileSupported = false;
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      final pins = HermesE2eGatewayStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
      );
      expect(
        (await pins.gateways())['gw-vector']['agentProfile'],
        AgentProfile.hermesDefaults.toJson(),
      );
      final state = await actor.transport.protocol.store.readSnapshot();
      await f.mailbox.reply('error', {
        'code': 'unsupported_operation',
        'retry_after_ms': null,
      }, requestId: state['agentProfileRequest'] as String);
      await actor.poll();
      expect(
        logs.where(
          (line) => line.contains('errorCode=agent_profile_unsupported'),
        ),
        hasLength(1),
      );
    },
  );

  test(
    'connect failure logs stage, stable code, type and hashed gateway only',
    () {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      const binding = 'gw-byoc-1234567890abcdef1234567890abcdef';
      e2eConnectDegraded(
        'open_snapshot',
        const FormatException('PRIVATE-CONTENT'),
        binding,
      );
      final line = logs.single;
      expect(line, contains('event=api.hermes_connect.degraded'));
      expect(line, contains('stage=open_snapshot'));
      expect(line, contains('errorRuntimeType=FormatException'));
      expect(line, contains('errorCode=async_read_failed'));
      expect(line, contains('reason=invalid_protocol'));
      expect(line, contains('gateway=${LogRef.opaque(binding).token}'));
      expect(line, isNot(contains(binding)));
      expect(line, isNot(contains('PRIVATE-CONTENT')));
    },
  );
  testWidgets(
    '15 s mailbox cycles allow both opens, status and a 35 s key write',
    (tester) async {
      final f = (await tester.runAsync(runtimeTestFixture))!;
      f.mailbox.cycle = const Duration(seconds: 15);
      f.mailbox.statusDelay = const Duration(milliseconds: 3200);
      f.mailbox.writeDelay = const Duration(seconds: 35);
      final commands = <String>[];
      try {
        await _advance(tester, () async {
          await f.runtime.start(runtimeTestRoutes);
          final actor = await f.runtime.gateway('gw-vector');
          final client = HermesAgentCredentialsClient(
            request: (body, {requestId}) => actor.request(
              'agent_credentials_v1',
              body,
              requestId: requestId,
            ),
            readOpenRouterKey: () async => 'PRIVATE_KEY_CANARY',
            requireCurrent: () {},
            encryptedConnectorAvailable: () => true,
          );
          await Future.wait([
            client.status().then((_) => commands.add('status')),
            client
                .useExistingOpenRouterKey(consent: true, requestId: 'aa' * 16)
                .then((_) => commands.add('key')),
          ]);
          await f.runtime.tick();
        });
        checks.expect(commands, ['status', 'key']);
        checks.expect(f.connections(), 1);
        checks.expect(f.mailbox.peakReaders, 1);
        checks.expect(f.mailbox.closes, 0);
        checks.expect(f.mailbox.conversationReads, 1);
        checks.expect(f.mailbox.credentialCommands, [
          'status',
          'providers',
          'set_api_key',
        ]);
      } finally {
        await _advance(tester, f.runtime.close);
        await tester.runAsync(f.db.close);
      }
    },
  );

  testWidgets(
    'application deadline joins the reader and keeps the socket for the next ID',
    (tester) async {
      final f = (await tester.runAsync(runtimeTestFixture))!;
      await _advance(tester, () => f.runtime.start(runtimeTestRoutes));
      final actor = await f.runtime.gateway('gw-vector');
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      try {
        f.mailbox.dropCredentials = true;
        await _advance(tester, () async {
          await checks.expectLater(
            actor.request('agent_credentials_v1', {
              'command': 'status',
            }, requestId: 'aa' * 16),
            throwsA(isA<TimeoutException>()),
          );
          checks.expect(f.mailbox.closes, 0);
          // The late result is authenticated, but belongs only to the old ID.
          await f.mailbox.reply('agent_credentials_v1_result', {
            'command': 'status',
            'providers': <Object?>[],
            'default_provider': null,
            'default_model': null,
          }, requestId: 'aa' * 16);
          var nextDone = false;
          final next = actor
              .request('agent_credentials_v1', {
                'command': 'providers',
              }, requestId: 'bb' * 16)
              .then((result) {
                nextDone = true;
                return result;
              });
          await Future<void>.delayed(const Duration(seconds: 1));
          checks.expect(
            nextDone,
            isFalse,
            reason: 'the old ID cannot settle a newer read',
          );
          await f.mailbox.reply('agent_credentials_v1_result', {
            'command': 'providers',
            'providers': <Object?>[],
          }, requestId: 'bb' * 16);
          final result = await next;
          checks.expect(result['command'], 'providers');
          checks.expect(f.mailbox.closes, 0);
        });
        checks.expect(
          logs,
          contains(contains('event=api.hermes_connect.timed_out')),
        );
        checks.expect(
          logs,
          contains(
            allOf(
              contains('stage=request_reply'),
              contains('state=dropped'),
              contains('late=true'),
              contains('reason=inactive_request'),
            ),
          ),
        );
        checks.expect(f.mailbox.peakReaders, 1);
        f.mailbox.failNextFetch = true;
        await checks.expectLater(actor.poll(), throwsFormatException);
        checks.expect(f.mailbox.closes, greaterThan(0));
      } finally {
        AppLogger.instance.clearSessionSink();
        await _advance(tester, f.runtime.close);
        await tester.runAsync(f.db.close);
      }
    },
  );

  testWidgets(
    '180 s mutation deadline accepts only its own late receipted result',
    (tester) async {
      final f = (await tester.runAsync(runtimeTestFixture))!;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      try {
        await _advance(tester, () => f.runtime.start(runtimeTestRoutes));
        final actor = await f.runtime.gateway('gw-vector');
        final body = <String, dynamic>{
          'command': 'set_api_key',
          'provider': 'openrouter',
          'key': 'PRIVATE_KEY_CANARY',
          'makeDefault': true,
        };
        await _advance(tester, () async {
          f.mailbox.dropCredentials = true;
          final began = tester.binding.clock.now();
          await checks.expectLater(
            actor.request('agent_credentials_v1', body, requestId: 'ac' * 16),
            throwsA(isA<TimeoutException>()),
          );
          checks.expect(
            tester.binding.clock.now().difference(began),
            greaterThanOrEqualTo(const Duration(seconds: 180)),
          );
          checks.expect(f.mailbox.closes, 0);
          await f.mailbox.reply('agent_credentials_v1_result', {
            'command': 'set_api_key',
            'state': 'ok',
          }, requestId: 'ac' * 16);
          f.mailbox.dropCredentials = false;
          final result = await actor.request(
            'agent_credentials_v1',
            body,
            requestId: 'ac' * 16,
          );
          checks.expect(result, {'command': 'set_api_key', 'state': 'ok'});
        });
        checks.expect(
          logs,
          contains(
            allOf(contains('stage=request_wait'), contains('budgetMs=180000')),
          ),
        );
        checks.expect(
          logs,
          contains(
            allOf(
              contains('stage=request_reply'),
              contains('state=accepted'),
              contains('late=true'),
              contains('reason=matching_request'),
            ),
          ),
        );
        checks.expect(f.mailbox.closes, 0);
        checks.expect(f.mailbox.peakReaders, 1);
      } finally {
        AppLogger.instance.clearSessionSink();
        await _advance(tester, f.runtime.close);
        await tester.runAsync(f.db.close);
      }
    },
  );

  testWidgets('cancelled queued credentials never enter the mailbox', (
    tester,
  ) async {
    final f = (await tester.runAsync(runtimeTestFixture))!;
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    try {
      await _advance(tester, () => f.runtime.start(runtimeTestRoutes));
      final actor = await f.runtime.gateway('gw-vector');
      await _advance(tester, () async {
        f.mailbox.holdFetch = Completer<void>();
        f.mailbox.fetchEntered = Completer<void>();
        final reading = actor.poll();
        await f.mailbox.fetchEntered!.future;
        var current = true;
        final queued = runAgentCredentialsAdmission(
          () {
            if (!current) {
              throw const AgentCredentialsException(
                AgentCredentialsFailure.cancelled,
              );
            }
          },
          () => actor.request('agent_credentials_v1', {
            'command': 'set_api_key',
            'provider': 'openrouter',
            'key': 'PRIVATE_KEY_CANARY',
            'makeDefault': true,
          }, requestId: 'ef' * 16),
        );
        final refused = checks.expectLater(
          queued,
          throwsA(
            isA<AgentCredentialsException>().having(
              (error) => error.failure,
              'reason',
              AgentCredentialsFailure.cancelled,
            ),
          ),
        );
        current = false;
        f.mailbox.holdFetch!.complete();
        await reading;
        await refused;
      });
      checks.expect(f.mailbox.credentialCommands, isEmpty);
      checks.expect(f.mailbox.closes, 0);
      checks.expect(f.mailbox.peakReaders, 1);
      checks.expect(
        logs,
        contains(
          allOf(
            contains('stage=gateway_serial'),
            contains('errorRuntimeType=ApplicationError'),
            contains('errorCode='),
          ),
        ),
      );
      checks.expect(logs.join(), isNot(contains('PRIVATE_KEY_CANARY')));
    } finally {
      AppLogger.instance.clearSessionSink();
      await _advance(tester, f.runtime.close);
      await tester.runAsync(f.db.close);
    }
  });

  test(
    'runtime refusal logs keep connector code and original request context',
    () async {
      final f = await runtimeTestFixture();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      f.mailbox.refusalOperation = 'actions';
      await f.runtime.repository.createConversationWithText(
        'gw-vector',
        'private-refusal-canary',
      );
      await f.runtime.tick();
      final line = logs.lastWhere((line) => line.contains('stage=tick '));
      expect(line, contains('connectorCode=stale_epoch'));
      expect(line, contains('operation=actions'));
      expect(line, contains('requestId='));
      expect(line, contains('errorCode=hermes_connector_refused'));
      final items = await f.db.select(f.db.hermesOutboxItems).get();
      expect(items.single.state, HermesOutboxState.backoff);
      expect(
        items.single.reasonCode,
        HermesOutboxReasonCode.networkUnavailable,
      );
      expect(logs.join(), contains('outboxSettlement=refused'));
      expect(f.mailbox.closes, greaterThan(0));
      expect(logs.join(), isNot(contains('private-refusal-canary')));
    },
  );

  testWidgets('runtime-owned request deadline keeps its healthy actor', (
    tester,
  ) async {
    final f = (await tester.runAsync(runtimeTestFixture))!;
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    try {
      await _advance(tester, () => f.runtime.start(runtimeTestRoutes));
      final actor = await f.runtime.gateway('gw-vector');
      f.mailbox.dropOperation = 'actions';
      await _advance(tester, () async {
        await f.runtime.repository.createConversationWithText(
          'gw-vector',
          'private-runtime-canary',
        );
        while (!logs.any(
          (line) =>
              line.contains('stage=tick') &&
              line.contains('api.hermes_connect.timed_out'),
        )) {
          await f.runtime.tick();
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
      });
      checks.expect(f.mailbox.closes, 0);
      checks.expect(f.connections(), 1);
      checks.expect(await f.runtime.gateway('gw-vector'), same(actor));
      checks.expect(logs, contains(contains('state=healthy_after_deadline')));
    } finally {
      AppLogger.instance.clearSessionSink();
      await _advance(tester, f.runtime.close);
      await tester.runAsync(f.db.close);
    }
  });

  for (final typed in [false, true]) {
    test('revoked ownership closes the socket for typed=$typed', () async {
      var current = true;
      final f = await runtimeTestFixture(
        requireOwner: () {
          if (!current) {
            if (typed) {
              throw const AgentCredentialsException(
                AgentCredentialsFailure.forbidden,
              );
            }
            throw StateError('owner_retired');
          }
        },
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      try {
        await f.runtime.start(runtimeTestRoutes);
        final actor = await f.runtime.gateway('gw-vector');
        current = false;
        await expectLater(
          actor.poll(),
          throwsA(typed ? isA<AgentCredentialsException>() : isA<StateError>()),
        );
        expect(f.mailbox.closes, greaterThan(0));
        expect(
          logs,
          contains(
            allOf(
              contains('stage=gateway_owner'),
              contains('reason=ownership_revoked'),
              contains('errorRuntimeType='),
              contains('errorCode='),
            ),
          ),
        );
      } finally {
        AppLogger.instance.clearSessionSink();
        await f.runtime.close();
        await f.db.close();
      }
    });
  }

  test(
    'refused snapshot descriptor drains once and never reopens the actor',
    () async {
      final f = await runtimeTestFixture();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      // Wire-valid, but forbidden to replace this saved legacy route.
      final bad = mailboxDescriptor(mailboxRoot)
        ..['threadId'] = mailboxRoot
        ..['legacyChannelId'] = null
        ..['origin'] = 'user'
        ..['revision'] = 2
        ..['title'] = 'private-canary';
      const tail = '33333333-3333-4333-8333-333333333333';
      await f.mailbox.reply('conversations_result', {
        'protocolVersion': 3,
        'deviceGeneration': mailboxGeneration,
        'capabilityRevision': 1,
        'topologyRevision': 1,
        'conversations': [bad, mailboxDescriptor(tail)],
        'nextAfter': null,
      });
      await f.runtime.tick();
      await f.runtime.tick();
      expect(f.connections(), 1);
      expect(f.mailbox.closes, 0);
      expect(
        logs.where(
          (l) => l.contains('errorCode=hermes_conversation_descriptor_refused'),
        ),
        hasLength(1),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=api.hermes_conversation.degraded'),
            contains('check=legacy_id'),
            contains('errorRuntimeType='),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('private-canary')));
      final bindings = await f.db.select(f.db.hermesChannelBindings).get();
      expect(bindings.any((b) => b.channelId == mailboxRoot), isTrue);
      expect(bindings.any((b) => b.channelId == tail), isTrue);
      expect(
        bindings.singleWhere((b) => b.channelId == mailboxRoot).legacyChannelId,
        mailboxRoot,
      );
    },
  );

  for (final relayCode in [
    'unknown_operation',
    'invalid_envelope',
    'PRIVATE-WIRE-CANARY',
  ]) {
    test(
      'mailbox rejection records only a safe relay code: $relayCode',
      () async {
        final f = await runtimeTestFixture();
        await f.runtime.start(runtimeTestRoutes);
        final actor = await f.runtime.gateway('gw-vector');
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        try {
          f.mailbox.frames.insert(0, {'type': 'error', 'code': relayCode});
          await checks.expectLater(
            actor.poll(),
            throwsA(
              isA<FormatException>().having(
                (e) => e.message,
                'code',
                'mailbox_unavailable',
              ),
            ),
          );
          final event = logs.singleWhere(
            (line) => line.contains('stage=mailbox_reply'),
          );
          checks.expect(event, contains('reason=mailbox_unavailable'));
          checks.expect(event, contains('errorCode=async_read_failed'));
          checks.expect(event, contains('errorRuntimeType=FormatException'));
          checks.expect(
            event,
            contains(
              'relayCode=${relayCode == 'PRIVATE-WIRE-CANARY' ? 'unclassified' : relayCode}',
            ),
          );
          checks.expect(logs.join(), isNot(contains('PRIVATE-WIRE-CANARY')));
        } finally {
          AppLogger.instance.clearSessionSink();
          await f.runtime.close();
          await f.db.close();
        }
      },
    );
  }

  test('raw frame deadline closes the actor and records its error', () async {
    final f = await runtimeTestFixture();
    await f.runtime.start(runtimeTestRoutes);
    final actor = await f.runtime.gateway('gw-vector');
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    try {
      f.mailbox.rawTimeout = true;
      await checks.expectLater(
        actor.request('agent_credentials_v1', {'command': 'status'}),
        throwsA(isA<TimeoutException>()),
      );
      checks.expect(f.mailbox.closes, greaterThan(0));
      checks.expect(
        logs,
        contains(
          allOf(
            contains('api.hermes_connect.timed_out'),
            contains('errorRuntimeType=TimeoutException'),
          ),
        ),
      );
    } finally {
      AppLogger.instance.clearSessionSink();
      await f.runtime.close();
      await f.db.close();
    }
  });

  for (final (delayedScope, realSnapshot, failScopeSave, fault) in [
    (false, false, false, null),
    (true, false, false, null),
    (false, true, false, null),
    (false, false, true, null),
    (false, false, false, 'pin'),
    (false, false, false, 'keys'),
    (false, false, false, 'auth'),
  ]) {
    test(
      'post-boot snapshot delayed=$delayedScope real=$realSnapshot failScopeSave=$failScopeSave fault=$fault: Guest send crosses the mailbox and saves reply in the same conversation',
      () async {
        final protected = _ScopeWriteFault()..armed = failScopeSave;
        FlutterSecureStorage.setMockInitialValues(protected);
        final fixture = protocolMap(
          jsonDecode(
            File('test/fixtures/protocol/e2e-v1.json').readAsStringSync(),
          ),
        );
        final list = protocolMap(fixture['list']);
        const identity = LocalDataIdentity.guest();
        SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
          identity: identity,
          binding: 'gw-vector',
          record: record,
          requireCurrent: () {},
        );
        final device = list['body']['devices'][0];
        await store(ProtocolRecord.authority).transaction((s) async {
          s.addAll({
            'signing': base64Encode(
              unhex(fixture['keys']['devices'][0]['sign_seed']),
            ),
            'encryption': base64Encode(
              unhex(fixture['keys']['devices'][0]['enc_seed']),
            ),
            'endpoint': device['id'],
            'keyId': device['key_id'],
            'admin': device['admin'],
          });
        });
        await store(ProtocolRecord.state).transaction(
          (s) => pinDeviceList(s, list, list['body']['owner_key'] as String),
        );
        final signing = await Ed25519().newKeyPairFromSeed(
          unhex(fixture['keys']['connector_sign_seed']),
        );
        final connector = ProtocolClient(
          store: SecureProtocolStore(
            identity: LocalDataIdentity.authenticated('fake'),
            binding: 'gw-vector',
            requireCurrent: () {},
          ),
          endpoint: list['body']['connector']['id'] as String,
          recipientKey: await HpkeRecipient.fromSeed(
            unhex(fixture['keys']['connector_enc_seed']),
          ),
          sign: (b) => Ed25519().sign(b, keyPair: signing),
          validatePayload: (_, _) {},
        );
        await connector.installList(list, list['body']['owner_key'] as String);
        final mailbox = RuntimeTestMailbox(connector);
        await mailbox.reply('membership_result', {'list': list});
        await mailbox.reply('device_scope', {
          'endpoint': device['id'],
          'scope': mailboxScope,
        });
        await mailbox.reply('conversations_result', {
          'protocolVersion': 3,
          'deviceGeneration': mailboxGeneration,
          'capabilityRevision': 1,
          'topologyRevision': 1,
          'conversations': [mailboxDescriptor(mailboxRoot)],
          'nextAfter': null,
        });
        await mailbox.reply('events_result', {
          'protocolVersion': 3,
          'deviceGeneration': mailboxGeneration,
          'kind': 'empty',
          'events': <Object?>[],
          'nextCursor': 0,
        });
        if (realSnapshot) {
          final directory = await Directory.systemTemp.createTemp('snapshot-');
          addTearDown(() => directory.delete(recursive: true));
          final child = await Process.start('bun', [
            'connector/test/startup-snapshot-bridge.ts',
          ]);
          child.stdin.writeln(
            jsonEncode({'fixture': fixture, 'directory': directory.path}),
          );
          await child.stdin.close();
          final output = await utf8.decoder.bind(child.stdout).join();
          final errors = await utf8.decoder.bind(child.stderr).join();
          expect(await child.exitCode, 0, reason: errors);
          final real = (jsonDecode(output) as List).map(protocolMap).toList();
          mailbox.envelopes
            ..clear()
            ..addAll(real);
          // Continue the same connector stream after the real startup snapshot.
          await connector.store.transaction((s) async {
            s['outbox'] = <Object?>[];
            s['sendThrough'] = real.last['header']['seq'];
          });
        }
        mailbox.emptyFetches = delayedScope ? 1 : 0;
        if (fault == 'pin') {
          await store(ProtocolRecord.state).transaction((s) async {
            s.remove('list');
          });
        } else if (fault == 'keys') {
          await store(ProtocolRecord.authority).transaction((s) async {
            s['keyId'] = '00' * 16;
          });
        }
        final db = AppDatabase.forTesting(
          NativeDatabase.memory(),
          localDataIdentity: identity,
        );
        final repository = DriftHermesMessengerRepository(db);
        final transient = HermesTransientStatusStore();
        addTearDown(transient.dispose);
        var connections = 0;
        final runtime = HermesE2eRuntime(
          identity: identity,
          repository: repository,
          transientStatus: transient,
          requireCurrent: () {},
          connectDesktop:
              ({
                required url,
                required binding,
                required endpoint,
                required sign,
                required epoch,
                required routing,
                pairId,
                now,
              }) async => DesktopRuntimeMailbox(fixture),
          connect:
              ({
                required url,
                required binding,
                required endpoint,
                required sign,
                required epoch,
                required routing,
                pairId,
                now,
              }) async {
                connections++;
                if (fault == 'auth') protocolFail('unauthenticated');
                return mailbox;
              },
        );
        addTearDown(() async {
          await runtime.close();
          await db.close();
        });
        final openLogs = <String>[];
        AppLogger.instance.installSessionSink(openLogs.add);
        try {
          await runtime.start({
            'gw-vector': {
              'mode': 'e2e_v1',
              'url': 'wss://mailbox.example/e2e/v1',
              'routing': 'embedded',
            },
          });
          if (fault != null) {
            final stage = switch (fault) {
              'pin' => 'open_pin',
              'keys' => 'open_keys',
              _ => 'open_mailbox_auth',
            };
            final reason = switch (fault) {
              'pin' => 'invalid_shape',
              'keys' => 'invalid_key',
              _ => 'unauthenticated',
            };
            // These durable faults, unlike an early empty batch, repeat on
            // every open. Two ticks already demonstrate the old log's pattern.
            await runtime.tick();
            expect(
              openLogs.where(
                (l) =>
                    l.contains('stage=$stage') &&
                    l.contains('reason=$reason') &&
                    l.contains('errorRuntimeType=FormatException'),
              ),
              hasLength(2),
            );
            expect(
              openLogs.where(
                (l) =>
                    l.contains('state=ok') &&
                    l.contains('operation=e2e_runtime_open'),
              ),
              isEmpty,
            );
            return;
          }
          if (failScopeSave) {
            // Receive committed the cursor and inbox, but the scope write failed.
            expect(protected.failures, 1);
            final saved = await store(ProtocolRecord.state).readSnapshot();
            expect(saved['appScope'], isNull);
            expect(saved['membershipConfirmed'], saved['listHash']);
            final sender = list['body']['connector']['id'] as String;
            expect(saved['streams'][sender]['through'], 2);
            expect(
              (saved['inbox'] as List).map(
                (row) => row['payload']['operation'],
              ),
              // Bootstrap now drains each single-envelope batch. Membership
              // is already durably applied before the following scope fails.
              ['device_scope'],
            );
            expect(
              openLogs,
              contains(
                allOf(
                  contains('stage=open_snapshot'),
                  contains('reason=invalid_shape'),
                  contains('errorRuntimeType=FormatException'),
                ),
              ),
            );
            expect(
              openLogs.where(
                (l) =>
                    l.contains('state=ok') &&
                    l.contains('operation=e2e_runtime_open'),
              ),
              isEmpty,
            );
            // No new scope is published. The next tick must replay the inbox.
            await runtime.tick();
            expect(mailbox.fetchAfters, contains(2));
            expect(
              (await store(ProtocolRecord.state).readSnapshot())['appScope'],
              mailboxScope,
            );
          }
        } finally {
          AppLogger.instance.clearSessionSink();
        }
        expect(
          openLogs,
          contains(
            allOf(
              contains('operation=e2e_runtime_open'),
              contains('state=started'),
            ),
          ),
        );
        expect(
          openLogs,
          contains(
            allOf(
              contains('operation=e2e_runtime_open'),
              contains('state=ok'),
              contains('durationMs='),
            ),
          ),
        );
        await runtime.gateway('gw-vector');
        expect(
          connections,
          failScopeSave ? 2 : 1,
          reason:
              'boot startup must wait for the scope without discarding its socket',
        );
        if (realSnapshot) return;
        final credentials = HermesAgentCredentialsClient(
          requireCurrent: () {},
          encryptedConnectorAvailable: () => runtime.ownsGateway('gw-vector'),
          readOpenRouterKey: () async => 'PRIVATE-KEY-CANARY',
          request: (body, {requestId}) async => (await runtime.gateway(
            'gw-vector',
          )).request('agent_credentials_v1', body, requestId: requestId),
        );
        expect((await credentials.status()).providers, isEmpty);
        await credentials.useExistingOpenRouterKey(
          consent: true,
          requestId: 'ad' * 16,
        );
        expect(mailbox.credentialCommands, [
          'status',
          'providers',
          'set_api_key',
        ]);
        Future<bool> authenticate() async => true;
        final desktop = await runtime.desktopPort(
          'gw-vector',
          authenticate: authenticate,
        );
        expect(await runtime.desktopHelp('gw-vector'), isNull);
        expect(identical(desktop.authenticate, authenticate), isTrue);
        expect(await runtime.desktopPort('gw-vector'), same(desktop));
        expect(mailbox.conversationReads, 1);
        final draft = (await repository.createConversationWithText(
          'gw-vector',
          'private-runtime-canary',
        )).value!;
        await runtime.tick();
        expect(mailbox.sentText, 'private-runtime-canary');
        final messages =
            await (db.select(db.messages)..where(
                  (m) => m.conversationId.equals(draft.localConversationId),
                ))
                .get();
        expect(
          messages.map((m) => m.content),
          containsAll(['private-runtime-canary', 'private reply']),
        );
        final reply = messages.singleWhere((m) => m.content == 'private reply');
        expect(reply.conversationId, draft.localConversationId);
        expect(
          (await repository.loadGatewayRecovery('gw-vector'))!.receiveCursor,
          2,
        );
        final changes = <HermesTransientStatusEvent>[];
        final subscription = transient.events.listen(changes.add);
        addTearDown(subscription.cancel);
        Future<void> working() async {
          await mailbox.reply('live', {
            'type': 'live',
            'event': {
              'version': 2,
              'type': 'transient_status',
              'channelId': mailboxRoot,
              'conversationId': draft.address.remoteConversationId,
              'turnId': 'successor-B',
              'status': 'working',
              'expiresAt': 1,
            },
          });
          await runtime.tick();
        }

        await working();
        final interrupted = <String, dynamic>{
          'eventId': '33333333-3333-4333-8333-333333333333',
          'sequence': 3,
          'createdAt': 3,
          'type': 'message_edited',
          'gatewayId': 'gw-vector',
          'channelId': mailboxRoot,
          'conversationId': draft.address.remoteConversationId,
          'messageId': mailboxGeneration,
          'direction': 'hermes_to_app',
          'content': 'private reply',
          'metadata': {
            'version': 1,
            'contentKind': 'text',
            'textFormat': 'plain',
            'interrupted': true,
          },
          'conversation': mailboxDescriptor(draft.address.remoteConversationId),
        };
        final interruptionLogs = <String>[];
        AppLogger.instance.installSessionSink(interruptionLogs.add);
        try {
          await mailbox.reply('event', interrupted);
          await runtime.tick();
          expect(
            interruptionLogs,
            contains(
              allOf(
                contains('api.hermes_event.degraded'),
                contains('stage=turn_interrupted'),
                contains('errorRuntimeType=ApplicationError'),
                contains('errorCode=hermes_turn_interrupted'),
              ),
            ),
          );
          expect(interruptionLogs.join(), isNot(contains('private reply')));
        } finally {
          AppLogger.instance.clearSessionSink();
        }
        expect(
          changes.last,
          isA<HermesTransientStatusActive>(),
          reason: 'First delayed marker for A must preserve newer B working',
        );
        expect(
          (await db.select(db.messages).get())
              .singleWhere((m) => m.id == reply.id)
              .status,
          MessageStatus.interrupted,
        );
        await working();
        await mailbox.reply('event', interrupted);
        await runtime.tick();
        expect(
          changes.last,
          isA<HermesTransientStatusActive>(),
          reason: 'Old final-event replay must not stop a newer run',
        );
        final missing = <String, dynamic>{
          ...interrupted,
          'eventId': '44444444-4444-4444-8444-444444444444',
          'messageId': '44444444-4444-4444-8444-444444444444',
          'sequence': 4,
          'type': 'message_created',
          'direction': 'app_to_hermes',
          'content': 'sent through another feed',
          'metadata': {
            'version': 1,
            'contentKind': 'text',
            'textFormat': 'plain',
          },
        };
        mailbox.history.add(missing);
        await mailbox.reply('event', {
          ...missing,
          'eventId': '55555555-5555-4555-8555-555555555555',
          'messageId': '55555555-5555-4555-8555-555555555555',
          'sequence': 5,
          'direction': 'hermes_to_app',
          'content': 'reply after gap',
        });
        await runtime.tick();
        expect(mailbox.requestedAfter, 3);
        expect(
          (await repository.loadGatewayRecovery('gw-vector'))!.receiveCursor,
          5,
        );
        expect(
          (await db.select(db.messages).get())
              .singleWhere((m) => m.content == 'reply after gap')
              .conversationId,
          draft.localConversationId,
        );
        expect(
          (await store(ProtocolRecord.state).readSnapshot())['deferredEvents'],
          isEmpty,
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        try {
          mailbox.failNextFetch = true;
          await runtime.tick();
          expect(
            logs,
            contains(
              allOf(
                contains('api.hermes_connect.degraded'),
                contains('stage=tick'),
                contains('errorRuntimeType=FormatException'),
                contains('errorCode=async_read_failed'),
                contains('gateway='),
              ),
            ),
          );
          expect(logs.join(), isNot(contains('PRIVATE-WIRE-CANARY')));
        } finally {
          AppLogger.instance.clearSessionSink();
        }
        await runtime.gateway('gw-vector');
        mailbox.holdFetch = Completer<void>();
        mailbox.fetchEntered = Completer<void>();
        final polling = runtime.tick();
        await mailbox.fetchEntered!.future;
        await runtime.close();
        await polling;
        await runtime.close();
        await expectLater(runtime.start({}), throwsFormatException);
      },
    );
  }
  test('cancel receipts never stage keys or block the next add plan', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final fixture = protocolMap(
      jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
    );
    final list = protocolMap(fixture['list']);
    const identity = LocalDataIdentity.guest();
    SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
      identity: identity,
      binding: 'gw-vector',
      record: record,
      requireCurrent: () {},
    );
    final device = list['body']['devices'][0];
    await store(ProtocolRecord.authority).transaction((s) async {
      s.addAll({
        'signing': base64Encode(
          unhex(fixture['keys']['devices'][0]['sign_seed']),
        ),
        'encryption': base64Encode(
          unhex(fixture['keys']['devices'][0]['enc_seed']),
        ),
        'endpoint': device['id'],
        'keyId': device['key_id'],
        'admin': device['admin'],
      });
    });
    await store(ProtocolRecord.state).transaction(
      (s) => pinDeviceList(s, list, list['body']['owner_key'] as String),
    );
    final signing = await Ed25519().newKeyPairFromSeed(
      unhex(fixture['keys']['connector_sign_seed']),
    );
    final connector = ProtocolClient(
      store: SecureProtocolStore(
        identity: LocalDataIdentity.authenticated('fake'),
        binding: 'gw-vector',
        requireCurrent: () {},
      ),
      endpoint: list['body']['connector']['id'] as String,
      recipientKey: await HpkeRecipient.fromSeed(
        unhex(fixture['keys']['connector_enc_seed']),
      ),
      sign: (b) => Ed25519().sign(b, keyPair: signing),
      validatePayload: (_, _) {},
    );
    await connector.installList(list, list['body']['owner_key'] as String);
    final mailbox = RuntimeTestMailbox(connector);
    await mailbox.reply('device_scope', {
      'endpoint': device['id'],
      'scope': mailboxScope,
    });
    await mailbox.reply('conversations_result', {
      'protocolVersion': 3,
      'deviceGeneration': mailboxGeneration,
      'capabilityRevision': 1,
      'topologyRevision': 1,
      'conversations': [mailboxDescriptor(mailboxRoot)],
      'nextAfter': null,
    });
    final db = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: identity,
    );
    final repository = DriftHermesMessengerRepository(db);
    final transient = HermesTransientStatusStore();
    addTearDown(transient.dispose);
    final runtime = HermesE2eRuntime(
      identity: identity,
      repository: repository,
      transientStatus: transient,
      requireCurrent: () {},
      connect:
          ({
            required url,
            required binding,
            required endpoint,
            required sign,
            required epoch,
            required routing,
            pairId,
            now,
          }) async => mailbox,
    );
    addTearDown(() async {
      await runtime.close();
      await db.close();
    });
    await runtime.start({
      'gw-vector': {
        'mode': 'e2e_v1',
        'url': 'wss://mailbox.example/e2e/v1',
        'routing': 'embedded',
      },
    });
    await runtime.gateway('gw-vector');
    final states = <String>[];
    AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
      if (data?['operation'] == 'trusted_add') {
        states.add(data!['state'] as String);
      }
    });
    addTearDown(AppLogger.instance.clearBreadcrumbSink);
    final stateStore = store(ProtocolRecord.state);
    final authority = store(ProtocolRecord.authority);
    final before = canonicalString(await authority.readSnapshot());
    final head = (await stateStore.readSnapshot())['listHash'];
    final cancelId = 'ab' * 16;
    final receipt = <String, dynamic>{
      'plan_id': cancelId,
      'clientActionId': cancelId,
      'next_epoch': (list['body']['epoch'] as int) + 1,
      'previous': head,
      'remove': <Object?>[],
      'added': null,
      'proposals': <Object?>[],
      'candidate_hash': null,
    };
    await stateStore.transaction((s) async {
      s['deviceAdd'] = {'actionId': cancelId, 'state': 'cancel_pending'};
    });
    final actor = await runtime.gateway('gw-vector');
    await mailbox.reply('membership_plan', receipt);
    await actor.poll();
    expect(canonicalString(await authority.readSnapshot()) == before, isTrue);
    expect((await stateStore.readSnapshot())['normalProposal'], isNull);
    expect(mailbox.keyProposals, isEmpty);
    expect(states, ['cancel_receipt_observed']);

    // A later copy must still be harmless after the display has been closed.
    await stateStore.transaction((s) async {
      s.remove('deviceAdd');
      s['offeredPairs'] = [
        {'actionId': cancelId, 'state': 'cancelled'},
      ];
    });
    await mailbox.reply('membership_plan', receipt);
    await actor.poll();
    expect(canonicalString(await authority.readSnapshot()) == before, isTrue);
    expect((await stateStore.readSnapshot())['normalProposal'], isNull);
    expect(mailbox.keyProposals, isEmpty);
    expect(states, ['cancel_receipt_observed', 'cancel_receipt_observed']);

    final nextId = 'cd' * 16;
    await mailbox.reply('membership_plan', {
      ...receipt,
      'plan_id': nextId,
      'clientActionId': 'ef' * 16,
      'added': {...protocolMap(device), 'id': '12' * 16},
    });
    await actor.poll();
    final staged = (await authority.readSnapshot())['staged'];
    expect(staged['proposal']['body']['plan_id'], nextId);
    expect((await stateStore.readSnapshot())['normalProposal'], nextId);
    await actor.poll();
    expect(mailbox.keyProposals.single['plan_id'], nextId);

    // Even during the next add, an old cancel reply cannot replace its keys.
    final nextKeys = canonicalString(staged);
    await mailbox.reply('membership_plan', receipt);
    await actor.poll();
    expect(
      canonicalString((await authority.readSnapshot())['staged']) == nextKeys,
      isTrue,
    );
    expect((await stateStore.readSnapshot())['normalProposal'], nextId);
    expect(mailbox.keyProposals, hasLength(1));
    expect(states, List.filled(3, 'cancel_receipt_observed'));
  });
  test(
    'empty history creation is receipted and its valid edit applies once',
    () async {
      final f = await _openEmptyTextHistory();
      final refused = {...mailboxTextEvent(2), 'content': ''};
      f.mailbox.history.addAll([
        {...mailboxTextEvent(1), 'direction': 'app_to_hermes'},
        refused,
        {
          ...mailboxTextEvent(3),
          'type': 'message_edited',
          'messageId': refused['messageId'],
        },
      ]);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      await _expectHistoryApplied(f.runtime, f.actor, through: 3);
      await _expectHistoryApplied(f.runtime, f.actor, through: 3, after: 0);
      expect(f.mailbox.requestedAfter, 0);

      final messages = await (f.db.select(
        f.db.messages,
      )..orderBy([(row) => OrderingTerm.asc(row.id)])).get();
      expect(messages.map((row) => (row.role, row.content)), [
        (MessageRole.user, 'PRIVATE-MATRIX-1'),
        (MessageRole.assistant, 'PRIVATE-MATRIX-3'),
      ]);
      final bindings = await (f.db.select(
        f.db.hermesMessageBindings,
      )..orderBy([(row) => OrderingTerm.asc(row.id)])).get();
      expect(bindings.map((row) => (row.eventId, row.relayMessageId)), [
        (
          f.mailbox.history.first['eventId'],
          f.mailbox.history.first['messageId'],
        ),
        (f.mailbox.history.last['eventId'], refused['messageId']),
      ]);
      final state = await f.actor.transport.protocol.store.readSnapshot();
      expect(state['quarantinedEvents'], [
        {
          'epoch': state['list']['body']['epoch'],
          'eventId': refused['eventId'],
          'sequence': 2,
          'eventKind': 'created',
          'check': 'event_identity',
          'blocksRecovery': false,
        },
      ]);
      expect(
        logs.where(
          (line) => line.contains('errorCode=hermes_remote_event_refused'),
        ),
        [contains('event=api.hermes_event.degraded')],
      );
      expect(logs.join(), isNot(contains('PRIVATE-MATRIX')));
    },
  );

  test(
    'trailing outbound refusal and an all-empty page both advance ACK debt',
    () async {
      final f = await _openEmptyTextHistory();
      f.mailbox.history.addAll([
        mailboxTextEvent(1),
        {...mailboxTextEvent(2), 'direction': 'app_to_hermes', 'content': ''},
      ]);
      await _expectHistoryApplied(f.runtime, f.actor, through: 2);
      f.mailbox.history.addAll([
        {...mailboxTextEvent(3), 'content': ''},
        {...mailboxTextEvent(4), 'direction': 'app_to_hermes', 'content': ''},
      ]);
      await _expectHistoryApplied(f.runtime, f.actor, through: 4, after: 2);
      expect(
        (await f.db.select(f.db.messages).get()).single.content,
        'PRIVATE-MATRIX-1',
      );
      final state = await f.actor.transport.protocol.store.readSnapshot();
      expect((state['quarantinedEvents'] as List).map((r) => r['sequence']), [
        2,
        3,
        4,
      ]);
    },
  );

  test(
    'signed empty edit push defers to paging and preserves its row and typing',
    () async {
      final status = HermesTransientStatusStore();
      addTearDown(status.dispose);
      final f = await _openEmptyTextHistory(status: status);
      final created = mailboxTextEvent(1);
      f.mailbox.history.add(created);
      await _expectHistoryApplied(f.runtime, f.actor, through: 1);
      final message = await f.db.select(f.db.messages).getSingle();
      final binding = await f.db.select(f.db.hermesMessageBindings).getSingle();
      await _startHistoryTyping(f.mailbox, f.actor);
      final edit = {
        ...mailboxTextEvent(2),
        'type': 'message_edited',
        'messageId': created['messageId'],
        'content': '',
        'metadata': {...protocolMap(created['metadata']), 'interrupted': true},
      };
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      await f.mailbox.reply('event', edit);
      await f.actor.poll();
      final pending = await f.actor.transport.protocol.store.readSnapshot();
      expect(pending['deferredEvents'], {edit['eventId']: edit});
      expect(pending['quarantinedEvents'], isNull);
      final saved = (await f.runtime.repository.loadGatewayRecovery(
        'gw-vector',
      ))!;
      expect((saved.receiveCursor, saved.pendingAckCursor), (1, 1));
      expect(await f.db.select(f.db.messages).getSingle(), message);
      expect(await _historyTyping(status), HermesTransientStatusKind.typing);

      await _expectHistoryApplied(f.runtime, f.actor, through: 2, after: 1);
      final applied = await f.actor.transport.protocol.store.readSnapshot();
      expect(applied['deferredEvents'], isEmpty);
      expect(
        (applied['quarantinedEvents'] as List).single['eventKind'],
        'edited',
      );
      expect(await f.db.select(f.db.messages).getSingle(), message);
      expect(
        await f.db.select(f.db.hermesMessageBindings).getSingle(),
        binding,
      );
      expect(await _historyTyping(status), HermesTransientStatusKind.typing);
      expect(logs.join(), isNot(contains('stage=turn_interrupted')));
    },
  );

  test('empty inbound creation keeps the active typing row', () async {
    final status = HermesTransientStatusStore();
    addTearDown(status.dispose);
    final f = await _openEmptyTextHistory(status: status);
    await _startHistoryTyping(f.mailbox, f.actor);
    expect(await _historyTyping(status), HermesTransientStatusKind.typing);
    f.mailbox.history.add({...mailboxTextEvent(1), 'content': ''});

    await _expectHistoryApplied(f.runtime, f.actor, through: 1);
    expect(await f.db.select(f.db.messages).get(), isEmpty);
    expect(await f.db.select(f.db.hermesMessageBindings).get(), isEmpty);
    expect(await _historyTyping(status), HermesTransientStatusKind.typing);
  });

  test(
    'refusal receipt write failure rolls back the page and permits retry',
    () async {
      final fault = _ScopeWriteFault()..quarantineOnly = true;
      FlutterSecureStorage.setMockInitialValues(fault);
      SecureStorageReadCache.clearAll();
      final f = await _openEmptyTextHistory(reset: false);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      f.mailbox.history.addAll([
        mailboxTextEvent(1),
        {...mailboxTextEvent(2), 'content': ''},
      ]);
      fault.armed = true;

      await expectLater(mailboxCatchUp(f.actor), throwsA(isA<Exception>()));
      final failed = (await f.runtime.repository.loadGatewayRecovery(
        'gw-vector',
      ))!;
      expect(
        (
          failed.receiveCursor,
          failed.acknowledgedCursor,
          failed.pendingAckCursor,
        ),
        (0, 0, null),
      );
      expect(await f.db.select(f.db.messages).get(), isEmpty);
      expect(await f.db.select(f.db.hermesMessageBindings).get(), isEmpty);
      final state = await f.actor.transport.protocol.store.readSnapshot();
      expect(state['quarantinedEvents'], isNull);
      final failureLogs = List<String>.of(logs);
      final failures = fault.failures;
      fault.armed = false;

      await f.runtime.tick();
      final retry = await f.runtime.gateway('gw-vector');
      expect(retry, isNot(same(f.actor)));
      await _expectHistoryApplied(f.runtime, retry, through: 2);
      expect(
        (await f.db.select(f.db.messages).get()).single.content,
        'PRIVATE-MATRIX-1',
      );
      expect(failures, 1);
      expect(
        failureLogs,
        contains(
          allOf(
            contains('event=api.hermes_event.failed'),
            contains('errorCode=hermes_event_quarantine_failed'),
          ),
        ),
      );
      expect(
        failureLogs.join(),
        isNot(contains('hermes_remote_event_refused')),
      );
    },
  );

  test('empty text does not bypass strict descriptor timestamps', () async {
    final f = await _openEmptyTextHistory();
    f.mailbox.history.add({
      ...mailboxTextEvent(1),
      'content': '',
      'conversation': {
        ...mailboxDescriptor(mailboxRoot),
        'updatedAt': 8640000000000001,
      },
    });
    await _expectHistoryRefused(f.runtime, f.actor);
  });

  test('refusal does not allow an oversized history page', () async {
    final f = await _openEmptyTextHistory();
    f.mailbox.history.addAll([
      {...mailboxTextEvent(1), 'content': ''},
      for (var seq = 2; seq <= 101; seq++) mailboxTextEvent(seq),
    ]);
    await _expectHistoryRefused(f.runtime, f.actor);
  });

  test(
    'refusal ID cannot be reused by a good row at a different sequence',
    () async {
      final f = await _openEmptyTextHistory();
      final refused = {...mailboxTextEvent(1), 'content': ''};
      f.mailbox.history.addAll([
        refused,
        {...mailboxTextEvent(2), 'eventId': refused['eventId']},
      ]);
      await _expectHistoryRefused(f.runtime, f.actor);
    },
  );

  test(
    'refusal ID cannot replace a retained receipt at another sequence',
    () async {
      final f = await _openEmptyTextHistory();
      final refused = {...mailboxTextEvent(1), 'content': ''};
      final store = f.actor.transport.protocol.store;
      final retained = <String, dynamic>{
        'eventId': refused['eventId'],
        'sequence': 2,
        'eventKind': 'created',
        'check': 'event_identity',
        'blocksRecovery': false,
      };
      await store.transaction((state) async {
        retained['epoch'] = state['list']['body']['epoch'];
        state['quarantinedEvents'] = [retained];
      });
      f.mailbox.history.add(refused);
      await _expectHistoryRefused(f.runtime, f.actor, receipts: [retained]);
    },
  );

  test('a sequence hole with an empty row cannot advance recovery', () async {
    final f = await _openEmptyTextHistory();
    f.mailbox.history.add({...mailboxTextEvent(2), 'content': ''});
    await _expectHistoryRefused(f.runtime, f.actor, wireFailure: false);
  });

  test('empty-caption media still applies and clears typing', () async {
    final status = HermesTransientStatusStore();
    addTearDown(status.dispose);
    final f = await _openEmptyTextHistory(status: status);
    await _startHistoryTyping(f.mailbox, f.actor);
    expect(await _historyTyping(status), HermesTransientStatusKind.typing);
    f.mailbox.history.add(_emptyCaptionHistoryMedia(1));

    await _expectHistoryApplied(f.runtime, f.actor, through: 1);
    expect((await f.db.select(f.db.messages).get()).single.content, isEmpty);
    expect(await f.db.select(f.db.hermesMessageBindings).get(), hasLength(1));
    expect(await _historyTyping(status), isNull);
    final state = await f.actor.transport.protocol.store.readSnapshot();
    expect(state['quarantinedEvents'], isNull);
  });

  test(
    'media after a refusal cannot stage rows outside the page transaction',
    () async {
      final f = await _openEmptyTextHistory();
      f.mailbox.history.addAll([
        {...mailboxTextEvent(1), 'content': ''},
        _emptyCaptionHistoryMedia(2),
      ]);
      await _expectHistoryRefused(f.runtime, f.actor);
      expect(await f.db.select(f.db.hermesMessageMedia).get(), isEmpty);
    },
  );
  test('a second refusal page cannot evict unacknowledged receipts', () async {
    final f = await _openEmptyTextHistory();
    f.mailbox.history.addAll([
      for (var seq = 1; seq <= 65; seq++)
        {...mailboxTextEvent(seq), 'content': ''},
    ]);
    await _expectHistoryApplied(f.runtime, f.actor, through: 65);
    final store = f.actor.transport.protocol.store;
    final firstPage = (await store.readSnapshot())['quarantinedEvents'] as List;
    expect(
      firstPage.map((receipt) => receipt['sequence']),
      List.generate(65, (i) => i + 1),
    );

    f.mailbox.history.addAll([
      for (var seq = 66; seq <= 130; seq++)
        {...mailboxTextEvent(seq), 'content': ''},
    ]);
    await _expectEmptyHistoryPageRejected(f.runtime, f.actor, after: 65);
    expect(
      f.mailbox.requests.where((p) => p['operation'] == 'app_ack'),
      isEmpty,
    );
    expect((await store.readSnapshot())['quarantinedEvents'], firstPage);
    expect(await f.db.select(f.db.messages).get(), isEmpty);
    expect(await f.db.select(f.db.hermesMessageBindings).get(), isEmpty);
  });

  test(
    'an author conflict cannot replace an earlier empty-text receipt',
    () async {
      final f = await _openEmptyTextHistory();
      final outbound = {...mailboxTextEvent(1), 'direction': 'app_to_hermes'};
      final refused = {...mailboxTextEvent(2), 'content': ''};
      f.mailbox.history.addAll([outbound, refused]);
      await _expectHistoryApplied(f.runtime, f.actor, through: 2);
      final store = f.actor.transport.protocol.store;
      final firstPage =
          (await store.readSnapshot())['quarantinedEvents'] as List;
      expect(firstPage.single['eventId'], refused['eventId']);
      expect(firstPage.single['sequence'], 2);
      final message = await f.db.select(f.db.messages).getSingle();
      final binding = await f.db.select(f.db.hermesMessageBindings).getSingle();

      f.mailbox.history.addAll([
        {
          ...mailboxTextEvent(3),
          'eventId': refused['eventId'],
          'type': 'message_edited',
          'messageId': outbound['messageId'],
        },
        {...mailboxTextEvent(4), 'content': ''},
      ]);
      await _expectEmptyHistoryPageRejected(f.runtime, f.actor, after: 2);
      expect(
        f.mailbox.requests.where((p) => p['operation'] == 'app_ack'),
        isEmpty,
      );
      expect((await store.readSnapshot())['quarantinedEvents'], firstPage);
      expect(await f.db.select(f.db.messages).getSingle(), message);
      expect(
        await f.db.select(f.db.hermesMessageBindings).getSingle(),
        binding,
      );
    },
  );

  test(
    'a later invalid timestamp preserves the first empty-text wire error',
    () async {
      final f = await _openEmptyTextHistory();
      f.mailbox.history.addAll([
        {...mailboxTextEvent(1), 'content': ''},
        {...mailboxTextEvent(2), 'createdAt': 8640000000000001},
      ]);

      await _expectEmptyHistoryPageRejected(f.runtime, f.actor, after: 0);
      final state = await f.actor.transport.protocol.store.readSnapshot();
      expect(state['quarantinedEvents'], isNull);
      expect(await f.db.select(f.db.messages).get(), isEmpty);
      expect(await f.db.select(f.db.hermesMessageBindings).get(), isEmpty);
    },
  );
}

HermesE2eRuntime _replaceDurableResultRuntime(
  AppDatabase db,
  RuntimeTestMailbox mailbox, {
  HermesMediaVaultPort? vault,
}) => HermesE2eRuntime(
  identity: const LocalDataIdentity.guest(),
  repository: DriftHermesMessengerRepository(db),
  mediaVault: vault,
  requireCurrent: () {},
  connect:
      ({
        required url,
        required binding,
        required endpoint,
        required sign,
        required epoch,
        required routing,
        pairId,
        now,
      }) async => mailbox,
);

SecureProtocolStore _durableResultStore() => SecureProtocolStore(
  identity: const LocalDataIdentity.guest(),
  binding: 'gw-vector',
  record: ProtocolRecord.state,
  requireCurrent: () {},
);

Iterable<dynamic> _durableInboxRows(Map<String, dynamic> state, String id) =>
    (state['inbox'] as List).where((row) => row['payload']['request_id'] == id);

Future<String> _acknowledgePublishedResultRequest(
  RuntimeTestMailbox mailbox,
  HermesE2eGateway actor,
  String requestId,
) async {
  final protocol = actor.transport.protocol;
  final state = await protocol.store.readSnapshot();
  final seal = (state['outbox'] as List).singleWhere(
    (row) => row['requestId'] == requestId,
  );
  final ack = await mailbox.connector.queue({
    'kind': 'delivery_ack',
    'epoch': state['list']['body']['epoch'],
    'sender': protocol.endpoint,
    'through': seal['seq'],
    'envelope_id': seal['id'],
    'envelope_hash': seal['hash'],
  }, now: 1);
  mailbox.envelopes.add(protocolMap(parseCanonical(ack)));
  return seal['id'] as String;
}

enum _MutationReplyReader { activeWaiter, inactiveDrain, restart }

enum _MutationReplyCase {
  deleteTombstone,
  patchActive,
  revisionConflict,
  conversationDeleted,
  conversationNotFound,
  tombstoneThenConflict,
  conflictThenTombstone,
  topologyTombstone,
  patchTombstone,
  deleteActive;

  bool get deleting => this == deleteTombstone || this == deleteActive;
  bool get divergent =>
      this == tombstoneThenConflict || this == conflictThenTombstone;

  String? get refusal => switch (this) {
    revisionConflict ||
    tombstoneThenConflict ||
    conflictThenTombstone => 'revision_conflict',
    conversationDeleted => 'conversation_deleted',
    conversationNotFound => 'conversation_not_found',
    _ => null,
  };
}

const _mutationGateway = 'gw-vector';
const _mutationTitle = 'PRIVATE-MUTATION-TITLE';
const _mutationMessage = 'PRIVATE-MUTATION-MESSAGE';
const _mutationMedia = 'PRIVATE-MUTATION-MEDIA.txt';
const _mutationSurvivor = '33333333-3333-4333-8333-333333333333';

typedef _MutationChildren = ({int message, int binding, int mediaLink});

Future<_MutationChildren> _seedMutationChildren(
  AppDatabase db,
  DriftHermesMessengerRepository repository,
  SecureProtocolStore store,
) async {
  final now = DateTime.now();
  final saved = (await repository.loadGatewayRecovery(_mutationGateway))!;
  await repository.persistNormalRealPage(
    HermesRecoveryRealPage(
      fence: saved.fence,
      requestedAfterCursor: saved.receiveCursor,
      nextCursor: 1,
      events: [
        HermesRemoteEvent(
          kind: HermesRemoteEventKind.message,
          channelId: mailboxRoot,
          eventId: '00000000-0000-4000-8000-000000000001',
          relayMessageId: '00000000-0000-4000-8001-000000000001',
          sequence: 1,
          direction: HermesMessageDirection.inbound,
          text: _mutationMessage,
          createdAt: now,
        ),
      ],
    ),
  );
  final message = await db.select(db.hermesMessageBindings).getSingle();
  const asset = '44444444-4444-4444-8444-444444444444';
  await store.transaction((state) async {
    state['mediaWireIds'] = {asset: 'aa' * 16};
  });
  await db
      .into(db.hermesMediaAssets)
      .insert(
        HermesMediaAssetsCompanion.insert(
          assetId: asset,
          generation: 1,
          direction: HermesMessageDirection.inbound,
          kind: HermesMediaKind.document,
          mimeType: 'text/plain',
          displayName: _mutationMedia,
          plaintextSize: const Value(3),
          plaintextSha256: Value(hex(await sha256([1, 2, 3]))),
          localName: '$asset.uhm',
          localCiphertextSize: const Value(163),
          localCiphertextSha256: Value('ab' * 32),
          envelopeVersion: const Value(1),
          keyVersion: const Value(1),
          state: HermesMediaAssetState.ready,
          createdAt: now,
          updatedAt: now,
        ),
      );
  final link = await db
      .into(db.hermesMessageMedia)
      .insert(
        HermesMessageMediaCompanion.insert(
          messageBindingId: Value(message.id),
          assetId: asset,
          assetGeneration: 1,
          channelBindingId: message.channelBindingId,
          role: HermesMediaLinkRole.receipt,
          direction: HermesMessageDirection.inbound,
          relayMediaId: const Value(asset),
          receiptMessageId: Value(message.relayMessageId),
          eventId: Value(message.eventId),
          eventSequence: const Value(1),
          relayAccountGeneration: const Value(mailboxGeneration),
          relayGatewayGeneration: const Value(mailboxGeneration),
          appDeviceId: const Value(mailboxRoot),
          appDeviceGeneration: const Value(mailboxGeneration),
          capabilityRevisionAtEvent: const Value(1),
          inboundAttemptCount: const Value(0),
          responsibility: const Value(HermesMediaResponsibility.mediaRequired),
          transferState: HermesMediaTransferState.ready,
          cancelState: HermesMediaCancelState.none,
          localDisposition: const Value(HermesMediaLocalDisposition.saved),
          createdAt: now,
          updatedAt: now,
        ),
      );
  return (
    message: message.localMessageId,
    binding: message.id,
    mediaLink: link,
  );
}

Map<String, dynamic> _mutationResult({required bool deleted}) => {
  ...mailboxDescriptor(mailboxRoot),
  'revision': 2,
  'lifecycle': deleted ? 'deleted' : 'active',
  'title': deleted ? null : _mutationTitle,
  'jobId': null,
};

Map<String, dynamic> _mutationBody(HermesConversationMutationData attempt) => {
  'conversationId': mailboxRoot,
  'request': {
    'channelId': mailboxRoot,
    'clientActionId': attempt.clientActionId,
    'expectedRevision': attempt.expectedRevision,
    if (attempt.kind == 'rename') 'title': _mutationTitle,
  },
};

Future<void> _releaseConnectorReplyCorrelation(
  RuntimeTestMailbox mailbox,
  String id,
) => mailbox.connector.store.transaction((state) async {
  // Permit a new signed fixture reply under the same ID. Leave the sealed
  // wires and delivery evidence in place and never change the app's owner.
  state['pendingRequests'].remove(id);
  for (final row in state['outbox'] as List) {
    if (row['requestId'] != id) continue;
    row.remove('requestId');
    row.remove('requestHash');
  }
});

Future<void> _signMutationReplies(
  RuntimeTestMailbox mailbox,
  String id,
  _MutationReplyCase reply,
) async {
  Future<void> descriptor() => mailbox.reply(
    'conversation_result',
    _mutationResult(
      deleted:
          reply != _MutationReplyCase.patchActive &&
          reply != _MutationReplyCase.deleteActive,
    ),
    requestId: id,
  );
  Future<void> refusal() => mailbox.reply('error', {
    'code': reply.refusal,
    'retry_after_ms': null,
  }, requestId: id);
  if (reply == _MutationReplyCase.tombstoneThenConflict) {
    await descriptor();
    await _releaseConnectorReplyCorrelation(mailbox, id);
    await refusal();
  } else if (reply == _MutationReplyCase.conflictThenTombstone) {
    await refusal();
    await _releaseConnectorReplyCorrelation(mailbox, id);
    await descriptor();
  } else if (reply.refusal != null) {
    await refusal();
  } else {
    await descriptor();
  }
}

void _replyAfterMutationPublication(
  RuntimeTestMailbox mailbox,
  HermesE2eGateway actor,
  String operation,
  _MutationReplyCase reply,
) {
  final before = mailbox.requests.length;
  mailbox.afterFetchBatchBuilt = () async {
    final requests = mailbox.requests
        .skip(before)
        .where((request) => request['operation'] == operation);
    if (requests.isEmpty) return;
    mailbox.afterFetchBatchBuilt = null;
    final id = requests.single['request_id'] as String;
    await _acknowledgePublishedResultRequest(mailbox, actor, id);
    await _signMutationReplies(mailbox, id, reply);
  };
}

Future<void> _expectMutationChildren(
  AppDatabase db,
  _MutationChildren children, {
  required bool deleted,
}) async {
  expect(
    (await db.select(db.messages).get()).map((row) => row.id),
    deleted ? isNot(contains(children.message)) : contains(children.message),
    reason: 'original local message must follow the reply admission decision',
  );
  expect(
    (await db.select(db.hermesMessageBindings).get()).map((row) => row.id),
    deleted ? isNot(contains(children.binding)) : contains(children.binding),
  );
  expect(
    (await db.select(db.hermesMessageMedia).get()).map((row) => row.id),
    deleted
        ? isNot(contains(children.mediaLink))
        : contains(children.mediaLink),
  );
}

void _expectMutationLogDrop(List<String> logs, String operation, String id) {
  expect(
    logs.where((line) => line.contains(LogEvents.apiHermesPathObserved.id)),
    contains(
      allOf(
        contains('stage=request_reply'),
        contains('operation=$operation'),
        contains('requestId=${LogRef.opaque(id).token}'),
        contains('state=dropped'),
        contains('reason=unmatched_owner'),
      ),
    ),
  );
}

/// The line a late reply leaves when its owner matched but the reply settled
/// nothing (obsolete disposition).
Matcher _obsoleteOwnerLine(String operation, String id) => allOf(
  contains(LogEvents.apiHermesPathObserved.id),
  contains('stage=request_reply'),
  contains('operation=$operation'),
  contains('requestId=${LogRef.opaque(id).token}'),
  contains('state=dropped'),
  contains('reason=obsolete_owner'),
);

void _expectNoMutationTextInLogs(List<String> logs) {
  final captured = logs.join('\n');
  for (final text in [_mutationTitle, _mutationMessage, _mutationMedia]) {
    expect(captured, isNot(contains(text)));
  }
}

Future<void> _exerciseMutationReply(
  _MutationReplyReader reader,
  _MutationReplyCase reply,
) async {
  final f = await runtimeTestFixture();
  final mailbox = f.mailbox..echoActions = false;
  HermesE2eRuntime? replacement;
  final logs = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  addTearDown(() async {
    AppLogger.instance.clearSessionSink();
    await replacement?.close();
    await replacement?.repository.settleIconAssignments();
    await f.runtime.close();
    await f.runtime.repository.settleIconAssignments();
    await f.db.close();
  });
  final active = reader == _MutationReplyReader.activeWaiter;
  final restarting = reader == _MutationReplyReader.restart;
  final topology = reply == _MutationReplyCase.topologyTombstone;
  final operation = reply.deleting
      ? 'delete_conversation'
      : 'patch_conversation';
  mailbox.conversationDescriptors = [
    mailboxDescriptor(mailboxRoot),
    mailboxDescriptor(_mutationSurvivor),
  ];
  await _startManually(f.runtime);
  final repo = f.runtime.repository;
  final target = (await repo.findConversationId(
    gatewayId: _mutationGateway,
    channelId: mailboxRoot,
  ))!;
  final actor = await f.runtime.gateway(_mutationGateway);
  final store = _durableResultStore();
  final children = await _seedMutationChildren(f.db, repo, store);
  final queued = reply.deleting
      ? await repo.deleteConversation(target)
      : await repo.renameConversation(target, title: _mutationTitle);
  final action = queued.value!.clientActionId;
  final id = action.replaceAll('-', '');
  mailbox.dropOperation = operation;
  Map<String, dynamic> survivorEvent(int sequence) => {
    ...mailboxTextEvent(sequence),
    'conversationId': _mutationSurvivor,
    'conversation': mailboxDescriptor(_mutationSurvivor),
  };
  final progressEvent = survivorEvent(2);
  final beforeErase = mailbox.erasedThrough;
  final beforeRefresh = mailbox.conversationReads;
  final conflict = isA<FormatException>().having(
    (error) => error.message,
    'code',
    'idempotency_conflict',
  );
  // The journal holds only this action until the PATCH tombstone case renames
  // a second conversation; then it holds exactly those two actions.
  const otherTitle = 'PRIVATE-MUTATION-OTHER-TITLE';
  String? otherRename;
  Future<HermesConversationMutationData> mutation() async {
    final journal = f.db.select(f.db.hermesConversationMutations);
    final second = otherRename;
    if (second == null) return journal.getSingle();
    final rows = await journal.get();
    expect(
      rows.map((row) => row.clientActionId),
      unorderedEquals([action, second]),
    );
    return rows.singleWhere((row) => row.clientActionId == action);
  }

  var snapshotId = topology ? hex(randomBytes(16)) : id;
  List<List<int>> wires = [];
  if (active && topology) {
    expect(await repo.claimConversationMutation(action), isNotNull);
    final descriptors = [
      _mutationResult(deleted: true),
      mailboxDescriptor(_mutationSurvivor),
    ];
    mailbox.conversationDescriptors = descriptors;
    await mailbox.reply('live', {
      'type': 'live',
      'event': {
        'version': 2,
        'type': 'topology_changed',
        'topologyRevision': 2,
      },
    });
    // The topology hint is applied during the initial poll. The snapshot
    // refresh runs before a network mutation can supersede this rename.
    await f.runtime.tick();
    snapshotId =
        mailbox.requests
                .where((request) => request['operation'] == 'conversations')
                .last['request_id']
            as String;
    expect(snapshotId, isNot(id));
  } else if (active && !reply.divergent) {
    _replyAfterMutationPublication(mailbox, actor, operation, reply);
    await f.runtime.flushConversationMutations(_mutationGateway);
  } else {
    final attempt = (await repo.claimConversationMutation(action))!;
    final body = _mutationBody(attempt);
    final owner = {'attemptFence': attempt.attemptFence};
    if (active) {
      _replyAfterMutationPublication(mailbox, actor, operation, reply);
      await expectLater(
        actor.request(operation, body, requestId: id, resultOwner: owner),
        throwsA(conflict),
      );
    } else {
      await actor.transport.enqueue(
        operation,
        body,
        requestId: id,
        resultOwner: owner,
      );
      await actor.transport.flush();
      await _acknowledgePublishedResultRequest(mailbox, actor, id);
      final acknowledgement = canonical(mailbox.envelopes.last);
      final replyStart = mailbox.envelopes.length;
      if (topology) {
        await mailbox.reply('conversations_result', {
          'protocolVersion': 3,
          'deviceGeneration': mailboxGeneration,
          'capabilityRevision': 1,
          'topologyRevision': 2,
          'conversations': [
            _mutationResult(deleted: true),
            mailboxDescriptor(_mutationSurvivor),
          ],
          'nextAfter': null,
        }, requestId: snapshotId);
      } else {
        await _signMutationReplies(mailbox, id, reply);
        if (reply.divergent) await mailbox.reply('event', progressEvent);
      }
      wires = mailbox.envelopes.skip(replyStart).map(canonical).toList();
      if (restarting) {
        await actor.transport.receiveBatch([acknowledgement, ...wires]);
        final staged = await store.readSnapshot();
        expect((await mutation()).attemptFence, 1);
        expect(staged['durableResultOwners'][id]['fence'], owner);
        expect(staged['pendingRequests'][id], isNotNull);
        expect(
          _durableInboxRows(staged, snapshotId),
          hasLength(reply.divergent ? 2 : 1),
        );
        await f.runtime.close();
        SecureStorageReadCache.clearAll();
        replacement = _replaceDurableResultRuntime(f.db, mailbox);
        await _startManually(replacement);
        if (reply.divergent) {
          expect(logs, contains(contains('reason=idempotency_conflict')));
        }
      } else if (reply.divergent) {
        await expectLater(actor.poll(), throwsA(conflict));
      } else {
        await actor.poll();
      }
    }
  }

  final deleted = topology || reply == _MutationReplyCase.deleteTombstone;
  await _expectMutationChildren(f.db, children, deleted: deleted);
  final conversation = await (f.db.select(
    f.db.conversations,
  )..where((row) => row.id.equals(target))).getSingle();
  final route = await (f.db.select(
    f.db.hermesChannelBindings,
  )..where((row) => row.conversationId.equals(target))).getSingle();
  final row = await mutation();
  final state = await store.readSnapshot();
  final candidates = _durableInboxRows(state, snapshotId);
  final patchActive = reply == _MutationReplyCase.patchActive;
  final mismatch =
      reply == _MutationReplyCase.patchTombstone ||
      reply == _MutationReplyCase.deleteActive;
  expect(conversation.isDeleted, deleted);
  expect(route.remoteDeletedAt, deleted ? isNotNull : isNull);
  expect(route.remoteRevision, deleted || patchActive ? 2 : 1);
  expect(
    conversation.title,
    deleted
        ? ''
        : patchActive
        ? _mutationTitle
        : 'Agent chat',
  );

  final keepOwner = mismatch || reply.divergent;
  final ownerExpectation = keepOwner || topology && !active
      ? isNotNull
      : isNull;
  expect(state['pendingRequests'][id], ownerExpectation);
  expect(state['durableResultOwners']?[id], ownerExpectation);
  if (keepOwner) {
    final owner = protocolMap(state['durableResultOwners'][id]);
    expect(owner['fence'], {'attemptFence': 1});
    expect(owner['epoch'], state['list']['body']['epoch']);
    expect(owner['hash'], state['pendingRequests'][id]['requestHash']);
    expect(owner['body'], _mutationBody(row));
  }
  // Every /title command of every conversation, as (recipient, text, ID).
  final titleCommands = mailbox.requests
      .where(
        (request) =>
            request['operation'] == 'actions' &&
            (request['body']['text'] as String).startsWith('/title '),
      )
      .map(
        (request) => (
          request['body']['conversationId'],
          request['body']['text'],
          request['body']['clientMessageId'],
        ),
      );
  if (reply.divergent) {
    final tombstone = ('conversation_result', _mutationResult(deleted: true));
    final refusal = ('error', {'code': reply.refusal, 'retry_after_ms': null});
    final ordered = reply == _MutationReplyCase.tombstoneThenConflict
        ? [tombstone, refusal]
        : [refusal, tombstone];
    expect(candidates.map((row) => canonicalString(row['payload'])), [
      for (final (operation, body) in ordered)
        canonicalString({
          'kind': 'app_v3',
          'operation': operation,
          'request_id': id,
          'scope': null,
          'body': body,
          'preview': null,
        }),
    ]);
    expect(row.stage, 'metadataPending');
    expect(row.lastOutcome, 'unknown');
    expect(row.attemptFence, 1);
    expect(mailbox.erasedThrough, beforeErase);
    if (!active) {
      expect(
        (state['inbox'] as List).map(
          (row) => canonicalString(row['payload']['body']),
        ),
        contains(canonicalString(progressEvent)),
      );
      expect(
        (await repo.loadGatewayRecovery(_mutationGateway))!.receiveCursor,
        1,
      );
    }
    expect(titleCommands, isEmpty);
    _expectNoMutationTextInLogs(logs);
    return;
  }
  expect(candidates, isEmpty);
  if (mismatch) {
    expect(row.stage, 'metadataPending');
    expect(row.lastOutcome, 'unknown');
    expect(row.attemptFence, 1);
    if (!reply.deleting) {
      expect(jsonDecode(row.payload)['title'], _mutationTitle);
    }
    _expectMutationLogDrop(logs, operation, id);
    expect(logs, isNot(contains(_obsoleteOwnerLine(operation, id))));
  } else if (topology) {
    expect(row.stage, 'submitted');
    expect(row.lastOutcome, 'rejected');
    expect(row.attemptFence, 3);
    expect(jsonDecode(row.payload), isEmpty);
  } else if (deleted) {
    expect(row.stage, 'submitted');
    expect(row.lastOutcome, 'accepted');
    expect(row.attemptFence, 2);
  } else if (patchActive) {
    expect(row.stage, active || restarting ? 'submitted' : 'commandPending');
    expect(row.lastOutcome, active || restarting ? 'accepted' : 'pending');
    expect(row.attemptFence, 1);
  } else {
    expect(row.stage, 'metadataPending');
    expect(row.attemptFence, 1);
    expect(
      row.lastOutcome,
      reply == _MutationReplyCase.revisionConflict ? 'rejected' : 'unknown',
    );
    if (active) {
      expect(
        logs,
        contains(
          allOf(
            contains('stage=conversation_mutation'),
            contains(
              'connectorCode=${reply == _MutationReplyCase.revisionConflict ? 'revision_conflict' : 'other'}',
            ),
            contains('errorCode=${AppErrorCode.hermesConnectorRefused}'),
          ),
        ),
      );
    }
  }

  final runtime = replacement ?? f.runtime;
  if (reply == _MutationReplyCase.patchTombstone) {
    expect(titleCommands, isEmpty);
    // Before any valid reply: the dropped reply alone lets text, the event
    // cursor and relay erase advance while this rename stays unknown.
    await mailbox.reply('event', progressEvent);
    final progressEnvelope = mailbox.envelopes.last['header']['seq'] as int;
    await runtime.tick();
    await runtime.tick();
    final early = (await repo.loadGatewayRecovery(_mutationGateway))!;
    expect(early.receiveCursor, 2);
    expect(early.acknowledgedCursor, 2);
    // A drain may already have erased past beforeErase; the relay copy of
    // this event itself must be erased too.
    expect(mailbox.erasedThrough, greaterThanOrEqualTo(progressEnvelope));
    expect(titleCommands, isEmpty);
    final other = (await repo.findConversationId(
      gatewayId: _mutationGateway,
      channelId: _mutationSurvivor,
    ))!;
    final otherMessages = await (f.db.select(
      f.db.messages,
    )..where((message) => message.conversationId.equals(other))).get();
    expect(
      otherMessages.map((message) => message.content),
      contains(mailboxTextEvent(2)['content']),
    );
    final held = await mutation();
    expect(held.stage, 'metadataPending');
    expect(held.lastOutcome, 'unknown');
    expect(held.attemptFence, 1);
    expect((await store.readSnapshot())['pendingRequests'][id], isNotNull);

    // The deferral is scoped to this conversation: a rename of another
    // conversation completes while this one stays unknown and unsent.
    final otherAction = (await repo.renameConversation(
      other,
      title: otherTitle,
    )).value!.clientActionId;
    otherRename = otherAction;
    // Same-second rows sort by random action ID. Visit the held rename first,
    // so a deferral that leaked past its conversation would skip this one.
    await (f.db.update(
      f.db.hermesConversationMutations,
    )..where((row) => row.clientActionId.equals(otherAction))).write(
      HermesConversationMutationsCompanion(
        createdAt: Value(held.createdAt.add(const Duration(seconds: 1))),
      ),
    );
    expect(
      (await repo.pendingConversationMutations(
        _mutationGateway,
      )).map((row) => row.clientActionId),
      [action, otherAction],
    );
    mailbox.dropOperation = null;
    await runtime.tick();
    mailbox.dropOperation = operation;
    final otherRow = await (f.db.select(
      f.db.hermesConversationMutations,
    )..where((row) => row.clientActionId.equals(otherAction))).getSingle();
    expect(otherRow.stage, 'submitted');
    expect(otherRow.lastOutcome, 'accepted');
    expect(otherRow.attemptFence, 1);
    expect(
      mailbox.requests
          .where((request) => request['operation'] == operation)
          .map((request) => request['request_id']),
      [id, otherAction.replaceAll('-', '')],
    );
    expect(
      mailbox.requests
          .where((request) => request['operation'] == 'actions')
          .map(
            (request) => (
              request['body']['conversationId'],
              request['body']['text'],
              request['body']['clientMessageId'],
            ),
          ),
      [(_mutationSurvivor, '/title $otherTitle', otherAction)],
    );
    expect(await mutation(), held);
    expect(logs.join('\n'), isNot(contains(otherTitle)));
    await runtime.gateway(_mutationGateway);
    await _releaseConnectorReplyCorrelation(mailbox, id);
    await _signMutationReplies(mailbox, id, _MutationReplyCase.patchActive);
  }

  // The PATCH tombstone case already applied event 2 before its valid reply,
  // so only a new event proves that the mailbox moves on after recovery.
  final lastEvent = reply == _MutationReplyCase.patchTombstone ? 3 : 2;
  await mailbox.reply('event', survivorEvent(lastEvent));
  final lastEnvelope = mailbox.envelopes.last['header']['seq'] as int;
  if (restarting) {
    // The restarted reader has already acknowledged past these result wires.
    final reopened = await runtime.gateway(_mutationGateway);
    await expectLater(
      reopened.transport.receiveBatch(wires),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'code',
          'replay_rejected',
        ),
      ),
    );
    expect(_durableInboxRows(await store.readSnapshot(), snapshotId), isEmpty);
  }
  await runtime.tick();
  await runtime.tick();
  final sendsTitle = patchActive || reply == _MutationReplyCase.patchTombstone;
  expect(titleCommands, [
    if (reply == _MutationReplyCase.patchTombstone)
      (_mutationSurvivor, '/title $otherTitle', otherRename),
    if (sendsTitle) (mailboxRoot, '/title $_mutationTitle', action),
  ]);
  if (sendsTitle) {
    final recovered = await mutation();
    expect(recovered.stage, 'submitted');
    expect(recovered.lastOutcome, 'accepted');
    final after = await store.readSnapshot();
    expect(_durableInboxRows(after, id), isEmpty);
    expect(after['pendingRequests'][id], isNull);
    expect(after['durableResultOwners']?[id], isNull);
  }
  final progress = (await repo.loadGatewayRecovery(_mutationGateway))!;
  expect(progress.receiveCursor, lastEvent);
  expect(progress.acknowledgedCursor, lastEvent);
  expect(mailbox.erasedThrough, greaterThanOrEqualTo(lastEnvelope));
  final survivor = (await repo.findConversationId(
    gatewayId: _mutationGateway,
    channelId: _mutationSurvivor,
  ))!;
  final survivorMessages = await (f.db.select(
    f.db.messages,
  )..where((message) => message.conversationId.equals(survivor))).get();
  expect(
    survivorMessages.map((message) => message.content),
    contains(mailboxTextEvent(lastEvent)['content']),
  );
  if (reply == _MutationReplyCase.revisionConflict) {
    expect(mailbox.conversationReads, greaterThan(beforeRefresh));
  }
  await _expectMutationChildren(f.db, children, deleted: deleted);
  _expectNoMutationTextInLogs(logs);
}

Future<void> _repeatMutationMismatch() async {
  final f = await runtimeTestFixture();
  final mailbox = f.mailbox
    ..dropOperation = 'patch_conversation'
    ..echoActions = false;
  final logs = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  addTearDown(() async {
    AppLogger.instance.clearSessionSink();
    await f.runtime.close();
    await f.runtime.repository.settleIconAssignments();
    await f.db.close();
  });
  await _startManually(f.runtime);
  const operation = 'patch_conversation';
  final repo = f.runtime.repository;
  final target = (await repo.findConversationId(
    gatewayId: _mutationGateway,
    channelId: mailboxRoot,
  ))!;
  final queued = (await repo.renameConversation(
    target,
    title: _mutationTitle,
  )).value!;
  final action = queued.clientActionId;
  final id = action.replaceAll('-', '');
  final requests = mailbox.requests.where((r) => r['operation'] == operation);
  final titleCommands = mailbox.requests.where(
    (r) => r['operation'] == 'actions',
  );
  final store = _durableResultStore();
  var actor = await f.runtime.gateway(_mutationGateway);
  final originalConnections = f.connections();
  final journal = f.db.hermesConversationMutations;
  final original = await f.db.select(journal).getSingle();
  for (final (fence, delay) in [(1, 60), (2, 120)]) {
    final logStart = logs.length;
    final connections = f.connections();
    _replyAfterMutationPublication(
      mailbox,
      actor,
      operation,
      _MutationReplyCase.patchTombstone,
    );
    await f.runtime.flushConversationMutations(_mutationGateway);
    final row = await f.db.select(journal).getSingle();
    expect(row.clientActionId, action);
    expect(row.payload, original.payload);
    expect(row.attemptFence, fence);
    expect(row.stage, 'metadataPending');
    expect(row.lastOutcome, 'unknown');
    expect(
      requests.map((r) => (r['request_id'], canonicalString(r['body']))),
      List.filled(fence, (id, canonicalString(_mutationBody(row)))),
    );
    expect(titleCommands, isEmpty);
    final state = await store.readSnapshot();
    expect(_durableInboxRows(state, id), isEmpty);
    expect(state['pendingRequests'][id], isNotNull);
    expect(state['durableResultOwners'][id]['fence'], {'attemptFence': fence});
    final attemptLogs = logs.skip(logStart).toList();
    _expectMutationLogDrop(attemptLogs, operation, id);
    expect(
      attemptLogs.where(
        (line) => line.contains(LogEvents.apiHermesConnectDegraded.id),
      ),
      contains(
        allOf(
          contains('stage=conversation_mutation'),
          contains('reason=forbidden'),
          contains('state=unknown'),
          contains('attemptCount=$fence'),
          contains('retryDelaySeconds=$delay'),
        ),
      ),
    );

    actor = await f.runtime.gateway(_mutationGateway);
    expect(f.connections(), connections + 1);
    if (fence == 1) {
      await f.runtime.tick();
      expect(await f.db.select(journal).getSingle(), row);
      expect(requests, hasLength(1));
      expect(f.connections(), connections + 1);
    }
    await (f.db.update(journal)..where(
          (entry) =>
              entry.clientActionId.equals(action) &
              entry.attemptFence.equals(fence),
        ))
        .write(
          HermesConversationMutationsCompanion(
            updatedAt: Value(
              row.updatedAt.subtract(const Duration(minutes: 10)),
            ),
          ),
        );
    await _releaseConnectorReplyCorrelation(mailbox, id);
  }

  _replyAfterMutationPublication(
    mailbox,
    actor,
    operation,
    _MutationReplyCase.patchActive,
  );
  await f.runtime.flushConversationMutations(_mutationGateway);
  await f.runtime.tick();
  final recovered = await f.db.select(journal).getSingle();
  expect(recovered.attemptFence, 3);
  expect(recovered.stage, 'submitted');
  expect(recovered.lastOutcome, 'accepted');
  expect(
    requests.map((r) => (r['request_id'], canonicalString(r['body']))),
    List.filled(3, (id, canonicalString(_mutationBody(recovered)))),
  );
  expect(titleCommands.single['body']['text'], '/title $_mutationTitle');
  expect(titleCommands.single['body']['clientMessageId'], action);
  final after = await store.readSnapshot();
  expect(_durableInboxRows(after, id), isEmpty);
  expect(after['pendingRequests'][id], isNull);
  expect(after['durableResultOwners'][id], isNull);
  expect(f.connections(), originalConnections + 2);
  _expectNoMutationTextInLogs(logs);
}

Future<void> _renameResultSurvivesFailedWrite({required bool fenced}) async {
  final f = await runtimeTestFixture();
  final replacement = _replaceDurableResultRuntime(f.db, f.mailbox);
  addTearDown(() async {
    await f.runtime.close();
    await replacement.close();
    await f.runtime.repository.settleIconAssignments();
    await replacement.repository.settleIconAssignments();
    await f.db.close();
  });
  await _startManually(f.runtime);
  f.mailbox.echoActions = false;
  final repository = f.runtime.repository;
  final conversation = (await repository.findLatestE2eConversationId(
    'gw-vector',
  ))!;
  final mutation = await repository.renameConversation(
    conversation,
    title: 'Synthetic durable result',
  );
  final id = mutation.value!.clientActionId.replaceAll('-', '');
  final actor = await f.runtime.gateway('gw-vector');
  late String sealedId;
  f.mailbox.beforeConversationReply = (requestId) async {
    sealedId = await _acknowledgePublishedResultRequest(
      f.mailbox,
      actor,
      requestId,
    );
  };
  await f.db.customStatement('''
    CREATE TEMP TRIGGER fail_rename_result BEFORE UPDATE ON hermes_conversation_mutations
    WHEN NEW.stage = 'commandPending'
    BEGIN SELECT RAISE(ABORT, 'interrupted_acceptance'); END
  ''');
  await f.runtime.tick();

  final store = _durableResultStore();
  final before = await store.readSnapshot();
  final reply = _durableInboxRows(before, id).single['payload'];
  expect(reply['operation'], 'conversation_result');
  expect(before['pendingRequests'][id], isNotNull);
  expect(
    (before['outbox'] as List).any((row) => row['id'] == sealedId),
    isFalse,
  );
  expect(
    (await f.db.select(f.db.hermesConversationMutations).getSingle()).stage,
    'metadataPending',
  );

  await f.runtime.close();
  SecureStorageReadCache.clearAll();
  await f.db.customStatement('DROP TRIGGER fail_rename_result');
  if (fenced) {
    await f.db
        .update(f.db.hermesConversationMutations)
        .write(
          const HermesConversationMutationsCompanion(
            attemptFence: Value(2),
            lastOutcome: Value('rejected'),
          ),
        );
  }
  final publications = f.mailbox.publicationAttempts.length;
  await _startManually(replacement);
  await replacement.tick();
  expect(
    f.mailbox.publicationAttempts.skip(publications),
    isNot(contains(sealedId)),
  );
  final row = await f.db.select(f.db.hermesConversationMutations).getSingle();
  expect(row.stage, fenced ? 'metadataPending' : 'submitted');
  expect(row.attemptFence, fenced ? 2 : 1);
  expect(
    f.mailbox.requests.where((p) => p['operation'] == 'patch_conversation'),
    hasLength(1),
  );
  final actions = f.mailbox.requests.where((p) => p['operation'] == 'actions');
  if (fenced) {
    expect(actions, isEmpty);
  } else {
    expect(actions.single['body']['text'], '/title Synthetic durable result');
  }
  expect(_durableInboxRows(await store.readSnapshot(), id), isEmpty);
}

Future<void> _mediaAcceptanceRecovery({
  required bool fenced,
  bool retiredUpload = false,
}) async {
  final fault = _ScopeWriteFault();
  FlutterSecureStorage.setMockInitialValues(fault);
  SecureStorageReadCache.clearAll();
  final vault = _SendVault();
  final f = await runtimeTestFixture(mediaVault: vault, reset: false);
  final replacement = _replaceDurableResultRuntime(
    f.db,
    f.mailbox,
    vault: vault,
  );
  addTearDown(() async {
    await f.runtime.close();
    await replacement.close();
    await f.runtime.repository.settleIconAssignments();
    await replacement.repository.settleIconAssignments();
    await f.db.close();
  });
  await _startManually(f.runtime);
  f.mailbox.echoActions = false;
  final repository = f.runtime.repository;
  final conversation = (await repository.findLatestE2eConversationId(
    'gw-vector',
  ))!;
  await _queueRefusedMedia(f.db, repository, conversation);
  late String requestId;
  late String sealedId;
  final actor = await f.runtime.gateway('gw-vector');
  f.mailbox.beforeActionsReply = (body) async {
    if (body['type'] != 'send_media') return;
    requestId = f.mailbox.requests.last['request_id'] as String;
    sealedId = await _acknowledgePublishedResultRequest(
      f.mailbox,
      actor,
      requestId,
    );
    if (fenced) {
      final transfer = await f.db.select(f.db.hermesMessageMedia).getSingle();
      await f.db
          .update(f.db.hermesMessageMedia)
          .write(
            HermesMessageMediaCompanion(
              transferFence: Value(transfer.transferFence + 1),
            ),
          );
    } else {
      fault
        ..retireRequestId = requestId
        ..armed = true;
    }
  };
  final store = _durableResultStore();
  await f.runtime.tick();
  final transfer = await f.db.select(f.db.hermesMessageMedia).getSingle();
  if (fenced) {
    expect(transfer.transferFence, 2);
    expect(transfer.transferState, HermesMediaTransferState.attempting);
    expect(transfer.relayMediaId, isNull);
    expect(await f.db.select(f.db.hermesOutboxItems).get(), hasLength(1));
    expect(_durableInboxRows(await store.readSnapshot(), requestId), isEmpty);
    return;
  }
  expect(fault.failures, 1);
  expect(transfer.transferState, HermesMediaTransferState.ready);
  expect(transfer.relayMediaId, isNotNull);
  expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
  expect(
    _durableInboxRows(await store.readSnapshot(), requestId),
    hasLength(1),
  );

  await f.runtime.close();
  SecureStorageReadCache.clearAll();
  if (retiredUpload) {
    // Stands in for the retirement of an upload whose action ended in SQL.
    final actionId = transfer.mediaActionId!.replaceAll('-', '');
    await store.transaction((s) async {
      expect(s['mediaUploads'].remove(actionId), isNotNull);
    });
  }
  final publications = f.mailbox.publicationAttempts.length;
  final logs = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  await _startManually(replacement);
  await replacement.tick();
  expect(
    f.mailbox.publicationAttempts.skip(publications),
    isNot(contains(sealedId)),
  );
  expect(await f.db.select(f.db.hermesMessageMedia).getSingle(), transfer);
  expect(_durableInboxRows(await store.readSnapshot(), requestId), isEmpty);
  expect(
    f.mailbox.requests.where((p) => p['operation'] == 'actions'),
    hasLength(1),
  );
  final replyLogs = logs.where(
    (line) =>
        line.contains(LogEvents.apiHermesPathObserved.id) &&
        line.contains('stage=request_reply') &&
        line.contains('operation=actions') &&
        line.contains('requestId=${LogRef.opaque(requestId).token}'),
  );
  if (retiredUpload) {
    final state = await store.readSnapshot();
    expect(state['pendingRequests'][requestId], isNull);
    expect(state['durableResultOwners']?[requestId], isNull);
    expect(logs, isNot(contains(contains('reason=unmatched_owner'))));
    return;
  }
  expect(
    replyLogs,
    contains(
      allOf(contains('state=replayed'), contains('reason=already_settled')),
    ),
  );
  expect(replyLogs, isNot(contains(contains('reason=obsolete_owner'))));
}

Future<void> _olderCursorAck({
  required bool changed,
  bool legacy = false,
}) async {
  const gatewayId = 'gw-vector';
  const eventId = '33333333-3333-4333-8333-333333333333';
  const mediaId = '44444444-4444-4444-8444-444444444444';
  final f = await runtimeTestFixture();
  addTearDown(() async {
    await f.runtime.close();
    await f.runtime.repository.settleIconAssignments();
    await f.db.close();
  });
  await _startManually(f.runtime);
  final actor = await f.runtime.gateway(gatewayId);
  final store = actor.transport.protocol.store;
  await store.transaction((state) async {
    state['mediaWireIds'] = {mediaId: 'aa' * 16};
  });
  final now = DateTime.now();
  Future<void> persistPage(HermesRemoteEvent event) async {
    final repository = f.runtime.repository;
    final saved = (await repository.loadGatewayRecovery(gatewayId))!;
    await repository.persistNormalRealPage(
      HermesRecoveryRealPage(
        fence: saved.fence,
        requestedAfterCursor: saved.receiveCursor,
        nextCursor: event.sequence,
        events: [event],
      ),
    );
  }

  await persistPage(
    HermesRemoteEvent(
      kind: HermesRemoteEventKind.message,
      channelId: mailboxRoot,
      eventId: eventId,
      relayMessageId: mailboxGeneration,
      sequence: 1,
      direction: HermesMessageDirection.inbound,
      text: 'Synthetic ACK prefix',
      createdAt: now,
    ),
  );
  final message = await f.db.select(f.db.hermesMessageBindings).getSingle();
  await f.db
      .into(f.db.hermesMediaAssets)
      .insert(
        HermesMediaAssetsCompanion.insert(
          assetId: mediaId,
          generation: 1,
          direction: HermesMessageDirection.inbound,
          kind: HermesMediaKind.document,
          mimeType: 'text/plain',
          displayName: 'Synthetic.txt',
          plaintextSize: const Value(3),
          plaintextSha256: Value(hex(await sha256([1, 2, 3]))),
          localName: '$mediaId.uhm',
          localCiphertextSize: const Value(163),
          localCiphertextSha256: Value('ab' * 32),
          envelopeVersion: const Value(1),
          keyVersion: const Value(1),
          state: HermesMediaAssetState.ready,
          createdAt: now,
          updatedAt: now,
        ),
      );
  await f.db
      .into(f.db.hermesMessageMedia)
      .insert(
        HermesMessageMediaCompanion.insert(
          messageBindingId: Value(message.id),
          assetId: mediaId,
          assetGeneration: 1,
          channelBindingId: message.channelBindingId,
          role: HermesMediaLinkRole.receipt,
          direction: HermesMessageDirection.inbound,
          relayMediaId: const Value(mediaId),
          receiptMessageId: const Value(mailboxGeneration),
          eventId: const Value(eventId),
          eventSequence: const Value(1),
          relayAccountGeneration: const Value(mailboxGeneration),
          relayGatewayGeneration: const Value(mailboxGeneration),
          appDeviceId: const Value(mailboxRoot),
          appDeviceGeneration: const Value(mailboxGeneration),
          capabilityRevisionAtEvent: const Value(1),
          inboundAttemptCount: const Value(0),
          responsibility: const Value(HermesMediaResponsibility.mediaRequired),
          transferState: HermesMediaTransferState.ready,
          cancelState: HermesMediaCancelState.none,
          localDisposition: const Value(HermesMediaLocalDisposition.saved),
          createdAt: now,
          updatedAt: now,
        ),
      );
  f.mailbox.beforeCursorAckReply = (request) async {
    await persistPage(
      HermesRemoteEvent(
        kind: HermesRemoteEventKind.message,
        channelId: mailboxRoot,
        eventId: mediaId,
        relayMessageId: mediaId,
        sequence: 2,
        direction: HermesMessageDirection.inbound,
        text: 'Newer pending event',
        createdAt: now,
      ),
    );
    if (changed) {
      await f.db
          .update(f.db.hermesMessageMedia)
          .write(
            const HermesMessageMediaCompanion(
              localDisposition: Value(HermesMediaLocalDisposition.failed),
              localDispositionReason: Value('user_declined'),
              transferFence: Value(1),
            ),
          );
    }
    await f.mailbox.reply('app_ack_result', {
      'protocolVersion': 3,
      'deviceGeneration': mailboxGeneration,
      'throughCursor': 2,
    }, requestId: 'ee' * 16);
  };

  if (legacy) {
    final saved = (await f.runtime.repository.loadGatewayRecovery(gatewayId))!;
    final media = await f.runtime.repository.loadMediaAcknowledgements(
      saved.fence,
      1,
    );
    await actor.transport.enqueue('app_ack', {
      'throughCursor': 1,
      'mediaDispositions': [
        {...media.single.toJson(), 'mediaId': 'aa' * 16},
      ],
    });
    await actor.transport.flush();
    await actor.poll();
  } else {
    await f.runtime.tick();
  }
  final saved = (await f.runtime.repository.loadGatewayRecovery(gatewayId))!;
  final row = await f.db.select(f.db.hermesMessageMedia).getSingle();
  expect((saved.receiveCursor, saved.pendingAckCursor), (2, 2));
  expect(saved.acknowledgedCursor, changed ? 0 : 1);
  expect(
    row.relayDisposition,
    changed ? null : HermesMediaRelayDisposition.saved,
  );
  final request = f.mailbox.requests.singleWhere(
    (p) => p['operation'] == 'app_ack',
  );
  expect(request['body']['throughCursor'], 1);
  expect(request['body']['mediaDispositions'].single['disposition'], 'saved');
}

Future<void> _exerciseInterruptedRefusal({required bool media}) async {
  const identity = LocalDataIdentity.guest();
  const gatewayId = 'gw-vector';
  final vault = media ? _SendVault() : null;
  var interruptedWrites = 0;
  final f = await runtimeTestFixture(
    mediaVault: vault,
    database: NativeDatabase.memory(
      setup: (db) => db.createFunction(
        functionName: 'observe_interrupted_rejection',
        function: (_) => ++interruptedWrites,
        directOnly: false,
      ),
    ),
  );
  final logs = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  HermesE2eRuntime? restarted;
  addTearDown(() async {
    await restarted?.close();
    await f.runtime.close();
    await restarted?.repository.settleIconAssignments();
    await f.runtime.repository.settleIconAssignments();
    await f.db.close();
  });
  await _startManually(f.runtime);
  final repository = f.runtime.repository;
  final conversation = (await repository.findLatestE2eConversationId(
    gatewayId,
  ))!;
  final ownerId = media
      ? await _queueRefusedMedia(f.db, repository, conversation)
      : (await repository.renameConversation(
          conversation,
          title: 'Synthetic rename',
        )).value!.clientActionId;

  await _installRefusalTriggers(f.db, media: media);
  final store = SecureProtocolStore(
    identity: identity,
    binding: gatewayId,
    record: ProtocolRecord.state,
    requireCurrent: () {},
  );
  final actor = await f.runtime.gateway(gatewayId);
  final operation = media ? 'media_intent' : 'patch_conversation';
  final code = media ? 'idempotency_conflict' : 'revision_conflict';
  final body = {'code': code, 'retry_after_ms': null};
  final refusalEvidence = _stageRefusalAfterDelivery(
    f.mailbox,
    store,
    endpoint: actor.transport.protocol.endpoint,
    operation: operation,
    body: body,
  );
  await f.runtime.tick();

  final request = f.mailbox.requests
      .where((payload) => payload['operation'] == operation)
      .single;
  final requestId = request['request_id'] as String;
  final (:compacted, :seal, :refusal) = refusalEvidence();
  expect(
    (compacted['outbox'] as List).where((row) => row['id'] == seal['id']),
    isEmpty,
  );
  expect(compacted['ackReceipts'][f.mailbox.connector.endpoint], {
    'through': seal['seq'],
    'envelope_id': seal['id'],
    'envelope_hash': seal['hash'],
  });
  final correlation = {
    'requestHash': hex(await sha256(canonical(request))),
    'epoch': compacted['list']['body']['epoch'],
  };
  expect(request['scope'], compacted['appScope']);
  expect(compacted['pendingRequests'][requestId], correlation);
  await _expectRefusalOwner(
    f.db,
    compacted: compacted,
    request: request,
    ownerId: ownerId,
    conversation: conversation,
    media: media,
  );
  expect(interruptedWrites, 1);
  expect(
    logs,
    contains(
      allOf(
        contains(media ? 'stage=tick' : 'stage=conversation_mutation'),
        contains('errorCode=${AppErrorCode.asyncReadFailed}'),
      ),
    ),
  );
  expect(
    await f.db.customSelect('SELECT id FROM rejection_writes').get(),
    isEmpty,
  );

  await _expectRetainedRefusal(
    store,
    requestId: requestId,
    correlation: correlation,
    refusal: refusal,
    body: body,
    mediaActionId: media ? ownerId.replaceAll('-', '') : null,
    requestBody: protocolMap(request['body']),
  );

  await f.runtime.close();
  SecureStorageReadCache.clearAll();
  await f.db.customStatement('DROP TRIGGER interrupt_rejection');
  f.mailbox.dropOperation = null;
  f.mailbox.operationRefusals[operation] = code;
  final beforeRestart = f.mailbox.publicationAttempts.length;
  final replacement = HermesE2eRuntime(
    identity: identity,
    repository: DriftHermesMessengerRepository(f.db),
    mediaVault: vault,
    requireCurrent: () {},
    connect:
        ({
          required url,
          required binding,
          required endpoint,
          required sign,
          required epoch,
          required routing,
          pairId,
          now,
        }) async => f.mailbox,
  );
  restarted = replacement;
  await _startManually(replacement);
  await replacement.tick();
  final commits = await f.db
      .customSelect('SELECT id FROM rejection_writes')
      .get();
  expect(commits.map((row) => row.read<String>('id')), [ownerId]);
  if (media) {
    final transfer = await f.db.select(f.db.hermesMessageMedia).getSingle();
    final outbox = await f.db.select(f.db.hermesOutboxItems).getSingle();
    expect(transfer.transferReasonCode, HermesMediaReasonCode.remoteRejected);
    expect(outbox.state, HermesOutboxState.failed);
    expect(outbox.reasonCode, HermesOutboxReasonCode.remoteRejected);
  } else {
    final row = await f.db.select(f.db.hermesConversationMutations).getSingle();
    expect(row.lastOutcome, 'rejected');
  }
  expect(
    f.mailbox.requests.where((payload) => payload['operation'] == operation),
    hasLength(1),
  );
  expect(
    f.mailbox.publicationAttempts.skip(beforeRestart),
    isNot(contains(seal['id'])),
  );
  final settled = await store.readSnapshot();
  expect(_refusalRows(settled, requestId), isEmpty);
  expect(settled['pendingRequests'][requestId], isNull);
}

Future<void> _installRefusalTriggers(
  AppDatabase db, {
  required bool media,
}) async {
  final table = media
      ? 'hermes_message_media'
      : 'hermes_conversation_mutations';
  final condition = media
      ? "NEW.transfer_state = 'failed' AND NEW.transfer_reason_code = 'remoteRejected'"
      : "NEW.last_outcome = 'rejected'";
  await db.customStatement("""
    CREATE TEMP TRIGGER interrupt_rejection BEFORE UPDATE ON $table
    WHEN $condition
    BEGIN
      SELECT observe_interrupted_rejection();
      SELECT RAISE(ABORT, 'interrupted_rejection');
    END
  """);
  await db.customStatement('CREATE TEMP TABLE rejection_writes (id TEXT)');
  final ownerColumn = media ? 'media_action_id' : 'client_action_id';
  await db.customStatement('''
    CREATE TEMP TRIGGER count_rejection AFTER UPDATE ON $table
    WHEN $condition
    BEGIN INSERT INTO rejection_writes VALUES (NEW.$ownerColumn); END
  ''');
}

Future<void> _expectRefusalOwner(
  AppDatabase db, {
  required Map<String, dynamic> compacted,
  required Map<String, dynamic> request,
  required String ownerId,
  required int conversation,
  required bool media,
}) async {
  if (media) {
    final row = await db.select(db.hermesMessageMedia).getSingle();
    final actionId = ownerId.replaceAll('-', '');
    expect(row.mediaActionId, ownerId);
    expect(row.remoteActionStartedAt, isNotNull);
    expect(row.transferFence, 1);
    expect(row.transferState, HermesMediaTransferState.attempting);
    expect(request['body']['mediaActionId'], actionId);
    expect(compacted['mediaUploads'][actionId], request['body']);
  } else {
    final row = await db.select(db.hermesConversationMutations).getSingle();
    expect(row.clientActionId, ownerId);
    expect(row.conversationId, conversation);
    expect(row.stage, 'metadataPending');
    expect(row.attemptFence, 1);
    expect(row.lastOutcome, 'unknown');
    expect(request['request_id'], ownerId.replaceAll('-', ''));
    expect(request['body'], {
      'conversationId': mailboxRoot,
      'request': {
        'channelId': mailboxRoot,
        'clientActionId': row.clientActionId,
        'expectedRevision': row.expectedRevision,
        'title': protocolMap(jsonDecode(row.payload))['title'],
      },
    });
  }
}

Future<void> _expectRetainedRefusal(
  SecureProtocolStore store, {
  required String requestId,
  required Map<String, dynamic> correlation,
  required Map<String, dynamic> refusal,
  required Map<String, dynamic> body,
  required String? mediaActionId,
  required Map<String, dynamic> requestBody,
}) async {
  final saved = await store.readSnapshot();
  final replyHash = hex(await sha256(canonical(refusal)));
  expect(
    {
      'verifiedReplies': _refusalRows(saved, requestId),
      'requestOwner': saved['pendingRequests'][requestId],
      if (mediaActionId != null)
        'mediaUpload': saved['mediaUploads']?[mediaActionId],
    },
    {
      'verifiedReplies': [
        {
          'envelope': refusal,
          'hash': replyHash,
          'payload': {
            'kind': 'app_v3',
            'operation': 'error',
            'request_id': requestId,
            'scope': null,
            'body': body,
            'preview': null,
          },
        },
      ],
      'requestOwner': correlation,
      if (mediaActionId != null) 'mediaUpload': requestBody,
    },
    reason: 'Keep the signed refusal and its owner until Drift commits',
  );
}

Future<String> _queueRefusedMedia(
  AppDatabase db,
  DriftHermesMessengerRepository repository,
  int conversation, {
  List<int> bytes = const [1, 2, 3],
}) async {
  final now = DateTime.now();
  await db
      .into(db.hermesMediaAssets)
      .insert(
        HermesMediaAssetsCompanion.insert(
          assetId: mailboxGeneration,
          generation: 1,
          direction: HermesMessageDirection.outbound,
          kind: HermesMediaKind.document,
          mimeType: 'text/plain',
          displayName: 'Synthetic.txt',
          plaintextSize: Value(bytes.length),
          plaintextSha256: Value(hex(await sha256(bytes))),
          localName: '$mailboxGeneration.uhm',
          localCiphertextSize: const Value(163),
          localCiphertextSha256: Value('ab' * 32),
          envelopeVersion: const Value(1),
          keyVersion: const Value(1),
          state: HermesMediaAssetState.ready,
          createdAt: now,
          updatedAt: now,
        ),
      );
  await repository.queueMedia(
    conversationId: conversation,
    asset: const HermesMediaAssetVersion(mailboxGeneration, 1),
    caption: 'Synthetic media',
  );
  return (await db.select(db.hermesMessageMedia).getSingle()).mediaActionId!;
}

/// Drops [operation] at the connector, ACKs its sealed request on first sight
/// (then runs [delivered]), and fails the next raw frame read once that ACK
/// has compacted the seal. The request times out with only its durable result
/// owner left. Returns the request id.
String Function() _timeOutAfterDelivery(
  RuntimeTestMailbox mailbox,
  HermesE2eGateway actor, {
  required String operation,
  Future<void> Function(Map<String, dynamic> request)? delivered,
}) {
  mailbox.dropOperation = operation;
  String? requestId;
  String? sealId;
  mailbox.afterFetchBatchBuilt = () async {
    final request = mailbox.requests
        .where((payload) => payload['operation'] == operation)
        .singleOrNull;
    if (request == null) return;
    final id = requestId ??= request['request_id'] as String;
    if (sealId == null) {
      sealId = await _acknowledgePublishedResultRequest(mailbox, actor, id);
      await delivered?.call(request);
      return;
    }
    final state = await actor.transport.protocol.store.readSnapshot();
    if ((state['outbox'] as List).any((row) => row['id'] == sealId)) return;
    mailbox
      ..rawTimeout = true
      ..afterFetchBatchBuilt = null;
  };
  return () => requestId!;
}

/// Reopens the mailbox after [_timeOutAfterDelivery] closed its reader.
void _resumeAfterTimeout(RuntimeTestMailbox mailbox) {
  mailbox
    ..rawTimeout = false
    ..dropOperation = null
    ..frames.clear();
}

Future<({int attempt, int transfer})> _sentFences(AppDatabase db) async => (
  attempt: (await db.select(db.hermesOutboxItems).getSingle()).attemptFence,
  transfer: (await db.select(db.hermesMessageMedia).getSingle()).transferFence,
);

Future<int> _cancelSendingMedia(
  AppDatabase db,
  DriftHermesMessengerRepository repository,
  String clientMessageId,
) async {
  final binding = await (db.select(
    db.hermesMessageBindings,
  )..where((row) => row.clientMessageId.equals(clientMessageId))).getSingle();
  await repository.cancelMessage(binding.localMessageId);
  return binding.localMessageId;
}

List<dynamic> _refusalRows(Map<String, dynamic> state, String requestId) =>
    (state['inbox'] as List)
        .where(
          (row) =>
              row['payload']['operation'] == 'error' &&
              row['payload']['request_id'] == requestId,
        )
        .toList();

typedef _RefusalEvidence = ({
  Map<String, dynamic> seal,
  Map<String, dynamic> compacted,
  Map<String, dynamic> refusal,
});

_RefusalEvidence Function() _stageRefusalAfterDelivery(
  RuntimeTestMailbox mailbox,
  SecureProtocolStore store, {
  required String endpoint,
  required String operation,
  required Map<String, dynamic> body,
}) {
  mailbox.dropOperation = operation;
  Map<String, dynamic>? seal;
  Map<String, dynamic>? compacted;
  Map<String, dynamic>? refusal;
  mailbox.afterFetchBatchBuilt = () async {
    final requests = mailbox.requests.where(
      (payload) => payload['operation'] == operation,
    );
    if (requests.isEmpty) return;
    final requestId = requests.single['request_id'] as String;
    final state = await store.readSnapshot();
    final rows = state['outbox'] as List;
    final sent = seal;
    if (sent == null) {
      final row = protocolMap(
        rows.singleWhere((row) => row['requestId'] == requestId),
      );
      seal = row;
      final ack = await mailbox.connector.queue({
        'kind': 'delivery_ack',
        'epoch': state['list']['body']['epoch'],
        'sender': endpoint,
        'through': row['seq'],
        'envelope_id': row['id'],
        'envelope_hash': row['hash'],
      }, now: 1);
      mailbox.envelopes.add(protocolMap(parseCanonical(ack)));
    } else if (!rows.any((row) => row['id'] == sent['id'])) {
      // The current batch has already been built, so these envelopes reach the
      // runtime in separate fetches.
      compacted = state;
      await mailbox.reply('error', body, requestId: requestId);
      refusal = mailbox.envelopes.last;
      mailbox.afterFetchBatchBuilt = null;
    }
  };
  return () {
    expect(seal, isNotNull, reason: 'The runtime published the request');
    expect(compacted, isNotNull, reason: 'The signed ACK compacted its seal');
    expect(
      refusal,
      isNotNull,
      reason: 'The connector queued the signed refusal',
    );
    return (seal: seal!, compacted: compacted!, refusal: refusal!);
  };
}

final class _SendVault implements HermesMediaVaultPort {
  _SendVault([this.bytes = const [1, 2, 3]]);
  final List<int> bytes;

  /// Runs while the file is read, before its bytes are returned.
  Future<void> Function()? whileReading;
  @override
  Future<Uint8List> readVerifiedBytes(HermesMediaAssetVersion version) async {
    await whileReading?.call();
    return Uint8List.fromList(bytes);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected vault call');
}

// Fail exactly between durable admission and the separate scope write.
class _ScopeWriteFault extends MapBase<String, String> {
  final _values = <String, String>{};
  bool armed = false;
  bool removalOnly = false;
  bool quarantineOnly = false;
  String? retireRequestId;
  int failures = 0;
  @override
  String? operator [](Object? key) => _values[key];
  @override
  void operator []=(String key, String value) {
    if (armed &&
        key.endsWith('gw-vector.state') &&
        key.contains('.guest.') &&
        jsonDecode(value)['appScope'] != null &&
        (!quarantineOnly || jsonDecode(value)['quarantinedEvents'] != null) &&
        (!removalOnly || jsonDecode(value)['mailboxRemoved'] == true) &&
        _retiringReply(key, value)) {
      armed = false;
      failures++;
      throw const FormatException('invalid_shape');
    }
    _values[key] = value;
  }

  bool _retiringReply(String key, String value) {
    final id = retireRequestId;
    if (id == null) return true;
    final previous = _values[key];
    return previous != null &&
        jsonDecode(previous)['pendingRequests']?[id] != null &&
        jsonDecode(value)['pendingRequests']?[id] == null;
  }

  @override
  Iterable<String> get keys => _values.keys;
  @override
  void clear() => _values.clear();
  @override
  String? remove(Object? key) => _values.remove(key);
}

// These transport scenarios drive every tick explicitly. A host scheduling
// pause must not introduce an unawaited tick between queueing and inspection.
Future<void> _startManually(HermesE2eRuntime runtime) => runZoned(
  () => runtime.start(runtimeTestRoutes),
  zoneSpecification: ZoneSpecification(
    createPeriodicTimer: (self, parent, zone, duration, callback) {
      expect(duration, const Duration(seconds: 3));
      return _ManualPollTimer();
    },
  ),
);

class _ManualPollTimer implements Timer {
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}

Future<void> _advance(
  WidgetTester tester,
  Future<void> Function() action,
) async {
  var done = false;
  Object? fault;
  StackTrace? trace;
  unawaited(
    action().then(
      (_) {
        done = true;
      },
      onError: (Object error, StackTrace stack) {
        fault = error;
        trace = stack;
        done = true;
      },
    ),
  );
  for (var tick = 0; tick < 1600 && !done; tick++) {
    // Let Drift's real native executor finish work between fake-clock turns.
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 250));
  }
  if (fault != null) Error.throwWithStackTrace(fault!, trace!);
  expect(done, isTrue, reason: 'work must finish within 400 fake seconds');
}

// Reuses the real paired crypto and durable outbox for the app-root regression.
Future<
  ({HermesE2eRuntime runtime, HermesMailboxSession mailbox, AppDatabase db})
>
pendingAppStartupFixture() async {
  final f = await runtimeTestFixture();
  await f.runtime.start(runtimeTestRoutes);
  await f.runtime.repository.createConversationWithText(
    'gw-vector',
    'private-startup-canary',
  );
  await f.runtime.close();
  f.mailbox.echoActions = false;
  return (runtime: f.runtime, mailbox: f.mailbox, db: f.db);
}

Future<
  ({HermesE2eRuntime runtime, HermesMailboxSession mailbox, AppDatabase db})
>
pairedProviderFixture({
  LocalDataIdentity identity = const LocalDataIdentity.guest(),
  AgentCredentialsRequest? credentialsRequest,
}) async {
  final f = await runtimeTestFixture(identity: identity);
  f.mailbox.echoActions = false;
  f.mailbox.credentialsRequest = credentialsRequest;
  return (runtime: f.runtime, mailbox: f.mailbox, db: f.db);
}

Future<
  ({
    HermesE2eRuntime runtime,
    RuntimeTestMailbox mailbox,
    AppDatabase db,
    HermesE2eGateway actor,
  })
>
_openEmptyTextHistory({
  HermesTransientStatusStore? status,
  bool reset = true,
}) async {
  final f = await runtimeTestFixture(transientStatus: status, reset: reset);
  addTearDown(() async {
    await f.runtime.close();
    await f.runtime.repository.settleIconAssignments();
    await f.db.close();
  });
  await _startManually(f.runtime);
  final actor = await f.runtime.gateway('gw-vector');
  final saved = (await f.runtime.repository.loadGatewayRecovery('gw-vector'))!;
  expect(saved.isReady, isTrue);
  expect(saved.fence.deviceGeneration, mailboxGeneration);
  expect(
    (saved.receiveCursor, saved.acknowledgedCursor, saved.pendingAckCursor),
    (0, 0, null),
  );
  return (runtime: f.runtime, mailbox: f.mailbox, db: f.db, actor: actor);
}

Future<void> _expectHistoryApplied(
  HermesE2eRuntime runtime,
  HermesE2eGateway actor, {
  required int through,
  int after = 0,
}) async {
  Object? failure;
  try {
    await mailboxCatchUp(actor, after: after);
  } on Object catch (error) {
    failure = error;
  }
  final saved = (await runtime.repository.loadGatewayRecovery('gw-vector'))!;
  expect(
    (failure?.toString(), saved.receiveCursor, saved.pendingAckCursor),
    (null, through, through),
  );
}

Future<void> _expectHistoryRefused(
  HermesE2eRuntime runtime,
  HermesE2eGateway actor, {
  List<Map<String, dynamic>>? receipts,
  bool wireFailure = true,
}) async {
  await expectLater(
    mailboxCatchUp(actor),
    throwsA(
      wireFailure
          ? isA<HermesRelayWireException>().having(
              (error) => error.failure,
              'failure',
              HermesRelayWireFailure.invalidContent,
            )
          : isA<FormatException>(),
    ),
  );
  final saved = (await runtime.repository.loadGatewayRecovery('gw-vector'))!;
  expect(
    (saved.receiveCursor, saved.acknowledgedCursor, saved.pendingAckCursor),
    (0, 0, null),
  );
  final state = await actor.transport.protocol.store.readSnapshot();
  expect(state['quarantinedEvents'], receipts);
}

Future<void> _startHistoryTyping(
  RuntimeTestMailbox mailbox,
  HermesE2eGateway actor,
) async {
  await mailbox.reply('live', {
    'type': 'live',
    'event': {
      'version': 2,
      'type': 'transient_status',
      'channelId': mailboxRoot,
      'conversationId': mailboxRoot,
      'status': 'typing',
      'expiresAt': 1,
    },
  });
  await actor.poll();
}

Future<HermesTransientStatusKind?> _historyTyping(
  HermesTransientStatusStore status,
) async =>
    (await status.watch(gatewayId: 'gw-vector', channelId: mailboxRoot).first)
        ?.kind;

Map<String, dynamic> _emptyCaptionHistoryMedia(int sequence) => {
  ...mailboxTextEvent(sequence),
  'content': '',
  'metadata': {
    'version': 3,
    'contentKind': 'media',
    'textFormat': 'plain',
    'media': {
      'mediaId': 'ab' * 16,
      'kind': 'document',
      'mime': 'text/plain',
      'filename': 'Synthetic.txt',
      'size': 3,
      'sha256': 'ab' * 32,
    },
    'recipient': {
      'deviceId': mailboxRoot,
      'deviceGeneration': mailboxGeneration,
      'capabilityRevisionAtEvent': 1,
      'responsibility': 'fallback_only',
    },
  },
};

Future<void> _expectEmptyHistoryPageRejected(
  HermesE2eRuntime runtime,
  HermesE2eGateway actor, {
  required int after,
}) async {
  final logs = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  HermesRelayWireFailure? failure;
  try {
    await mailboxCatchUp(actor, after: after);
  } on HermesRelayWireException catch (error) {
    failure = error.failure;
  }
  final saved = (await runtime.repository.loadGatewayRecovery('gw-vector'))!;
  expect(
    (
      failure,
      saved.receiveCursor,
      saved.acknowledgedCursor,
      saved.pendingAckCursor,
    ),
    (
      HermesRelayWireFailure.invalidContent,
      after,
      0,
      after == 0 ? null : after,
    ),
  );
  expect(
    logs,
    contains(
      allOf(
        contains('event=api.hermes_connect.degraded'),
        contains('stage=gateway_serial'),
        contains('wireFault=invalid_content'),
      ),
    ),
  );
  expect(logs.join(), isNot(contains('hermes_remote_event_refused')));
}
