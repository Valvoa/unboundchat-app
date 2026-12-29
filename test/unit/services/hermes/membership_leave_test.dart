// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/e2e/e2e_departure.dart';
import 'package:unboundchat/services/e2e/e2e_binding_removal.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:flutter/foundation.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final acceptedBeforeTimeout in [false, true]) {
    test(
      'blind departure retries exact leave after ${acceptedBeforeTimeout ? 'accepted response lost' : 'timeout before acceptance'}',
      () async {
        final f = await runtimeTestFixture(deviceIndex: 1);
        addTearDown(() async {
          await f.runtime.close();
          await f.db.close();
        });
        const identity = LocalDataIdentity.guest();
        final state = SecureProtocolStore(
          identity: identity,
          binding: 'gw-vector',
          requireCurrent: () {},
        );
        await state.transaction((s) async {
          s['appScope'] = mailboxScope;
          s['membershipLeaveSupported'] = true;
          s['privateContentCanary'] = 'PRIVATE-CONTENT';
        });
        final journal = SecureProtocolStore.departures(
          identity: identity,
          requireCurrent: () {},
        );
        final registry = HermesE2eGatewayStore(
          identity: identity,
          requireCurrent: () {},
        );
        var clock = DateTime.now().millisecondsSinceEpoch;
        final mailbox = _BlindDepartureMailbox(f.mailbox.connector)
          ..accept = acceptedBeforeTimeout;
        E2eDeparture owner() => E2eDeparture(
          journal: journal,
          storeFor: (_) => state,
          now: () => clock,
          deadline: const Duration(milliseconds: 20),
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
          eraseLocal: registry.removeBinding,
        );
        final departure = owner();
        addTearDown(departure.close);
        final removal = E2eBindingRemoval(
          store: registry,
          departure: departure,
          requireCurrent: () {},
          stopBinding: f.runtime.stopBinding,
          clearPushTarget: (_) async {},
          publishRemoval: () async {},
        );
        await removal.removeBinding('gw-vector');
        await departure.settled;
        expect((await state.readRecord()).state, ProtocolRecordState.retired);
        expect(
          (await state.related(ProtocolRecord.authority).readRecord()).state,
          ProtocolRecordState.retired,
        );
        expect((await journal.readSnapshot())['rows'], isNotEmpty);
        expect(
          jsonEncode(await journal.readSnapshot()),
          isNot(contains('PRIVATE-CONTENT')),
        );
        final first = mailbox.wires.single;
        departure.close();
        clock += const Duration(minutes: 1).inMilliseconds;
        mailbox.accept = true;
        final restarted = owner();
        addTearDown(restarted.close);
        await restarted.resume();
        await restarted.settled;
        expect(mailbox.wires, hasLength(2));
        expect(mailbox.wires.last, first);
        expect(mailbox.leaves, hasLength(1));
        expect(mailbox.operations.toSet(), {'membership_leave'});
        expect(mailbox.fetches, 0);
        // Connector replay admission dispatches the same wire at most once.
        // Its real MembershipManager additionally upserts leave by sender.
        expect(mailbox.dispatched, 1);
      },
    );
  }

  test(
    'discarded content outbox is never sent and leave fills the next sequence',
    () async {
      final f = await runtimeTestFixture(deviceIndex: 1);
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      const identity = LocalDataIdentity.guest();
      final state = SecureProtocolStore(
        identity: identity,
        binding: 'gw-vector',
        requireCurrent: () {},
      );
      await state.transaction((s) async {
        s['appScope'] = mailboxScope;
        s['membershipLeaveSupported'] = true;
      });
      final keys = BindingKeys(state.related(ProtocolRecord.authority));
      final device = await keys.publicDevice();
      final protocol = ProtocolClient(
        store: state,
        endpoint: device['id'],
        recipientKey: await keys.recipient(),
        sign: keys.sign,
        validatePayload: (_, _) {},
      );
      final oldWire = await protocol.queue({
        'kind': 'app_v3',
        'operation': 'actions',
        'request_id': 'ab' * 16,
        'scope': mailboxScope,
        'body': {'text': 'QUEUED_PRIVATE_ACTION'},
        'preview': null,
      }, now: DateTime.now().millisecondsSinceEpoch);
      final journal = SecureProtocolStore.departures(
        identity: identity,
        requireCurrent: () {},
      );
      final registry = HermesE2eGatewayStore(
        identity: identity,
        requireCurrent: () {},
      );
      final mailbox = _BlindDepartureMailbox(f.mailbox.connector)
        ..accept = true;
      final pending = E2eDeparture(
        journal: journal,
        storeFor: (_) => state,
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
              final proof = await sign([1, 2, 3]);
              expect(
                await verifySignature(device['sign_key'], [
                  1,
                  2,
                  3,
                ], hex(proof.bytes)),
                isTrue,
              );
              return mailbox;
            },
        eraseLocal: registry.removeBinding,
      );
      addTearDown(pending.close);
      await pending.prepare(
        'gw-vector',
        protocolMap((await registry.gateways())['gw-vector']),
      );
      await registry.removeBinding('gw-vector');
      await pending.locallyErased('gw-vector');
      await pending.settled;
      expect(mailbox.wires, hasLength(1));
      expect(mailbox.wires.single, isNot(oldWire));
      expect(mailbox.operations, ['membership_leave']);
      final envelope = protocolMap(parseCanonical(mailbox.wires.single));
      final connectorState = await f.mailbox.connector.store.readSnapshot();
      final payload = protocolMap(
        await openEnvelope(
          envelope,
          f.mailbox.connector.endpoint,
          f.mailbox.connector.recipientKey,
          protocolMap(connectorState['list']),
        ),
      );
      expect(payload['operation'], 'membership_leave');
      expect(envelope['header']['seq'], 1);
      // The blind transport loses the receipt. Keep exact retry authority until
      // removal is observed or the bounded journal lifetime expires.
      expect((await journal.readSnapshot())['rows'], isNotEmpty);
    },
  );

  for (final overBudget in [false, true]) {
    test(
      overBudget
          ? 'leave beyond the total budget stays unknown after late acceptance'
          : 'leave accepts acknowledgement beyond three seconds',
      () async {
        final f = await runtimeTestFixture(deviceIndex: 1);
        final mailbox = _LeaveMailbox(f.mailbox.connector);
        mailbox.envelopes.addAll(f.mailbox.envelopes);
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
              }) async => mailbox,
        );
        addTearDown(() async {
          await runtime.close();
          await f.runtime.close();
          await f.db.close();
        });
        await runtime.start(runtimeTestRoutes);
        mailbox.negotiateDelay = overBudget
            ? const Duration(milliseconds: 3500)
            : Duration.zero;
        mailbox.leaveDelay = overBudget
            ? const Duration(seconds: 6)
            : const Duration(milliseconds: 3500);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final watch = Stopwatch()..start();
        if (overBudget) {
          await expectLater(
            runtime.requestMembershipLeave('gw-vector'),
            throwsA(isA<TimeoutException>()),
          );
          expect(watch.elapsed, lessThan(const Duration(seconds: 8)));
          debugPrint(
            'LEAVE negotiationMs=3500 connectorAckMs=6000 '
            'totalMs=${watch.elapsedMilliseconds} outcome=unknown',
          );
          expect(
            logs,
            contains(
              allOf(
                contains('stage=leave_submit'),
                contains('state=unknown'),
                contains('errorRuntimeType=TimeoutException'),
                contains('errorCode='),
              ),
            ),
          );
          await mailbox.leaveSettled.future;
          expect(
            (await mailbox.connector.store
                .readSnapshot())['testAcceptedLeaves'],
            isNotEmpty,
          );
          expect(
            logs,
            isNot(
              contains(
                allOf(
                  contains('stage=leave_submit'),
                  contains('state=accepted'),
                ),
              ),
            ),
          );
        } else {
          expect(await runtime.requestMembershipLeave('gw-vector'), 'accepted');
          debugPrint(
            'LEAVE negotiationMs=0 connectorAckMs=3500 '
            'totalMs=${watch.elapsedMilliseconds}',
          );
          expect(watch.elapsed, lessThan(const Duration(seconds: 8)));
          expect(logs.join(), contains('stage=leave_submit'));
          expect(logs.join(), contains('state=accepted'));
          expect(logs.join(), isNot(contains('state=unknown')));
        }
      },
    );
  }
  test(
    'delayed negotiation submits a durable accepted leave without an owner session',
    () async {
      final f = await runtimeTestFixture(deviceIndex: 1);
      final mailbox = _LeaveMailbox(f.mailbox.connector);
      mailbox.envelopes.addAll(f.mailbox.envelopes);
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
            }) async => mailbox,
      );
      addTearDown(() async {
        await runtime.close();
        await f.runtime.close();
        await f.db.close();
      });
      await runtime.start(runtimeTestRoutes);
      mailbox.negotiateDelay = const Duration(milliseconds: 3500);
      expect(await runtime.requestMembershipLeave('gw-vector'), 'accepted');
      final accepted = (await mailbox.connector.store
          .readSnapshot())['testAcceptedLeaves'];
      expect(accepted, isNotEmpty);
      await runtime.close();
      expect(
        (await mailbox.connector.store.readSnapshot())['testAcceptedLeaves'],
        accepted,
      );
      expect(
        mailbox.requests.where((p) => p['operation'] == 'membership_leave'),
        hasLength(1),
      );
    },
  );

  test(
    'capability absent sends no leave; a non-owner still erases locally',
    () async {
      final f = await runtimeTestFixture(deviceIndex: 1);
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await f.runtime.start(runtimeTestRoutes);
      expect(
        await f.runtime.requestMembershipLeave('gw-vector'),
        'unsupported',
      );
      expect(
        f.mailbox.requests.where((p) => p['operation'] == 'membership_leave'),
        isEmpty,
      );
      expect(f.mailbox.acceptedExtensions, contains('membership_leave_v1'));
      expect(logs.join(), contains('stage=membership_leave supported=false'));
    },
  );
  test(
    'authenticated leave notices survive delivery and do not vanish on idle polls',
    () async {
      final f = await runtimeTestFixture(deviceIndex: 1);
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final endpoint = actor.transport.protocol.endpoint;
      for (var hint = 1; hint <= 2; hint++) {
        await f.mailbox.reply('membership_leave_notice', {
          'endpoint': endpoint,
        });
        await actor.poll();
        final state = await actor.transport.protocol.store.readSnapshot();
        expect(state['membershipLeavesPending'], isTrue);
        expect(state['membershipLeaveHint'], hint);
      }
      await actor.poll();
      expect(
        (await actor.transport.protocol.store
            .readSnapshot())['membershipLeaveHint'],
        2,
      );
      expect(logs.join(), contains('stage=membership_leave state=observed'));
      expect(logs.join(), isNot(contains(endpoint)));
    },
  );
  test(
    'automatic leave refusal logs its outcome and releases the tick',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      final fixture = protocolMap(
        jsonDecode(
          File('test/fixtures/protocol/e2e-v1.json').readAsStringSync(),
        ),
      );
      await actor.transport.protocol.keys!.store.transaction((s) async {
        s['ownerSeed'] = base64Encode(unhex(fixture['keys']['owner_seed']));
      });
      actor.membershipLeaveSupported = true;
      actor.membershipLeavesChecked = false;
      f.mailbox.dropOperation = 'membership_leaves';
      f.mailbox.operationRefusals['membership_prepare'] = 'forbidden';
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final ticking = f.runtime.tick();
      final bound = Stopwatch()..start();
      while (!f.mailbox.requests.any(
        (p) => p['operation'] == 'membership_leaves',
      )) {
        if (bound.elapsed > const Duration(seconds: 3)) {
          fail('leave query missing');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final request = f.mailbox.requests.lastWhere(
        (p) => p['operation'] == 'membership_leaves',
      );
      await f.mailbox.reply('membership_leaves_result', {
        'endpoints': [fixture['list']['body']['devices'][1]['id']],
      }, requestId: request['request_id'] as String);
      await ticking;
      await f.runtime.close();
      expect(
        logs,
        contains(
          allOf(
            contains('stage=membership_leave'),
            contains('errorRuntimeType='),
            contains('errorCode='),
            contains('reason='),
          ),
        ),
      );
      expect(logs.join(), contains('state=owner_removal_started'));
    },
  );
}

class _LeaveMailbox extends RuntimeTestMailbox {
  _LeaveMailbox(super.connector);
  Duration negotiateDelay = Duration.zero;
  Duration leaveDelay = Duration.zero;
  final leaveSettled = Completer<void>();
  @override
  Future<void> reply(
    String operation,
    Map<String, dynamic> body, {
    String? requestId,
    bool unsolicited = false,
  }) => super.reply(
    operation,
    operation == 'protocol_result'
        ? {
            ...body,
            'capabilities': [
              ...body['capabilities'] as List,
              'membership_leave_v1',
            ],
          }
        : body,
    requestId: requestId,
    unsolicited: unsolicited,
  );

  @override
  Future<void> publish(List<int> wire) async {
    final state = await connector.store.readSnapshot();
    final envelope = protocolMap(parseCanonical(wire));
    final p = protocolMap(
      await openEnvelope(
        envelope,
        connector.endpoint,
        connector.recipientKey,
        protocolMap(state['list']),
      ),
    );
    if (p['operation'] == 'protocol' &&
        !published.containsKey(envelope['header']['id'])) {
      await Future<void>.delayed(negotiateDelay);
    }
    if (p['operation'] != 'membership_leave') return super.publish(wire);
    final received = await connector.receive(wire);
    if (received == null) return;
    await Future<void>.delayed(leaveDelay);
    requests.add(received);
    await connector.store.transaction((s) async {
      s['testAcceptedLeaves'] = [p['body']['endpoint']];
    });
    await reply(
      'membership_leave_result',
      protocolMap(p['body']),
      requestId: p['request_id'] as String,
    );
    if (!leaveSettled.isCompleted) leaveSettled.complete();
  }
}

class _BlindDepartureMailbox extends RuntimeTestMailbox {
  _BlindDepartureMailbox(super.connector);
  bool accept = false;
  int fetches = 0, dispatched = 0;
  final wires = <List<int>>[];
  final operations = <String>[];
  final leaves = <String>{};
  @override
  Future<void> publish(List<int> wire) async {
    wires.add(List.of(wire));
    if (!accept) return;
    final p = await connector.receive(wire);
    if (p == null) return;
    dispatched++;
    operations.add(p['operation']);
    leaves.add(p['body']['endpoint']);
  }

  @override
  Future<Map<String, dynamic>> next() async =>
      throw TimeoutException('response lost');
  @override
  void send(Map<String, dynamic> frame) {
    fetches++;
    throw StateError('departure cannot fetch');
  }
}
