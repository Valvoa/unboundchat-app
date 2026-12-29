// SPDX-License-Identifier: MIT
import '../../../support/e2e_controller_fixture.dart';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/mailbox_auth.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_device_port.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_devices.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../support/add_code_app_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AddCodeAppHarness h;
  late List<String> logs;
  late String target;
  setUp(() async {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    h = AddCodeAppHarness();
    await h.init();
    await h.comparing();
    await h.confirmB();
    await h.a.match();
    await h.b.check();
    target = (await h.joining())['device']['id'] as String;
  });
  tearDown(() async {
    await h.close();
    AppLogger.instance.clearSessionSink();
  });

  HermesE2eDevices manager(HermesE2eDevicePort port) => HermesE2eDevices(
    store: h.ownerStore,
    keys: h.ownerKeys,
    gateway: () async => port,
    commitAndReconnect: h.devices.commitAndReconnect,
  );

  test(
    'concurrent removals of one endpoint share the reserved action',
    () async {
      final results = await Future.wait([
        manager(h).revoke(target),
        manager(h).revoke(target),
      ]);
      expect(results, everyElement(E2eDeviceChange.applied));
      expect(
        (await h.call('inspect'))['list']['body']['devices'],
        hasLength(1),
      );
      expect((await h.ownerStore.readSnapshot())['deviceChange'], isNull);
    },
  );

  test('revoke retries an authenticated prepare revision refusal', () async {
    var prepares = 0;
    final actions = manager(
      _Port((operation, body) async {
        if (operation == 'membership_prepare' && ++prepares == 1) {
          throw HermesE2eRemoteRefusal(
            'revision_conflict',
            operation: operation,
            requestId: hex(randomBytes(16)),
          );
        }
        return h.request(operation, body);
      }),
    );
    expect(await actions.revoke(target), E2eDeviceChange.applied);
    expect(prepares, 2);
    expect((await h.ownerStore.readSnapshot())['deviceChange'], isNull);
    expect(logs.join(), contains('state=revoke_retry'));
    expect(logs.join(), contains('reason=revision_conflict'));
  });

  test(
    'revoke retries stale epoch authentication before saving a candidate',
    () async {
      var opens = 0;
      final actions = HermesE2eDevices(
        store: h.ownerStore,
        keys: h.ownerKeys,
        gateway: () async {
          if (++opens == 1) {
            expect(
              (await h.ownerStore.readSnapshot())['deviceChange']?['candidate'],
              isNull,
            );
            throw MailboxAuthException('stale_epoch');
          }
          return h;
        },
        commitAndReconnect: h.devices.commitAndReconnect,
      );
      expect(await actions.revoke(target), E2eDeviceChange.applied);
      expect(opens, greaterThanOrEqualTo(2));
      expect((await h.ownerStore.readSnapshot())['deviceChange'], isNull);
      expect(
        logs,
        contains(
          allOf(
            contains('stage=membership_replan'),
            contains('state=revoke_retry'),
            contains('errorRuntimeType=ApplicationError'),
            contains('errorCode=hermes_mailbox_auth_rejected'),
          ),
        ),
      );
    },
  );

  test('prepare refusal reconciles the winning signed removal', () async {
    var prepares = 0;
    final actions = manager(
      _Port((operation, body) async {
        if (operation == 'membership_prepare' && ++prepares == 1) {
          // A different owner operation wins after this caller read its pins.
          await h.ownerStore.transaction((s) async => s.remove('deviceChange'));
          expect(await h.devices.revoke(target), E2eDeviceChange.applied);
          throw HermesE2eRemoteRefusal(
            'revision_conflict',
            operation: operation,
            requestId: hex(randomBytes(16)),
          );
        }
        return h.request(operation, body);
      }),
    );
    expect(await actions.revoke(target), E2eDeviceChange.applied);
    expect(prepares, 1);
    final state = await h.ownerStore.readSnapshot();
    expect(state['membershipConfirmed'], state['listHash']);
    expect(state['list']['body']['devices'], hasLength(1));
  });

  test(
    'survivor proposal wait resumes the same plan until confirmed',
    () async {
      var proposals = 0;
      final actions = manager(
        _Port((operation, body) async {
          final reply = await h.request(operation, body);
          if (operation == 'key_proposal' && ++proposals == 1) {
            return {...reply, 'proposals': <Object?>[]};
          }
          return reply;
        }),
      );
      expect(await actions.revoke(target), E2eDeviceChange.applied);
      expect(proposals, 2);
      expect(logs.join(), contains('state=revoke_waiting'));
    },
  );

  testWidgets(
    'silent survivor reaches the deadline and identifies the blocker',
    (tester) async {
      late Completer<void> waiting;
      final scheduler = Zone.current;
      // Keep IPC/crypto real, but advance the deadline only after the first
      // proposal wait has persisted its blocker evidence. A day keeps the real
      // Stopwatch fence beyond the test timeout, as in the lost-reply test.
      const deadline = Duration(days: 1);
      const pollInterval = Duration(milliseconds: 250);
      final timers = ZoneSpecification(
        createTimer: (self, parent, zone, delay, callback) {
          if (delay == deadline || delay == pollInterval) {
            final timer = scheduler.createTimer(delay, callback);
            if (delay == pollInterval && !waiting.isCompleted) {
              waiting.complete();
            }
            return timer;
          }
          return parent.createTimer(zone, delay, callback);
        },
      );
      final actions = HermesE2eDevices(
        store: h.ownerStore,
        keys: h.ownerKeys,
        revokeDeadline: deadline,
        gateway: () async => _Port((operation, body) async {
          final reply = await h.request(operation, body);
          return operation == 'key_proposal'
              ? {...reply, 'proposals': <Object?>[]}
              : reply;
        }),
        commitAndReconnect: (_) async => fail('silent survivors cannot commit'),
      );
      final controllerFixture =
          E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
            () => E2eDevicesController((ref) => actions),
          );
      final controller = controllerFixture.notifier;

      late Future<void> outcome;
      await tester.runAsync(() async {
        // Complete the signal in the real zone so awaiting it needs no pump.
        waiting = Completer<void>();
        outcome = runZoned(
          () => controller.revoke(target),
          zoneSpecification: timers,
        );
        // Match the harness's 10-second IPC bound; a missing wait event must
        // fail instead of hanging, without racing a 300-ms setup deadline.
        await waiting.future.timeout(const Duration(seconds: 10));
        expect(logs.join(), contains('state=survivor_waiting'));
        final state = await h.ownerStore.readSnapshot();
        expect(state['deviceChange']['missingProposals'], isNotEmpty);
      });
      await tester.pump(deadline);
      await tester.runAsync(() async {
        await outcome.timeout(const Duration(seconds: 10));
        // Future.timeout leaves the poll alive. Drain its fenced continuation
        // before the harness is closed.
        await Future<void>.delayed(Duration.zero);
      });
      expect(controller.unavailable, isTrue);
      expect(controller.result, E2eDeviceChange.unknown);
      expect(logs.join(), contains('state=survivor_silent'));
      expect(logs.join(), contains('endpoint='));
      expect(logs.join(), contains('api.hermes_connect.timed_out'));
    },
  );

  testWidgets(
    'a lost commit reply never starts a different membership mutation',
    (tester) async {
      var commits = 0, prepares = 0;
      final polling = StreamController<void>();
      final polls = StreamIterator(polling.stream);
      addTearDown(() async {
        await polls.cancel();
        await polling.close();
      });
      final scheduler = Zone.current;
      // Only pump() advances the revoke deadline and observation polls. Keep
      // IPC real, and keep the real Stopwatch fence outside the test's own
      // safety timeout so host load cannot expire it before the commit.
      const deadline = Duration(days: 1);
      const pollInterval = Duration(milliseconds: 250);
      final timers = ZoneSpecification(
        createTimer: (self, parent, zone, delay, callback) {
          if (delay == deadline || delay == pollInterval) {
            final timer = scheduler.createTimer(delay, callback);
            if (delay == pollInterval) polling.add(null);
            return timer;
          }
          return parent.createTimer(zone, delay, callback);
        },
      );
      h.loseCommit = true;
      final actions = HermesE2eDevices(
        store: h.ownerStore,
        keys: h.ownerKeys,
        revokeDeadline: deadline,
        gateway: () async => _Port((operation, body) async {
          if (operation == 'membership_prepare') prepares++;
          return h.request(operation, body);
        }),
        commitAndReconnect: (body) async {
          commits++;
          await h.devices.commitAndReconnect(body);
        },
      );
      late Future<void> outcome;
      await tester.runAsync(() async {
        outcome = runZoned(
          () => expectLater(
            actions.revoke(target),
            throwsA(isA<TimeoutException>()),
          ),
          zoneSpecification: timers,
        );
        expect(await polls.moveNext(), isTrue);
      });
      // Drive several unsuccessful observations: none may prepare or publish
      // another candidate while the authenticated outcome remains unknown.
      for (var attempt = 0; attempt < 3; attempt++) {
        await tester.pump(pollInterval);
        await tester.runAsync(() async {
          expect(await polls.moveNext(), isTrue);
        });
      }
      await tester.pump(deadline);
      await tester.runAsync(() async {
        await outcome;
        expect(await polls.moveNext(), isTrue);
      });
      // Future.timeout does not cancel work. Release its pending observation
      // and drain the current() fence's microtasks before inspecting or teardown.
      await tester.pump(pollInterval);
      await tester.runAsync(() async {
        await Future<void>.delayed(Duration.zero);
        expect(commits, 1);
        expect(prepares, 1);
        final state = await h.ownerStore.readSnapshot();
        expect(state['deviceChange']['candidate'], isNotNull);
        expect(
          state['membershipConfirmed'],
          isNot(
            hex(await sha256(canonical(state['deviceChange']['candidate']))),
          ),
        );
        expect(logs.join(), contains('state=membership_unknown'));
        expect(logs.join(), contains('state=revoke_confirming'));
      });
    },
  );

  test(
    'lost commit waits for authenticated late confirmation without republishing',
    () async {
      var commits = 0;
      Future<void>? confirmation;
      addTearDown(() async => await confirmation);
      final actions = HermesE2eDevices(
        store: h.ownerStore,
        keys: h.ownerKeys,
        revokeDeadline: const Duration(seconds: 3),
        gateway: () async => h,
        commitAndReconnect: (body) async {
          commits++;
          final result = await h.call('commit', body);
          confirmation = () async {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            final client = await h.ownerClient();
            await client.installList(
              protocolMap(result['list']),
              result['list']['body']['owner_key'],
            );
            final snapshot = await h.call('snapshot');
            for (final wire in snapshot['envelopes']) {
              await client.receive(canonical(wire));
            }
          }();
          throw TimeoutException('lost_revoke_response');
        },
      );
      expect(await actions.revoke(target), E2eDeviceChange.applied);
      expect(commits, 1);
      final state = await h.ownerStore.readSnapshot();
      expect(state['membershipConfirmed'], state['listHash']);
      expect(state['deviceChange'], isNull);
      expect(logs.join(), contains('state=revoke_confirming'));
      expect(logs.join(), contains('state=membership_reconciled'));
    },
  );

  test(
    'failed gateway recovery still observes the authenticated commit',
    () async {
      var commits = 0;
      Future<void>? confirmation;
      addTearDown(() async => await confirmation);
      final actions = HermesE2eDevices(
        store: h.ownerStore,
        keys: h.ownerKeys,
        revokeDeadline: const Duration(seconds: 3),
        gateway: () async {
          if (commits > 0) throw StateError('closed_reader');
          return h;
        },
        commitAndReconnect: (body) async {
          commits++;
          final result = await h.call('commit', body);
          confirmation = () async {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            final client = await h.ownerClient();
            await client.installList(
              protocolMap(result['list']),
              result['list']['body']['owner_key'],
            );
            final snapshot = await h.call('snapshot');
            for (final wire in snapshot['envelopes']) {
              await client.receive(canonical(wire));
            }
          }();
          throw const FormatException('revision_conflict');
        },
      );
      expect(await actions.revoke(target), E2eDeviceChange.applied);
      expect(commits, 1);
      expect(logs.join(), contains('state=revoke_confirming'));
      expect(logs.join(), contains('state=membership_observation_unknown'));
      expect(logs.join(), contains('errorCode='));
    },
  );

  test(
    'a pinned candidate retains its staged key until authenticated activation',
    () async {
      var commits = 0;
      final actions = HermesE2eDevices(
        store: h.ownerStore,
        keys: h.ownerKeys,
        revokeDeadline: const Duration(seconds: 1),
        gateway: () async => h,
        commitAndReconnect: (body) async {
          commits++;
          final result = await h.call('commit', body);
          await h.ownerStore.transaction(
            (s) => pinDeviceList(s, protocolMap(result['list']), s['owner']),
          );
          throw TimeoutException('lost_revoke_response');
        },
      );
      for (var attempt = 0; attempt < 2; attempt++) {
        await expectLater(
          actions.revoke(target),
          throwsA(isA<TimeoutException>()),
        );
      }
      expect((await h.ownerKeys.store.readSnapshot())['staged'], isNotNull);
      final client = await h.ownerClient();
      final snapshot = await h.call('snapshot');
      for (final wire in snapshot['envelopes']) {
        await client.receive(canonical(wire));
      }
      expect(await actions.revoke(target), E2eDeviceChange.applied);
      expect(commits, 1);
      expect(logs.join(), contains('state=membership_reconciled'));
    },
  );

  testWidgets('deadline fences a late prepare before it can stage or commit', (
    tester,
  ) async {
    late Completer<void> entered, release, planSaved;
    var proposals = 0, commits = 0;
    final scheduler = Zone.current;
    // Only pump() expires the revoke deadline, after prepare is held, so host
    // load cannot fence the revoke before it reaches prepare. A day keeps the
    // real Stopwatch fence beyond the test timeout, as in the tests above.
    const deadline = Duration(days: 1);
    final timers = ZoneSpecification(
      createTimer: (self, parent, zone, delay, callback) => delay == deadline
          ? scheduler.createTimer(delay, callback)
          : parent.createTimer(zone, delay, callback),
    );
    final actions = HermesE2eDevices(
      store: h.ownerStore,
      keys: h.ownerKeys,
      revokeDeadline: deadline,
      gateway: () async => _Port((operation, body) async {
        if (operation == 'membership_prepare') {
          entered.complete();
          await release.future;
        }
        if (operation == 'key_proposal') proposals++;
        return h.request(operation, body);
      }),
      commitAndReconnect: (_) async {
        commits++;
      },
    );
    late Future<void> outcome;
    await tester.runAsync(() async {
      // Complete the signals in the real zone so awaiting them needs no pump.
      entered = Completer<void>();
      release = Completer<void>();
      planSaved = Completer<void>();
      outcome = runZoned(
        () => expectLater(
          actions.revoke(target),
          throwsA(isA<TimeoutException>()),
        ),
        zoneSpecification: timers,
      );
      // Match the harness's 10-second IPC bound; a revoke that never
      // reaches prepare must fail instead of hanging.
      await entered.future.timeout(const Duration(seconds: 10));
    });
    await tester.pump(deadline);
    await tester.runAsync(() async {
      await outcome.timeout(const Duration(seconds: 10));
      // The late reply's plan save is the last step before the staging
      // fence. Observe it instead of guessing how long the reply takes.
      AppLogger.instance.installSessionSink((line) {
        logs.add(line);
        if (line.contains('event=add_auto.plan.ok') && !planSaved.isCompleted) {
          planSaved.complete();
        }
      });
      release.complete();
      await planSaved.future.timeout(const Duration(seconds: 10));
      // The fence check follows the save without I/O. Drain it, then queue
      // behind any staging transaction a missing fence would have started.
      await Future<void>.delayed(Duration.zero);
      await h.ownerStore.transaction((_) async {});
      expect(proposals, 0);
      final intent = (await h.ownerStore.readSnapshot())['deviceChange'];
      expect(intent['planId'], isNotNull);
      expect(
        intent['previous'],
        (await h.ownerStore.readSnapshot())['listHash'],
      );
      expect(commits, 0);
      expect((await h.ownerKeys.store.readSnapshot())['staged'], isNull);
      expect(logs.join(), contains('api.hermes_connect.timed_out'));
      expect(logs.join(), contains('stage=membership_revoke'));
    });
  });

  for (final knownPlan in [false, true]) {
    test(
      'revoke cancels an abandoned add before rotating (plan=$knownPlan)',
      () async {
        final state = await h.ownerStore.readSnapshot();
        final plan = '12' * 16, action = '34' * 16;
        await h.ownerKeys.proposeRotation(
          plan,
          (state['list']['body']['epoch'] as int) + 1,
          state['listHash'] as String,
        );
        await h.ownerStore.transaction((s) async {
          s['normalProposal'] = plan;
          s['deviceChange'] = {
            'endpoint': null,
            'pairId': '56' * 16,
            'actionId': action,
            'previous': s['listHash'],
            'epoch': s['list']['body']['epoch'],
            if (knownPlan) 'planId': plan,
          };
        });
        var cancellations = 0;
        final actions = manager(
          _Port((operation, body) async {
            if (operation == 'membership_cancel') {
              cancellations++;
              expect(body['plan_id'], knownPlan ? plan : action);
              expect(body['clientActionId'], action);
              return {
                'plan_id': plan,
                'clientActionId': action,
                'previous': state['listHash'],
                'next_epoch': (state['list']['body']['epoch'] as int) + 1,
                'remove': <Object?>[],
                'added': null,
                'proposals': <Object?>[],
                'candidate_hash': null,
              };
            }
            return h.request(operation, body);
          }),
        );
        expect(await actions.revoke(target), E2eDeviceChange.applied);
        expect(cancellations, 1);
        expect((await h.ownerStore.readSnapshot())['deviceChange'], isNull);
        expect(logs.join(), contains('state=revoke_add_cancelled'));
      },
    );
  }

  test('revision retries stop and preserve an honest error outcome', () async {
    var prepares = 0;
    final controllerFixture =
        E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
          () => E2eDevicesController(
            (ref) => manager(
              _Port((operation, body) async {
                if (operation == 'membership_prepare') {
                  prepares++;
                  throw HermesE2eRemoteRefusal(
                    'revision_conflict',
                    operation: operation,
                    requestId: hex(randomBytes(16)),
                  );
                }
                return h.request(operation, body);
              }),
            ),
          ),
        );
    final controller = controllerFixture.notifier;

    await controller.revoke(target);
    expect(prepares, 3);
    expect(controller.unavailable, isTrue);
    expect(controller.result, E2eDeviceChange.unknown);
    expect(logs.join(), contains('state=revoke_unknown'));
    expect(logs.join(), contains('reason=revision_conflict'));
  });
}

class _Port implements HermesE2eDevicePort {
  _Port(this.send);
  final Future<Map<String, dynamic>> Function(String, Map<String, dynamic>)
  send;
  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body,
  ) => send(operation, body);
  @override
  Future<Map<String, dynamic>> pairOffer(
    String actionId, {
    Map<String, dynamic>? codeRequest,
  }) async => throw StateError('No offers during revocation');
}
