// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final scenario in [(true, false), (false, false), (true, true)]) {
    final (terminal, ambiguous) = scenario;
    test(
      'receipt retry is ${ambiguous
          ? 'isolated when uncorrelated'
          : terminal
          ? 'terminal on conflict'
          : 'transient'}',
      () async {
        var now = DateTime.now();
        var elapsed = Duration.zero;
        final f = await runtimeTestFixture(
          publicationReceipts: true,
          now: () => now,
          outboxElapsed: () => elapsed,
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(() async {
          AppLogger.instance.clearSessionSink();
          await f.runtime.close();
          await f.db.close();
        });
        await runZoned(
          () => f.runtime.start(runtimeTestRoutes),
          zoneSpecification: ZoneSpecification(
            createPeriodicTimer: (_, _, _, _, _) => _IdleTimer(),
          ),
        );
        final conversation = (await f.runtime.repository
            .findLatestE2eConversationId('gw-vector'))!;
        final queued = await f.runtime.repository.queueText(
          conversationId: conversation,
          text: 'private-receipt-canary',
        );
        final actor = await f.runtime.gateway('gw-vector');
        final wire = await actor.transport.enqueue('actions', {
          'type': 'send_text',
          'channelId': mailboxRoot,
          'conversationId': mailboxRoot,
          'clientMessageId': queued.clientMessageId,
          'text': 'private-receipt-canary',
        }, requestId: queued.clientMessageId.replaceAll('-', ''));
        final envelopeId =
            protocolMap(parseCanonical(wire))['header']['id'] as String;
        // The original seal was admitted, but no application receipt reached
        // the sender. Its retained outbox wire is retried by the real actor.
        f.mailbox.dropOperation = 'actions';
        f.mailbox.publicationReceipts = false;
        await f.mailbox.publish(wire);
        f.mailbox.publicationReceipts = true;
        f.mailbox.publicationErrors[envelopeId] = terminal
            ? 'idempotency_conflict'
            : 'temporarily_unavailable';
        if (ambiguous) {
          final second = await actor.transport.enqueue('actions', {
            'type': 'send_text',
            'channelId': mailboxRoot,
            'conversationId': mailboxRoot,
            'clientMessageId': mailboxGeneration,
            'text': 'private-receipt-canary',
          }, requestId: mailboxGeneration.replaceAll('-', ''));
          f.mailbox.publicationReceipts = false;
          await f.mailbox.publish(second);
          f.mailbox.publicationReceipts = true;
          final secondId =
              protocolMap(parseCanonical(second))['header']['id'] as String;
          f.mailbox.publicationErrors[secondId] = 'idempotency_conflict';
        }
        await f.runtime.tick();
        if (terminal && !ambiguous) {
          now = now.add(const Duration(minutes: 1));
          elapsed += const Duration(minutes: 1);
          for (var tick = 0; tick < 5; tick++) {
            await f.runtime.tick();
          }
        }
        final attempts = f.mailbox.publicationAttempts
            .where((id) => id == envelopeId)
            .length;
        if (ambiguous) {
          final state = await actor.transport.protocol.store.readSnapshot();
          // r7 keeps no publication mode. An unattributable refusal changes
          // no request's fate: neither send is retired on a guess.
          expect(
            (state['pendingRequests'] as Map).values.where(
              (request) => request['mailboxConflict'] == true,
            ),
            isEmpty,
          );
          expect(
            (state['outbox'] as List).where(
              (row) => row['mailboxConflict'] == true,
            ),
            isEmpty,
          );
          final item = await f.db.select(f.db.hermesOutboxItems).getSingle();
          expect(item.state, HermesOutboxState.backoff);
          expect(
            logs.join(),
            contains('operation=mailbox_publication_mode state=single'),
          );
          now = now.add(const Duration(minutes: 1));
          elapsed += const Duration(minutes: 1);
          for (var tick = 0; tick < 6; tick++) {
            await f.runtime.tick();
          }
          expect(
            (await f.db.select(f.db.hermesOutboxItems).getSingle()).state,
            HermesOutboxState.failed,
          );
          final retired = f.mailbox.publicationAttempts
              .where((id) => id == envelopeId)
              .length;
          await f.runtime.tick();
          expect(
            f.mailbox.publicationAttempts.where((id) => id == envelopeId),
            hasLength(retired),
          );
        } else if (terminal) {
          final item = await f.db.select(f.db.hermesOutboxItems).getSingle();
          expect(item.state, HermesOutboxState.failed);
          expect(item.reasonCode, HermesOutboxReasonCode.remoteRejected);
          final message = await (f.db.select(
            f.db.messages,
          )..where((row) => row.id.equals(queued.localMessageId))).getSingle();
          expect(message.status, MessageStatus.failed);

          final delivery = await f.runtime.repository
              .watchConversationDelivery(conversation)
              .first;
          expect(
            delivery.messages[queued.localMessageId]!.status,
            HermesMessageDeliveryStatus.notSent,
          );
          expect(
            (await f.runtime.repository.claimEligibleOutboxAttempts(
              'gw-vector',
            )).attempts,
            isEmpty,
          );
          final state = await (await f.runtime.gateway(
            'gw-vector',
          )).transport.protocol.store.readSnapshot();
          expect(
            (state['outbox'] as List).where(
              (row) =>
                  row['id'] == envelopeId && row['mailboxConflict'] != true,
            ),
            isEmpty,
          );
          expect(logs.join(), contains('relayCode=idempotency_conflict'));
          expect(logs.join(), contains('outboxSettlement=failed'));
          await f.runtime.tick();
          await f.runtime.tick();
          expect(
            f.mailbox.publicationAttempts.where((id) => id == envelopeId),
            hasLength(attempts),
          );
        } else {
          expect(attempts, greaterThan(1));
          final item = await f.db.select(f.db.hermesOutboxItems).getSingle();
          expect(item.state, HermesOutboxState.backoff);
          expect(item.reasonCode, HermesOutboxReasonCode.networkUnavailable);
          final state = await actor.transport.protocol.store.readSnapshot();
          expect(
            (state['outbox'] as List).where(
              (row) =>
                  row['id'] == envelopeId && row['mailboxConflict'] != true,
            ),
            isNotEmpty,
          );
        }
        expect(logs.join(), isNot(contains('private-receipt-canary')));
      },
    );
  }
}

class _IdleTimer implements Timer {
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}
