// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_transport.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a refusal is attributed after a sibling seal is receipted', () async {
    final now = DateTime.now();
    final f = await runtimeTestFixture(
      publicationReceipts: true,
      now: () => now,
      outboxElapsed: () => Duration.zero,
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
    f.mailbox.dropOperation = 'actions';
    f.mailbox.publicationReceipts = false;
    await f.mailbox.publish(wire);
    f.mailbox.publicationReceipts = true;
    f.mailbox.publicationErrors[envelopeId] = 'idempotency_conflict';
    // An innocent seal shares the retry's publication. Its stored receipt
    // follows the refusal, so only elimination can attribute the refusal.
    await actor.transport.enqueue('actions', {
      'type': 'send_text',
      'channelId': mailboxRoot,
      'conversationId': mailboxRoot,
      'clientMessageId': mailboxGeneration,
      'text': 'private-receipt-canary',
    }, requestId: mailboxGeneration.replaceAll('-', ''));
    await f.runtime.tick();
    final item = await f.db.select(f.db.hermesOutboxItems).getSingle();
    expect(item.state, HermesOutboxState.failed);
    expect(item.reasonCode, HermesOutboxReasonCode.remoteRejected);
    expect(
      logs.join(),
      contains('stage=mailbox_publication state=refusal_retired count=1'),
    );
    expect(logs.join(), contains('relayCode=idempotency_conflict'));
    final state = await actor.transport.protocol.store.readSnapshot();
    expect(
      (state['outbox'] as List).where((row) => row['mailboxConflict'] == true),
      hasLength(1),
    );
    expect(logs.join(), isNot(contains('private-receipt-canary')));
  });

  for (final reader in _Reader.values) {
    test('a negotiated relay names the refused seal among several '
        '(${reader.label})', () async {
      final r = await _refuseAmongUnreceipted(
        negotiated: true,
        reader: reader,
        refusal: (id, hash) => {
          'type': 'publish_refused',
          'code': 'idempotency_conflict',
          'id': id,
          'hash': hash,
        },
      );
      // Several seals lack a receipt, so a bare refusal could only be isolated.
      // The named one is retired at once, with no one-at-a-time replay.
      expect(
        r.logs.join(),
        contains(
          'stage=mailbox_publication state=refusal_retired count=1 '
          'reason=refusal_named',
        ),
      );
      expect(r.logs.join(), contains('relayCode=idempotency_conflict'));
      expect(r.logs.join(), isNot(contains('mailbox_publication_mode')));
      expect(r.state.containsKey('mailboxIsolating'), isFalse);
      expect(r.outbox.where((row) => row['mailboxIsolation'] != null), isEmpty);
      expect(
        r.outbox.where((row) => row['mailboxConflict'] == true).single['id'],
        r.refused,
      );
      expect(r.state['pendingRequests']['a' * 32]['mailboxConflict'], isTrue);
      expect(r.logs.join(), isNot(contains('private-receipt-canary')));
    });
  }

  for (final negotiated in [false, true]) {
    test('a bare conflict keeps isolated replay '
        '(${negotiated ? 'negotiated' : 'legacy'} socket)', () async {
      final r = await _refuseAmongUnreceipted(negotiated: negotiated);
      expect(
        r.logs.join(),
        matches(
          'operation=mailbox_publication_mode state=single count=[0-9]+ '
          'reason=refusal_unattributed',
        ),
      );
      expect(r.state['mailboxIsolating'], isTrue);
      expect(r.outbox.where((row) => row['mailboxConflict'] == true), isEmpty);
    });
  }

  test('a bare conflict keeps isolated replay when a named refusal of '
      'another seal follows it', () async {
    var answered = 0;
    final r = await _refuseAmongUnreceipted(
      negotiated: true,
      refuseSibling: true,
      refusal: (id, hash) => answered++ == 0
          ? {'type': 'error', 'code': 'idempotency_conflict'}
          : {
              'type': 'publish_refused',
              'code': 'idempotency_conflict',
              'id': id,
              'hash': hash,
            },
    );
    // Only the sibling is retired, by name. The bare conflict still names no
    // seal, so the ones left without a receipt keep the isolated replay.
    expect(
      r.logs.join(),
      contains(
        'stage=mailbox_publication state=refusal_retired count=1 '
        'reason=refusal_named',
      ),
    );
    expect(
      r.outbox.where((row) => row['mailboxConflict'] == true).single['id'],
      isNot(r.refused),
    );
    expect(r.state['pendingRequests']['b' * 32]['mailboxConflict'], isTrue);
    expect(
      r.logs.join(),
      matches(
        'operation=mailbox_publication_mode state=single count=[0-9]+ '
        'reason=refusal_unattributed',
      ),
    );
    expect(r.state['mailboxIsolating'], isTrue);
    expect(
      r.outbox.singleWhere((row) => row['id'] == r.refused)['mailboxIsolation'],
      isNotNull,
    );
  });

  for (final (name, negotiated, refusal)
      in <(String, bool, Map<String, dynamic> Function(String, String))>[
        (
          'another hash',
          true,
          (id, _) => {
            'type': 'publish_refused',
            'code': 'idempotency_conflict',
            'id': id,
            'hash': 'ab' * 32,
          },
        ),
        (
          'an unknown envelope',
          true,
          (_, hash) => {
            'type': 'publish_refused',
            'code': 'idempotency_conflict',
            'id': 'ab' * 16,
            'hash': hash,
          },
        ),
        (
          'a socket that never negotiated',
          false,
          (id, hash) => {
            'type': 'publish_refused',
            'code': 'idempotency_conflict',
            'id': id,
            'hash': hash,
          },
        ),
      ]) {
    test('a named refusal for $name is a protocol failure', () async {
      final r = await _refuseAmongUnreceipted(
        negotiated: negotiated,
        refusal: refusal,
      );
      // Nothing is attributed and nothing is isolated on a relay fault.
      expect(r.logs.join(), isNot(contains('state=refusal_retired')));
      expect(r.logs.join(), isNot(contains('mailbox_publication_mode')));
      expect(
        r.logs.join(),
        matches(
          'stage=gateway_serial gateway=[0-9a-f]+ '
          'errorRuntimeType=FormatException errorCode=async_read_failed '
          'reason=${negotiated ? 'invalid_protocol' : 'invalid_shape'}',
        ),
      );
      expect(r.state.containsKey('mailboxIsolating'), isFalse);
      expect(r.outbox.where((row) => row['mailboxConflict'] == true), isEmpty);
    });
  }
}

/// The gateway readers a refusal of an earlier publication can reach.
enum _Reader {
  poll('poll'),
  addCodeCommit('add-code commit reader'),
  addCodeFrame('add-code frame reader');

  const _Reader(this.label);
  final String label;
}

/// Refuses one seal on a reader of its own while a sibling also lacks a
/// receipt, which is the case a bare refusal cannot attribute. The sibling
/// is innocent unless [refuseSibling] has the relay refuse it as well.
Future<
  ({
    List<String> logs,
    String refused,
    Map<String, dynamic> state,
    List<dynamic> outbox,
  })
>
_refuseAmongUnreceipted({
  required bool negotiated,
  _Reader reader = _Reader.poll,
  bool refuseSibling = false,
  Map<String, dynamic> Function(String id, String hash)? refusal,
}) async {
  final f = await runtimeTestFixture();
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
  final protocol = (await f.runtime.gateway('gw-vector')).transport.protocol;
  // The shared test mailbox does not model the add-code frame's own answer.
  f.mailbox
    ..namedRefusal = refusal
    ..unansweredFrames.add('add_code_put')
    ..dropOperation = 'actions';
  final transport = HermesE2eTransport(
    protocol: protocol,
    mailbox: f.mailbox,
    publishRefusal: negotiated,
  );
  final actor = HermesE2eGateway(
    transport: transport,
    mailbox: f.mailbox,
    apply: (_) async => null,
    requireCurrent: () {},
  );
  addTearDown(actor.close);
  Future<List<int>> send(String clientMessageId, String requestId) =>
      transport.enqueue('actions', {
        'type': 'send_text',
        'channelId': mailboxRoot,
        'conversationId': mailboxRoot,
        'clientMessageId': clientMessageId,
        'text': 'private-receipt-canary',
      }, requestId: requestId);
  final wire = await send(mailboxRoot, 'a' * 32);
  final refused = protocolMap(parseCanonical(wire))['header']['id'] as String;
  // The relay already holds this seal, so its retry meets the stream fence.
  await f.mailbox.publish(wire);
  f.mailbox.publicationErrors[refused] = 'idempotency_conflict';
  final sibling = await send(mailboxGeneration, 'b' * 32);
  if (refuseSibling) {
    final id = protocolMap(parseCanonical(sibling))['header']['id'] as String;
    f.mailbox.publicationErrors[id] = 'idempotency_conflict';
  }
  await transport.flush();
  // No reader owns a request, so every outcome reaches it as a lost reader.
  await expectLater(switch (reader) {
    _Reader.poll => actor.poll(),
    _Reader.addCodeCommit => actor.flushAddCodeCommit('cc' * 16),
    _Reader.addCodeFrame => actor.addCodeFrame({'type': 'add_code_put'}),
  }, throwsFormatException);
  final state = await protocol.store.readSnapshot();
  return (
    logs: logs,
    refused: refused,
    state: state,
    outbox: state['outbox'] as List,
  );
}

class _IdleTimer implements Timer {
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}
