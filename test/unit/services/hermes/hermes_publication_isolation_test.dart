// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_transport.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'isolation attributes each candidate, then normal publication resumes',
    () async {
      final s = await _Scenario.start();
      addTearDown(s.close);
      final innocent = _id(
        await s.actor.transport.enqueue(
          'actions',
          _send(mailboxGeneration),
          requestId: mailboxGeneration.replaceAll('-', ''),
        ),
      );
      // The innocent seal goes out beside the refused retry, and neither is
      // receipted before the refusal arrives: nothing can be attributed.
      s.mailbox.publicationReceipts = false;
      await s.runtime.tick();
      s.mailbox.publicationReceipts = true;
      expect(
        s.logs.join(),
        contains('operation=mailbox_publication_mode state=single'),
      );
      expect(
        _isolated(await s.actor.transport.protocol.store.readSnapshot()),
        containsAll([s.refused, innocent]),
      );
      expect(
        (await s.db.select(s.db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.backoff,
      );

      s.advance();
      for (var tick = 0; tick < 6; tick++) {
        await s.runtime.tick();
      }
      final item = await s.db.select(s.db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.failed);
      expect(item.reasonCode, HermesOutboxReasonCode.remoteRejected);
      expect(
        s.logs.join(),
        contains('stage=mailbox_publication state=isolated_stored'),
      );
      expect(
        s.logs.join(),
        contains(
          'operation=mailbox_publication_mode state=normal count=0 '
          'reason=attributed',
        ),
      );
      final current = await s.runtime.gateway('gw-vector');
      final state = await current.transport.protocol.store.readSnapshot();
      expect(_isolated(state), isEmpty);
      expect(_conflicted(state), [s.refused]);

      // Normal publication again: one flush sends every new seal together.
      final before = s.mailbox.publicationAttempts.length;
      final third = _id(
        await current.transport.enqueue(
          'actions',
          _send('44444444-4444-4444-8444-444444444444'),
          requestId: 'c' * 32,
        ),
      );
      final fourth = _id(
        await current.transport.enqueue(
          'actions',
          _send('55555555-5555-4555-8555-555555555555'),
          requestId: 'd' * 32,
        ),
      );
      await current.transport.flush();
      expect(
        s.mailbox.publicationAttempts.skip(before),
        containsAll([third, fourth]),
      );
      expect(s.logs.join(), isNot(contains('private-isolation-canary')));
    },
  );

  test('a restart during isolation resumes it from the saved outbox', () async {
    final s = await _Scenario.start();
    addTearDown(s.close);
    final second = _id(
      await s.actor.transport.enqueue(
        'actions',
        _send(mailboxGeneration),
        requestId: mailboxGeneration.replaceAll('-', ''),
      ),
    );
    await s.admit(second);
    await s.runtime.tick();
    final saved = await s.actor.transport.protocol.store.readSnapshot();
    expect(_isolated(saved), unorderedEquals([s.refused, second]));
    expect(
      s.logs.join(),
      contains(
        'operation=mailbox_publication_mode state=single count=2 '
        'reason=refusal_unattributed',
      ),
    );

    await s.runtime.close();
    final published = s.mailbox.publicationAttempts.length;
    s.advance();
    final restarted = s.restart();
    await runZoned(
      () => restarted.start(runtimeTestRoutes),
      zoneSpecification: _idleTimers,
    );
    for (var tick = 0; tick < 6; tick++) {
      await restarted.tick();
    }
    expect(
      s.logs.join(),
      contains(
        'operation=mailbox_publication_mode state=single count=2 '
        'reason=resumed',
      ),
    );
    final item = await s.db.select(s.db.hermesOutboxItems).getSingle();
    expect(item.state, HermesOutboxState.failed);
    expect(item.reasonCode, HermesOutboxReasonCode.remoteRejected);
    expect(
      s.logs.join(),
      contains(
        'operation=mailbox_publication_mode state=normal count=0 '
        'reason=attributed',
      ),
    );
    final state = await (await restarted.gateway(
      'gw-vector',
    )).transport.protocol.store.readSnapshot();
    expect(_isolated(state), isEmpty);
    expect(_conflicted(state), unorderedEquals([s.refused, second]));
    // Each candidate went out alone exactly once and was then retired.
    final after = s.mailbox.publicationAttempts.skip(published).toList();
    expect(after.where((id) => id == s.refused), hasLength(1));
    expect(after.where((id) => id == second), hasLength(1));
    final retired = s.mailbox.publicationAttempts.length;
    await restarted.tick();
    expect(
      s.mailbox.publicationAttempts
          .skip(retired)
          .where((id) => id == s.refused || id == second),
      isEmpty,
    );
    expect(s.logs.join(), isNot(contains('private-isolation-canary')));
  });

  for (final live in [false, true]) {
    test('an unanswered candidate rejoins normal publication after its bound '
        '(${live ? 'live silent socket' : 'sockets lost'})', () async {
      SecureStorageReadCache.clearAll();
      FlutterSecureStorage.setMockInitialValues({});
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final protocol = await _appProtocol();
      final silent = _SilentMailbox();
      var clock = 0;
      HermesE2eTransport connect() => HermesE2eTransport(
        protocol: protocol,
        mailbox: silent,
        monotonicNow: () => clock,
      );
      final first = connect();
      final a = _id(
        await first.enqueue('actions', _send(mailboxRoot), requestId: 'a' * 32),
      );
      final b = _id(
        await first.enqueue(
          'actions',
          _send(mailboxGeneration),
          requestId: 'b' * 32,
        ),
      );
      await first.flush();
      expect(await first.retireRefusedPublication(), isNull);

      // Every isolated publication that gets no answer spends one try:
      // either its socket is lost, or a live socket waits one relay read.
      final socket = connect();
      Future<List<String>> attempt() async {
        silent.published.clear();
        final transport = live ? socket : connect();
        await transport.flush();
        // Just short of the bound, the candidate still counts as in flight.
        if (live) {
          clock +=
              HermesE2eTransport.isolatedPublicationWait.inMilliseconds - 1;
        }
        await transport.flush();
        clock += 1;
        return List.of(silent.published);
      }

      const limit = HermesE2eTransport.isolatedPublicationLimit;
      for (var tries = 1; tries <= limit; tries++) {
        expect(await attempt(), [a]);
        final saved = await protocol.store.readSnapshot();
        expect(
          (saved['outbox'] as List).singleWhere(
            (row) => row['id'] == a,
          )['mailboxIsolation'],
          tries,
        );
      }
      for (var tries = 1; tries <= limit; tries++) {
        expect(await attempt(), [b]);
      }
      expect(await attempt(), containsAll([a, b]));
      expect(
        logs.join(),
        contains(
          'event=api.hermes_connect.degraded stage=mailbox_publication '
          'state=isolation_exhausted count=1',
        ),
      );
      expect(
        logs.join(),
        contains(
          'operation=mailbox_publication_mode state=normal count=0 '
          'reason=exhausted',
        ),
      );
      final state = await protocol.store.readSnapshot();
      expect(_isolated(state), isEmpty);
      expect(_conflicted(state), isEmpty);
    });
  }

  test('isolation ends when the agent acknowledges its candidates', () async {
    SecureStorageReadCache.clearAll();
    FlutterSecureStorage.setMockInitialValues({});
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final protocol = await _appProtocol();
    final silent = _SilentMailbox();
    final first = HermesE2eTransport(protocol: protocol, mailbox: silent);
    final a = _id(
      await first.enqueue('actions', _send(mailboxRoot), requestId: 'a' * 32),
    );
    await first.enqueue(
      'actions',
      _send(mailboxGeneration),
      requestId: 'b' * 32,
    );
    await first.flush();
    expect(await first.retireRefusedPublication(), isNull);
    silent.published.clear();
    await HermesE2eTransport(protocol: protocol, mailbox: silent).flush();
    expect(silent.published, [a]);

    // An authenticated delivery ACK settles both seals; compaction drops
    // their rows, so no candidate is left to attribute.
    await protocol.store.transaction((state) async {
      final connector = state['list']['body']['connector']['id'] as String;
      state['acked'] = {
        connector: [
          for (final row in state['outbox'] as List) row['seq'] as int,
        ].reduce((x, y) => x > y ? x : y),
      };
    });
    expect((await protocol.store.readSnapshot())['outbox'], isEmpty);
    await HermesE2eTransport(protocol: protocol, mailbox: silent).flush();
    expect(
      logs.join(),
      contains(
        'operation=mailbox_publication_mode state=normal count=0 '
        'reason=acknowledged',
      ),
    );
    expect(
      (await protocol.store.readSnapshot()).containsKey('mailboxIsolating'),
      isFalse,
    );
  });
}

final _idleTimers = ZoneSpecification(
  createPeriodicTimer: (_, _, _, _, _) => _IdleTimer(),
);

Map<String, dynamic> _send(String clientMessageId) => {
  'type': 'send_text',
  'channelId': mailboxRoot,
  'conversationId': mailboxRoot,
  'clientMessageId': clientMessageId,
  'text': 'private-isolation-canary',
};

String _id(List<int> wire) =>
    protocolMap(parseCanonical(wire))['header']['id'] as String;

List<String> _isolated(Map<String, dynamic> state) => [
  for (final row in state['outbox'] as List)
    if (row['mailboxIsolation'] != null) row['id'] as String,
];

List<String> _conflicted(Map<String, dynamic> state) => [
  for (final row in state['outbox'] as List)
    if (row['mailboxConflict'] == true) row['id'] as String,
];

/// The expired-receipt setup: a queued send whose admitted seal is refused.
final class _Scenario {
  _Scenario._(this.runtime, this.mailbox, this.db, this._clock);

  final HermesE2eRuntime runtime;
  final RuntimeTestMailbox mailbox;
  final AppDatabase db;
  final logs = <String>[];
  late final HermesE2eGateway actor;
  late final String refused;
  final _Clock _clock;
  HermesE2eRuntime? _restarted;

  static Future<_Scenario> start() async {
    final clock = _Clock();
    final f = await runtimeTestFixture(
      publicationReceipts: true,
      now: () => clock.now,
      outboxElapsed: () => clock.elapsed,
    );
    final s = _Scenario._(f.runtime, f.mailbox, f.db, clock);
    AppLogger.instance.installSessionSink(s.logs.add);
    await runZoned(
      () => f.runtime.start(runtimeTestRoutes),
      zoneSpecification: _idleTimers,
    );
    final conversation = (await f.runtime.repository
        .findLatestE2eConversationId('gw-vector'))!;
    final queued = await f.runtime.repository.queueText(
      conversationId: conversation,
      text: 'private-isolation-canary',
    );
    s.actor = await f.runtime.gateway('gw-vector');
    s.refused = _id(
      await s.actor.transport.enqueue(
        'actions',
        _send(queued.clientMessageId),
        requestId: queued.clientMessageId.replaceAll('-', ''),
      ),
    );
    // The original seal was admitted, but no application receipt reached
    // the sender. Its retained outbox wire is retried by the real actor.
    f.mailbox.dropOperation = 'actions';
    await s.admit(s.refused);
    return s;
  }

  /// Publish once without a receipt, then refuse every later copy.
  Future<void> admit(String id) async {
    final state = await actor.transport.protocol.store.readSnapshot();
    final row = (state['outbox'] as List).singleWhere((r) => r['id'] == id);
    mailbox.publicationReceipts = false;
    await mailbox.publish(unhex(row['wire'] as String));
    mailbox.publicationReceipts = true;
    mailbox.publicationErrors[id] = 'idempotency_conflict';
  }

  void advance() {
    _clock.now = _clock.now.add(const Duration(minutes: 1));
    _clock.elapsed += const Duration(minutes: 1);
  }

  HermesE2eRuntime restart() {
    // The elapsed witness belongs to the database, so it spans the restart.
    return _restarted = HermesE2eRuntime(
      identity: const LocalDataIdentity.guest(),
      repository: DriftHermesMessengerRepository(db, now: () => _clock.now),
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
  }

  Future<void> close() async {
    AppLogger.instance.clearSessionSink();
    await _restarted?.close();
    await runtime.close();
    await db.close();
  }
}

final class _Clock {
  var now = DateTime.now();
  var elapsed = Duration.zero;
}

Future<ProtocolClient> _appProtocol() async {
  final fixture = protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  final list = protocolMap(fixture['list']);
  final device = fixture['keys']['devices'][0];
  final signing = await Ed25519().newKeyPairFromSeed(
    unhex(device['sign_seed']),
  );
  final store = SecureProtocolStore(
    identity: const LocalDataIdentity.guest(),
    binding: 'gw-vector',
    requireCurrent: () {},
  );
  final client = ProtocolClient(
    store: store,
    endpoint: device['id'],
    recipientKey: await HpkeRecipient.fromSeed(unhex(device['enc_seed'])),
    sign: (bytes) => Ed25519().sign(bytes, keyPair: signing),
    validatePayload: (_, _) {},
  );
  await client.installList(list, list['body']['owner_key']);
  await store.transaction((s) async {
    s['appScope'] = mailboxScope;
  });
  return client;
}

/// A relay socket that admits nothing and answers nothing.
final class _SilentMailbox implements HermesMailbox {
  final published = <String>[];
  @override
  Future<void> publish(List<int> envelope) async =>
      published.add(_id(envelope));
}

class _IdleTimer implements Timer {
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}
