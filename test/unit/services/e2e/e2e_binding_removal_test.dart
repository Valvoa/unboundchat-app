// SPDX-License-Identifier: MIT
import 'dart:io';
import 'package:unboundchat/services/e2e/e2e_departure.dart';
import 'package:unboundchat/services/e2e/e2e_binding_removal_mailbox.dart';
import 'package:unboundchat/services/e2e/protocol/mailbox_auth.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import '../../../helpers/hermes_runtime_fixture.dart';
import 'package:flutter/foundation.dart';
import 'package:unboundchat/features/e2e/application/agent_removal_controller.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/e2e/e2e_binding_removal_provider.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:drift/native.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/e2e_binding_removal.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const registry = 'unboundchat.guest.e2e_gateways_v1';
const identity = LocalDataIdentity.guest();
String record(String binding, String kind) =>
    'unboundchat.guest.e2e_v1.$binding.$kind';
Map<String, dynamic> route() => {
  'mode': 'e2e_v1',
  'url': 'wss://mailbox.example/e2e/v1',
  'routing': 'hosted',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FailingStorage storage;
  HermesE2eGatewayStore store() => HermesE2eGatewayStore(
    identity: identity,
    requireCurrent: () {},
    storage: storage,
  );
  setUp(() {
    storage = FailingStorage();
    FlutterSecureStorage.setMockInitialValues({
      registry: jsonEncode({'gw-one': route(), 'gw-two': route()}),
      for (final binding in ['gw-one', 'gw-two'])
        for (final kind in ['state', 'authority'])
          record(binding, kind): jsonEncode({'v': 1, 'private': binding}),
    });
  });

  group('signing-only departure', () {
    Future<
      ({
        E2eDeparture departure,
        SecureProtocolStore journal,
        SecureProtocolStore state,
        DepartureMailbox mailbox,
      })
    >
    setup({Object? refusal, String? frameCode}) async {
      final f = await runtimeTestFixture(deviceIndex: 1);
      await f.runtime.close();
      await f.db.close();
      final state = SecureProtocolStore(
        identity: identity,
        binding: 'gw-vector',
        storage: storage,
        requireCurrent: () {},
      );
      await state.transaction((s) async {
        s['appScope'] = mailboxScope;
        s['membershipLeaveSupported'] = true;
        s['inbox'] = <dynamic>[];
      });
      final journal = SecureProtocolStore.departures(
        identity: identity,
        storage: storage,
        requireCurrent: () {},
      );
      final mailbox = DepartureMailbox(frameCode);
      final departure = E2eDeparture(
        journal: journal,
        storeFor: (id) => SecureProtocolStore(
          identity: identity,
          binding: id,
          storage: storage,
          requireCurrent: () {},
        ),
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
              mailbox.connections++;
              if (refusal != null) throw refusal;
              return mailbox;
            },
        eraseLocal: store().removeBinding,
      );
      addTearDown(departure.close);
      return (
        departure: departure,
        journal: journal,
        state: state,
        mailbox: mailbox,
      );
    }

    Future<void> queueContent(SecureProtocolStore state, int count) async {
      final keys = BindingKeys(state.related(ProtocolRecord.authority));
      final device = await keys.publicDevice();
      final client = ProtocolClient(
        store: state,
        endpoint: device['id'],
        recipientKey: await keys.recipient(),
        sign: keys.sign,
        validatePayload: (_, _) {},
      );
      for (var i = 0; i < count; i++) {
        await client.queue({
          'kind': 'app_v3',
          'operation': 'command',
          'request_id': hex(randomBytes(16)),
          'scope': mailboxScope,
          'body': {'text': 'private-discarded-content-canary'},
          'preview': null,
        }, now: DateTime.now().millisecondsSinceEpoch);
      }
    }

    for (final scenario in [
      (0, 0, 0),
      (1, 0, 0),
      (3, 0, 0),
      (1, 1, 0),
      (3, 1, 0),
      (3, 3, 0),
      (5, 3, 2),
      (4, 4, 4),
    ]) {
      final (allocated, accepted, acknowledged) = scenario;
      test(
        'real relay delivers leave with allocated=$allocated accepted=$accepted acknowledged=$acknowledged',
        () async {
          final f = await setup();
          await queueContent(f.state, allocated);
          await f.state.transaction((s) async {
            final connector = s['list']['body']['connector']['id'];
            s['acked'] = {connector: acknowledged};
          });
          final snapshot = await f.state.readSnapshot();
          final authority = await f.state
              .related(ProtocolRecord.authority)
              .readSnapshot();
          final relay = RuleDepartureMailbox(
            protocolMap(snapshot['list']),
            authority['endpoint'],
            accepted,
          );
          final pending = E2eDeparture(
            journal: f.journal,
            storeFor: (_) => f.state,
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
                }) async => relay,
            eraseLocal: store().removeBinding,
          );
          addTearDown(pending.close);
          await pending.prepare('gw-vector', route());
          await store().removeBinding('gw-vector');
          await pending.locallyErased('gw-vector');
          await pending.settled;
          expect(relay.accepted, hasLength(1));
          expect(relay.accepted.single['header']['seq'], accepted + 1);
          final rows = protocolMap((await f.journal.readSnapshot())['rows']);
          expect(
            rows.values.single['payload']['operation'],
            'membership_leave',
          );
          expect(
            jsonEncode(rows),
            isNot(contains('private-discarded-content-canary')),
          );
        },
      );
    }

    for (final commitBeforeFailure in [false, true]) {
      test(
        'resealing write failure is recoverable committed=$commitBeforeFailure',
        () async {
          final f = await setup();
          await queueContent(f.state, 3);
          final snapshot = await f.state.readSnapshot();
          final authority = await f.state
              .related(ProtocolRecord.authority)
              .readSnapshot();
          final relay = RuleDepartureMailbox(
            protocolMap(snapshot['list']),
            authority['endpoint'],
            1,
          );
          var injected = false;
          relay.beforePublish = (_) async {
            if (!injected) {
              injected = true;
              storage.failAt = storage.writes + 1;
              storage.commitBeforeFailure = commitBeforeFailure;
            }
          };
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final pending = E2eDeparture(
            journal: f.journal,
            storeFor: (_) => f.state,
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
                }) async => relay,
            eraseLocal: store().removeBinding,
          );
          addTearDown(pending.close);
          await pending.prepare('gw-vector', route());
          await store().removeBinding('gw-vector');
          await pending.locallyErased('gw-vector');
          await pending.settled;
          expect(relay.accepted, isEmpty);
          expect(logs.join(), contains('stage=departure_retry'));
          expect(logs.join(), contains('api.e2e_binding_removal.degraded'));
          expect(logs.join(), isNot(contains('injected_storage_failure')));
          storage.failAt = null;
          await f.journal.transaction((s) async {
            for (final row in protocolMap(s['rows']).values) {
              row['next'] = 0;
            }
          });
          pending.kick();
          await pending.settled;
          expect(relay.accepted, hasLength(1));
          expect(relay.accepted.single['header']['seq'], 2);
        },
      );
    }

    test(
      'corrected leave survives lost Stored and restart with exact bytes',
      () async {
        final f = await setup();
        await queueContent(f.state, 3);
        final snapshot = await f.state.readSnapshot();
        final authority = await f.state
            .related(ProtocolRecord.authority)
            .readSnapshot();
        final relay = RuleDepartureMailbox(
          protocolMap(snapshot['list']),
          authority['endpoint'],
          1,
        )..dropStoredOnce = true;
        relay.beforePublish = (wire) async {
          final rows = protocolMap((await f.journal.readSnapshot())['rows']);
          expect(rows.values.single['wire'], hex(wire));
        };
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        E2eDeparture worker() => E2eDeparture(
          journal: f.journal,
          storeFor: (_) => f.state,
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
              }) async => relay,
          eraseLocal: store().removeBinding,
        );
        final first = worker();
        addTearDown(first.close);
        await first.prepare('gw-vector', route());
        await store().removeBinding('gw-vector');
        await first.locallyErased('gw-vector');
        await first.settled;
        first.close();
        expect(relay.accepted, hasLength(1));
        final acceptedWire = List<int>.of(relay.wires.last);
        expect(logs.join(), contains('stage=departure_sequence'));
        expect(logs.join(), contains('state=idempotency_conflict'));
        expect(logs.join(), isNot(contains('private-lost-receipt-canary')));
        await f.journal.transaction((s) async {
          for (final row in protocolMap(s['rows']).values) {
            row['next'] = 0;
          }
        });
        final restarted = worker();
        addTearDown(restarted.close);
        await restarted.resume();
        await restarted.settled;
        expect(relay.wires.last, acceptedWire);
        expect(relay.accepted, hasLength(1));
        expect((await f.journal.readSnapshot())['rows'], isNotEmpty);
      },
    );

    test('durable departure bounds independent push cleanup', () async {
      final f = await setup(refusal: const SocketException('offline'));
      final clear = Completer<void>();
      var calls = 0;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final removal = E2eBindingRemoval(
        departure: f.departure,
        store: store(),
        requireCurrent: () {},
        stopBinding: (_) async {},
        clearPushTarget: (_) {
          calls++;
          return clear.future;
        },
        pushDeadline: const Duration(milliseconds: 20),
        publishRemoval: () async {},
      );
      expect(
        await removal.removeHostedBinding('gw-vector'),
        AgentRemovalOutcome.removedHereOnly,
      );
      expect(calls, 1);
      expect(await store().gateways(), isEmpty);
      expect(logs.join(), contains('stage=push_clear'));
      expect(logs.join(), contains('api.e2e_binding_removal.timed_out'));
      clear.complete();
    });

    for (final persistent in [false, true]) {
      test(
        'committed departure never reports failed (persistent=$persistent)',
        () async {
          final f = await setup(refusal: const SocketException('offline'));
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final removal = E2eBindingRemoval(
            departure: f.departure,
            store: store(),
            requireCurrent: () {},
            stopBinding: (_) async {},
            clearPushTarget: (_) async {},
            publishRemoval: () async {},
          );
          final container = ProviderContainer(
            overrides: [
              agentRemovalOperationProvider.overrideWithValue(
                removal.removeHostedBinding,
              ),
            ],
          );
          addTearDown(container.dispose);
          // The journal write succeeds; the first local retirement write fails.
          storage.failAt = storage.writes + 2;
          storage.failPersistently = persistent;
          final outcome = await container
              .read(agentRemovalControllerProvider.notifier)
              .remove('gw-vector');
          expect(outcome, isNot(AgentRemovalOutcome.failed));
          expect(lines.join(), contains('stage=departure_roll_forward'));
          expect(lines.join(), isNot(contains('injected_storage_failure')));
          if (persistent) {
            expect(outcome, AgentRemovalOutcome.finishing);
          } else {
            expect(outcome, AgentRemovalOutcome.removedHereOnly);
            expect(await store().gateways(), isEmpty);
          }
          storage.failAt = null;
          await f.departure.resume();
          await f.departure.settled;
          expect(await store().gateways(), isEmpty);
        },
      );
    }

    for (final scenario in [(false, -1), (true, 2), (true, -1)]) {
      final (committed, failedReads) = scenario;
      test(
        'uncertain intent committed=$committed failedReads=$failedReads',
        () async {
          final f = await setup(refusal: const SocketException('offline'));
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final removal = E2eBindingRemoval(
            departure: f.departure,
            store: store(),
            protocolStoreFor: (_) => f.state,
            requireCurrent: () {},
            stopBinding: (_) async {},
            clearPushTarget: (_) async {},
            publishRemoval: () async {},
          );
          storage.failAt = storage.writes + 1;
          storage.commitBeforeFailure = committed;
          storage.readFailuresAfterWriteFailure = failedReads;
          final outcome = await removal.removeHostedBinding('gw-vector');
          expect(
            outcome.name,
            failedReads == -1 ? 'unconfirmed' : 'removedHereOnly',
          );
          expect(lines.join(), contains('stage=departure_reconcile'));
          expect(lines.join(), contains('api.e2e_binding_removal.degraded'));
          expect(lines.join(), contains('state=unconfirmed'));
          expect(lines.join(), isNot(contains('private-read-canary')));
          expect(lines.join(), isNot(contains('injected_storage_failure')));
          storage.failAt = null;
          storage.unreadableKey = null;
          // Startup's production admission owner resumes intent before routes.
          final runnable = await removal.resumePending(
            await store().gateways(),
          );
          await f.departure.settled;
          if (committed) {
            expect(runnable, isEmpty);
            expect(await store().gateways(), isEmpty);
            expect(
              (await f.state.readRecord()).state,
              ProtocolRecordState.retired,
            );
          } else {
            expect(runnable.keys, contains('gw-vector'));
            expect(
              (await f.state.readRecord()).state,
              ProtocolRecordState.active,
            );
            final keys = BindingKeys(f.state.related(ProtocolRecord.authority));
            expect(await keys.publicDevice(), isNotEmpty);
            await queueContent(f.state, 1);
            expect(
              (await f.journal.readSnapshot())['rows'],
              anyOf(isNull, isEmpty),
            );
          }
          final db = AppDatabase.forTesting(NativeDatabase.memory());
          final repository = DriftHermesMessengerRepository(db);
          final container = ProviderContainer(
            overrides: [
              databaseProvider.overrideWithValue(db),
              hermesE2eRepositoryProvider.overrideWithValue(repository),
              hermesE2eGatewayStoreProvider.overrideWithValue(store()),
              e2eBindingRemovalProvider.overrideWithValue(removal),
              e2ePushRegistrationProvider.overrideWithValue(null),
              hermesAndroidFcmBridgeProvider.overrideWithValue(null),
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
                }) async => throw const SocketException('offline'),
              ),
            ],
          );
          addTearDown(() async {
            final runtime = container.read(hermesE2eRuntimeOwnerProvider);
            container.dispose();
            await runtime.close();
            await repository.settleIconAssignments();
            await db.close();
          });
          final subscription = container.listen(
            hermesE2eRuntimeProvider,
            (_, _) {},
          );
          addTearDown(subscription.close);
          final runtime = await container.read(hermesE2eRuntimeProvider.future);
          expect(runtime.ownsGateway('gw-vector'), !committed);
        },
      );
    }

    test(
      'expiry erases leave seed but preserves unfinished local intent',
      () async {
        final f = await setup();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var clock = DateTime.now().millisecondsSinceEpoch;
        final pending = E2eDeparture(
          journal: f.journal,
          storeFor: (_) => f.state,
          now: () => clock,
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
              }) async => fail('expired leave must not connect'),
          eraseLocal: (_) async =>
              throw StateError('local retirement unavailable'),
        );
        addTearDown(pending.close);
        await pending.prepare('gw-vector', route());
        await pending.settled;
        await f.journal.transaction((s) async {
          final rows = protocolMap(s['rows']);
          rows['another-endpoint'] = {
            ...protocolMap(rows.values.single),
            'endpoint': 'another-endpoint',
            'binding': 'gw-other',
          };
        });
        storage.unreadableKey = record('gw-vector', 'authority');
        clock += E2eDeparture.lifetime.inMilliseconds;
        pending.kick();
        await pending.settled;
        final rows = protocolMap((await f.journal.readSnapshot())['rows']);
        expect(rows, hasLength(2));
        expect(rows.values.every((row) => !row.containsKey('signing')), isTrue);
        storage.unreadableKey = null;
        expect(logs.join(), contains('state=expired'));
        expect(logs.join(), contains('stage=departure_retry'));
        expect(logs.join(), contains('api.e2e_binding_removal.degraded'));
        expect(logs.join(), contains('api.e2e_binding_removal.failed'));
        expect(logs.join(), contains('stage=departure_journal'));
        expect(await pending.hasIntent('gw-vector'), isTrue);
        await expectLater(pending.resume(), throwsStateError);
        expect(await pending.hasIntent('gw-vector'), isTrue);
        await f.departure.resume();
        await f.departure.settled;
        expect(await store().gateways(), isEmpty);
        expect((await f.journal.readSnapshot())['rows'], isEmpty);
      },
    );

    test(
      'safe integer ceiling is terminal without illegal publication',
      () async {
        final f = await setup();
        const ceiling = 9007199254740991;
        await f.state.transaction((s) async {
          s['sendThrough'] = ceiling;
          s['acked'] = {s['list']['body']['connector']['id']: ceiling - 1};
        });
        // The only legal candidate conflicts; no successor can be signed.
        final pending = E2eDeparture(
          journal: f.journal,
          storeFor: (_) => f.state,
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
          eraseLocal: store().removeBinding,
        );
        addTearDown(pending.close);
        await pending.prepare('gw-vector', route());
        // A journal from the previous version can retain allocated+1.
        await f.journal.transaction((s) async {
          protocolMap(s['rows']).values.single['upper'] = ceiling + 1;
        });
        f.mailbox.reply = Completer()
          ..complete({'type': 'error', 'code': 'idempotency_conflict'});
        await store().removeBinding('gw-vector');
        await pending.locallyErased('gw-vector');
        await pending.settled;
        expect(f.mailbox.wires, hasLength(1));
        expect(
          protocolMap(parseCanonical(f.mailbox.wires.single))['header']['seq'],
          ceiling,
        );
        expect((await f.journal.readSnapshot())['rows'], isEmpty);
      },
    );

    test('intent committed before native write error rolls forward', () async {
      final f = await setup(refusal: const SocketException('offline'));
      final removal = E2eBindingRemoval(
        departure: f.departure,
        store: store(),
        requireCurrent: () {},
        stopBinding: (_) async {},
        clearPushTarget: (_) async {},
        publishRemoval: () async {},
      );
      storage.failAt = storage.writes + 1;
      storage.commitBeforeFailure = true;
      expect(
        await removal.removeHostedBinding('gw-vector'),
        AgentRemovalOutcome.removedHereOnly,
      );
      expect(await store().gateways(), isEmpty);
    });

    test('failure before departure commit leaves authority usable', () async {
      final f = await setup();
      final removal = E2eBindingRemoval(
        departure: f.departure,
        store: store(),
        requireCurrent: () {},
        stopBinding: (_) async {},
        clearPushTarget: (_) async {},
        publishRemoval: () async {},
      );
      final container = ProviderContainer(
        overrides: [
          agentRemovalOperationProvider.overrideWithValue(
            removal.removeHostedBinding,
          ),
        ],
      );
      addTearDown(container.dispose);
      storage.failAt = storage.writes + 1;
      expect(
        await container
            .read(agentRemovalControllerProvider.notifier)
            .remove('gw-vector'),
        AgentRemovalOutcome.failed,
      );
      storage.failAt = null;
      expect((await f.journal.readRecord()).state, ProtocolRecordState.absent);
      expect((await f.state.readRecord()).state, ProtocolRecordState.active);
      expect(
        (await f.state.related(ProtocolRecord.authority).readRecord()).state,
        ProtocolRecordState.active,
      );
      expect((await store().gateways()).containsKey('gw-vector'), isTrue);
    });

    for (final refresh in [false, true]) {
      test(
        'active drain retains ${refresh ? 'route refresh' : 'new departure'} kick',
        () async {
          final f = await setup();
          final second = SecureProtocolStore(
            identity: identity,
            binding: 'gw-second',
            storage: storage,
            requireCurrent: () {},
          );
          final other = await runtimeTestFixture(
            binding: 'gw-second',
            deviceIndex: 2,
            reset: false,
          );
          await other.runtime.close();
          await other.db.close();
          await second.transaction((s) async {
            s['appScope'] = mailboxScope;
            s['membershipLeaveSupported'] = true;
          });
          final entered = Completer<void>();
          final reply = Completer<Map<String, dynamic>>();
          final firstSocket = DepartureMailbox(null)..reply = reply;
          firstSocket.onPublish = () => entered.complete();
          final attempted = <String>[];
          final pending = E2eDeparture(
            journal: f.journal,
            storeFor: (id) => id == 'gw-second' ? second : f.state,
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
                  attempted.add(binding);
                  return binding == 'gw-vector'
                      ? firstSocket
                      : DepartureMailbox('sequence_gap');
                },
            eraseLocal: store().removeBinding,
          );
          addTearDown(pending.close);
          // The refresh case snapshots B before A, while B still has authority.
          if (refresh) await pending.prepare('gw-second', route());
          await pending.prepare('gw-vector', route());
          await store().removeBinding('gw-vector');
          await pending.locallyErased('gw-vector');
          await entered.future;
          if (!refresh) await pending.prepare('gw-second', route());
          await store().removeBinding('gw-second');
          if (refresh) {
            pending
                .kick(); // A route refresh asks the active owner to look again.
          } else {
            await pending.locallyErased('gw-second');
          }
          reply.complete({'type': 'error', 'code': 'sequence_gap'});
          await pending.settled;
          expect(attempted, ['gw-vector', 'gw-second']);
          expect((await f.journal.readSnapshot())['rows'], isEmpty);
        },
      );
    }

    test(
      'offline leave erases content immediately and concurrent removal joins',
      () async {
        final f = await setup(
          refusal: const SocketException('private-content-canary'),
        );
        var stops = 0;
        var pushClears = 0;
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final removal = E2eBindingRemoval(
          departure: f.departure,
          store: store(),
          requireCurrent: () {},
          stopBinding: (_) async {
            stops++;
          },
          clearPushTarget: (_) async {
            pushClears++;
          },
          deleteHostedMailbox: (_) async => false,
          protocolStoreFor: (_) => f.state,
          publishRemoval: () async {},
        );
        final first = removal.removeHostedBinding('gw-vector');
        final second = removal.removeHostedBinding('gw-vector');
        expect(await first, AgentRemovalOutcome.removedHereOnly);
        expect(await second, AgentRemovalOutcome.removedHereOnly);
        await f.departure.settled;
        expect(stops, 1);
        expect(pushClears, 1);
        expect(await store().gateways(), isEmpty);
        expect((await f.state.readRecord()).state, ProtocolRecordState.retired);
        expect(
          (await f.state.related(ProtocolRecord.authority).readRecord()).state,
          ProtocolRecordState.retired,
        );
        final rows = (await f.journal.readSnapshot())['rows'] as Map;
        final row = rows.values.single as Map;
        expect(row.keys.toSet(), {
          'binding',
          'endpoint',
          'signing',
          'operationId',
          'url',
          'routing',
          'epoch',
          'expires',
          'next',
          'attempts',
          'erased',
          'wire',
          'list',
          'payload',
          'lower',
          'upper',
        });
        expect(jsonEncode(row), isNot(contains('encryption')));
        expect(logs.join(), contains('stage=departure_retry'));
        expect(logs.join(), contains('state=unknown'));
        expect(logs.join(), isNot(contains('private-content-canary')));
      },
    );

    for (final answer in [
      'impossible_sequence_gap',
      'device_not_member',
      'device_not_member_frame',
      '410',
      '401',
      'timeout',
      'network',
      'stored',
    ]) {
      test(
        'departure answer $answer has an exact terminal classification',
        () async {
          final f = await setup(
            refusal: switch (answer) {
              'device_not_member' => MailboxAuthException('device_not_member'),
              '410' => const WebSocketException('deleted', 410),
              '401' => const WebSocketException('unauthorized', 401),
              'timeout' => TimeoutException('lost'),
              'network' => const SocketException('offline'),
              _ => null,
            },
            frameCode: answer == 'impossible_sequence_gap'
                ? 'sequence_gap'
                : answer == 'device_not_member_frame'
                ? 'device_not_member'
                : null,
          );
          // Only the hosted relay's deletion 410 is authoritative.
          final routes = await store().gateways();
          final route = protocolMap(routes['gw-vector']);
          route['routing'] = 'hosted';
          expect(await f.departure.prepare('gw-vector', route), isTrue);
          await store().removeBinding('gw-vector');
          await f.departure.locallyErased('gw-vector');
          await f.departure.settled;
          final rows = (await f.journal.readSnapshot())['rows'] as Map;
          expect(
            rows.isEmpty,
            [
              'impossible_sequence_gap',
              'device_not_member',
              'device_not_member_frame',
              '410',
            ].contains(answer),
          );
          expect(f.mailbox.fetches, 0);
        },
      );
    }

    test(
      'background tick cannot finish an intent before local erasure',
      () async {
        final f = await setup(frameCode: 'sequence_gap');
        await f.departure.prepare(
          'gw-vector',
          protocolMap((await store().gateways())['gw-vector']),
        );
        f.departure.kick();
        await f.departure.settled;
        expect(f.mailbox.connections, 0);
        expect((await f.journal.readSnapshot())['rows'], isNotEmpty);
        expect(
          (await f.state.related(ProtocolRecord.authority).readRecord()).state,
          ProtocolRecordState.active,
        );
        await store().removeBinding('gw-vector');
        // A failed readiness commit is recoverable from the retirement fence.
        f.departure.kick();
        await f.departure.settled;
        expect(f.mailbox.connections, 1);
        expect((await f.journal.readSnapshot())['rows'], isEmpty);
      },
    );

    test(
      'offline upgrade without a cached capability remains retryable',
      () async {
        final f = await setup(refusal: const SocketException('offline'));
        await f.state.transaction((s) async {
          s.remove('membershipLeaveSupported');
        });
        expect(
          await f.departure.prepare(
            'gw-vector',
            protocolMap((await store().gateways())['gw-vector']),
          ),
          isTrue,
        );
        await store().removeBinding('gw-vector');
        await f.departure.locallyErased('gw-vector');
        await f.departure.settled;
        expect((await f.journal.readSnapshot())['rows'], isNotEmpty);
        expect(
          (await f.state.related(ProtocolRecord.authority).readRecord()).state,
          ProtocolRecordState.retired,
        );
      },
    );

    test('unsupported connector retains no departure authority', () async {
      final f = await setup();
      await f.state.transaction((s) async {
        s['membershipLeaveSupported'] = false;
      });
      expect(
        await f.departure.prepare(
          'gw-vector',
          protocolMap((await store().gateways())['gw-vector']),
        ),
        isFalse,
      );
      expect(f.mailbox.connections, 0);
      expect((await f.journal.readRecord()).state, ProtocolRecordState.absent);
    });

    for (var boundary = 1; boundary <= 8; boundary++) {
      test(
        'restart rolls forward departure persistence boundary $boundary',
        () async {
          final f = await setup(refusal: const SocketException('offline'));
          final route = protocolMap((await store().gateways())['gw-vector']);
          storage.failAt = storage.writes + boundary;
          try {
            await f.departure.prepare('gw-vector', route);
            await store().removeBinding('gw-vector');
            await f.departure.locallyErased('gw-vector');
            await f.departure.settled;
          } on StateError {
            // Injected protected write failure; restart owns roll-forward.
          }
          storage.failAt = null;
          f.departure.close();
          final restarted = E2eDeparture(
            journal: f.journal,
            storeFor: (id) => SecureProtocolStore(
              identity: identity,
              binding: id,
              storage: storage,
              requireCurrent: () {},
            ),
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
                }) async => throw const SocketException('offline'),
            eraseLocal: store().removeBinding,
          );
          addTearDown(restarted.close);
          await restarted.resume();
          await restarted.settled;
          if (boundary == 1) {
            expect((await store().gateways()).containsKey('gw-vector'), isTrue);
          } else {
            expect(await store().gateways(), isEmpty);
            expect(
              (await f.state.related(ProtocolRecord.authority).readRecord())
                  .state,
              ProtocolRecordState.retired,
            );
            expect((await f.journal.readSnapshot())['rows'], isNotEmpty);
          }
        },
      );
    }

    test(
      'timeout, expiry and late connection cannot send or resurrect authority',
      () async {
        final f = await setup();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var clock = DateTime.now().millisecondsSinceEpoch;
        final connection = Completer<HermesMailboxSession>();
        final entered = Completer<void>();
        final pending = E2eDeparture(
          journal: f.journal,
          storeFor: (_) => f.state,
          deadline: const Duration(milliseconds: 20),
          now: () => clock,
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
                entered.complete();
                return connection.future;
              },
          eraseLocal: store().removeBinding,
        );
        addTearDown(pending.close);
        await pending.prepare(
          'gw-vector',
          protocolMap((await store().gateways())['gw-vector']),
        );
        await store().removeBinding('gw-vector');
        await pending.locallyErased('gw-vector');
        await entered.future;
        await pending.settled;
        expect((await f.journal.readSnapshot())['rows'], isNotEmpty);
        clock += E2eDeparture.lifetime.inMilliseconds;
        await pending.locallyErased('gw-vector');
        await pending.settled;
        expect((await f.journal.readSnapshot())['rows'], isEmpty);
        connection.complete(f.mailbox);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(f.mailbox.wires, isEmpty);
        expect(f.mailbox.closes, 1);
        expect(
          (await f.state.related(ProtocolRecord.authority).readRecord()).state,
          ProtocolRecordState.retired,
        );
      },
    );

    test(
      'seven-day expiry erases signing authority and never retries again',
      () async {
        final f = await setup();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var clock = DateTime.now().millisecondsSinceEpoch;
        var calls = 0;
        final pending = E2eDeparture(
          journal: f.journal,
          storeFor: (_) => f.state,
          now: () => clock,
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
                calls++;
                throw const SocketException('offline');
              },
          eraseLocal: store().removeBinding,
        );
        addTearDown(pending.close);
        await pending.prepare(
          'gw-vector',
          protocolMap((await store().gateways())['gw-vector']),
        );
        await store().removeBinding('gw-vector');
        await pending.locallyErased('gw-vector');
        await pending.settled;
        expect(calls, 1);
        await pending.locallyErased('gw-vector');
        await pending.settled;
        expect(calls, 1, reason: 'durable backoff');
        clock += E2eDeparture.lifetime.inMilliseconds;
        await pending.resume();
        await pending.settled;
        expect((await f.journal.readSnapshot())['rows'], isEmpty);
        clock += const Duration(days: 1).inMilliseconds;
        await pending.locallyErased('gw-vector');
        await pending.settled;
        expect(calls, 1);
      },
    );

    test(
      'stale callback after re-enrollment never touches the new authority',
      () async {
        final f = await setup();
        final entered = Completer<void>();
        final reply = Completer<Map<String, dynamic>>();
        final socket = DepartureMailbox(null)..reply = reply;
        socket.onPublish = () {
          entered.complete();
        };
        final pending = E2eDeparture(
          journal: f.journal,
          storeFor: (_) => f.state,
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
              }) async => socket,
          eraseLocal: store().removeBinding,
        );
        addTearDown(pending.close);
        await pending.prepare(
          'gw-vector',
          protocolMap((await store().gateways())['gw-vector']),
        );
        await store().removeBinding('gw-vector');
        await pending.locallyErased('gw-vector');
        await entered.future;
        await f.state.replaceRetiredForAddCode('aa' * 32);
        final replacement = SecureProtocolStore(
          identity: identity,
          binding: 'gw-vector',
          storage: storage,
          requireCurrent: () {},
        );
        final keys = BindingKeys(replacement.related(ProtocolRecord.authority));
        final descriptor = await keys.create();
        final before = await keys.store.readSnapshot();
        await storage.write(
          key: registry,
          value: jsonEncode({'gw-vector': route()}),
        );
        await f.departure.resume();
        await f.departure.settled;
        expect((await store().gateways()).keys, ['gw-vector']);
        expect(await keys.store.readSnapshot(), before);
        reply.complete({'type': 'error', 'code': 'sequence_gap'});
        await pending.settled;
        expect(await keys.store.readSnapshot(), before);
        expect((await keys.publicDevice())['id'], descriptor['id']);
        expect((await f.journal.readSnapshot())['rows'], isEmpty);
      },
    );
  });

  testWidgets(
    'delayed negotiation and accepted offline-owner leave finish before erasure',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var accepted = false, erased = false, acceptedAtErase = false;
      final removal = E2eBindingRemoval(
        store: store(),
        requireCurrent: () {},
        requestMembershipLeave: (_) async {
          await Future<void>.delayed(const Duration(seconds: 4));
          await Future<void>.delayed(const Duration(seconds: 2));
          accepted = true; // durable connector acceptance needs no online owner
          return 'accepted';
        },
        stopBinding: (_) async {
          erased = true;
          acceptedAtErase = accepted;
        },
        clearPushTarget: (_) async {},
        publishRemoval: () async {},
      );
      final work = removal.removeBinding('gw-one');
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      expect(erased, isFalse);
      await tester.pump(const Duration(seconds: 2));
      await work;
      expect(accepted, isTrue);
      expect(acceptedAtErase, isTrue);
      expect(erased, isTrue);
      expect(logs.join(), contains('state=accepted'));
    },
  );

  for (final outcome in ['accepted', 'unsupported', 'offline', 'timeout']) {
    test('leave before erasure never blocks local removal: $outcome', () async {
      final order = <String>[], logs = <String>[];
      final late = Completer<String>();
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final removal = E2eBindingRemoval(
        store: store(),
        requireCurrent: () {},
        leaveDeadline: const Duration(milliseconds: 50),
        requestMembershipLeave: (binding) async {
          order.add('leave');
          expect(
            await storage.read(key: record(binding, 'authority')),
            isNotNull,
          );
          if (outcome == 'offline') throw StateError('private-leave-canary');
          if (outcome == 'timeout') return late.future;
          return outcome;
        },
        stopBinding: (_) async => order.add('stop'),
        clearPushTarget: (_) async => order.add('push'),
        publishRemoval: () async => order.add('publish'),
      );
      await removal.removeBinding('gw-one');
      late.complete('accepted');
      expect(order, ['leave', 'stop', 'push', 'publish']);
      expect((await store().gateways()).keys, ['gw-two']);
      expect(logs.join(), contains('stage=membership_leave'));
      expect(
        logs.join(),
        contains(switch (outcome) {
          'offline' => 'api.e2e_binding_removal.degraded',
          'timeout' => 'api.e2e_binding_removal.timed_out',
          _ => 'state=$outcome',
        }),
      );
      if (outcome == 'offline' || outcome == 'timeout') {
        expect(logs.join(), contains('state=unknown'));
        expect(logs.join(), contains('errorRuntimeType='));
        expect(logs.join(), contains('errorCode='));
      }
      expect(logs.join(), isNot(contains('private-leave-canary')));
    });
  }

  test(
    'leave and push cleanup share the eight-second removal window',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final push = Completer<void>();
      addTearDown(() {
        if (!push.isCompleted) push.complete();
      });
      final removal = E2eBindingRemoval(
        store: store(),
        requireCurrent: () {},
        requestMembershipLeave: (_) async {
          await Future<void>.delayed(const Duration(milliseconds: 7200));
          return 'accepted';
        },
        stopBinding: (_) async {},
        clearPushTarget: (_) => push.future,
        publishRemoval: () async {},
      );
      final watch = Stopwatch()..start();
      await removal.removeBinding('gw-one');
      debugPrint(
        'REMOVAL leaveMs=7200 cleanupBlocked=true '
        'totalMs=${watch.elapsedMilliseconds}',
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 8)));
      expect(
        logs,
        contains(
          allOf(
            contains('api.e2e_binding_removal.timed_out'),
            contains('stage=push_clear'),
          ),
        ),
      );
      expect((await store().gateways()).keys, ['gw-two']);
    },
  );

  test('route refresh preserves another binding active invitation', () async {
    final pins = store();
    final container = ProviderContainer(
      overrides: [hermesE2eGatewayStoreProvider.overrideWithValue(pins)],
    );
    addTearDown(container.dispose);
    final routes = container.listen(hermesE2eGatewaysProvider, (_, _) {});
    addTearDown(routes.close);
    await container.read(hermesE2eGatewaysProvider.future);
    final retained = SecureProtocolStore(
      identity: identity,
      binding: 'gw-two',
      storage: storage,
      requireCurrent: () {},
    );
    final invitation = {
      'state': 'offered',
      'invitation': {
        'body': {
          'qr': {
            'pair_id': 'ab' * 16,
            'expires': DateTime.now()
                .add(const Duration(minutes: 5))
                .millisecondsSinceEpoch,
          },
          'list_hash': 'cd' * 32,
          'epoch': 1,
        },
      },
    };
    await retained.transaction(
      (state) async => state['deviceAdd'] = invitation,
    );
    final before = await retained.readSnapshot();
    await pins.removeBinding('gw-one');
    await pumpEventQueue();
    expect((await container.read(hermesE2eGatewaysProvider.future)).keys, [
      'gw-two',
    ]);
    expect(await retained.readSnapshot(), before);
  });

  test(
    'startup cleanup failure logs and can retry after route refresh',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await storage.write(key: record('gw-one', 'state'), value: '{');
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [hermesE2eGatewayStoreProvider.overrideWithValue(store())],
      );
      addTearDown(container.dispose);
      final routes = container.listen(hermesE2eGatewaysProvider, (_, _) {});
      addTearDown(routes.close);
      await expectLater(
        container.read(hermesE2eGatewaysProvider.future),
        throwsFormatException,
      );
      expect(lines.join(), contains('api.hermes_connect.degraded'));
      expect(lines.join(), contains('state=startup_cleanup_unknown'));
      expect(lines.join(), contains('errorCode='));
      await storage.write(
        key: record('gw-one', 'state'),
        value: jsonEncode({'v': 1, 'private': 'gw-one'}),
      );
      container.invalidate(hermesE2eGatewaysProvider);
      expect((await container.read(hermesE2eGatewaysProvider.future)).keys, [
        'gw-one',
        'gw-two',
      ]);
    },
  );

  test(
    'removes one binding and fences stale writers; unknown is idempotent',
    () async {
      final pins = store();
      await pins.removeBinding('gw-one');
      expect((await pins.gateways()).keys, ['gw-two']);
      for (final kind in ['state', 'authority']) {
        expect(jsonDecode((await storage.read(key: record('gw-one', kind)))!), {
          'v': 1,
          'retired': true,
        });
        expect(jsonDecode((await storage.read(key: record('gw-two', kind)))!), {
          'v': 1,
          'private': 'gw-two',
        });
      }
      final stale = SecureProtocolStore(
        identity: identity,
        binding: 'gw-one',
        storage: storage,
        requireCurrent: () {},
      );
      await expectLater(
        stale.transaction((s) async => s['private'] = 'again'),
        throwsFormatException,
      );
      await pins.removeBinding('gw-one');
      await pins.removeBinding('gw-unknown');
      await expectLater(pins.requireLegacy('gw-one'), throwsFormatException);
      await pins.requireLegacy('gw-unknown');
      expect((await pins.gateways()).keys, ['gw-two']);
    },
  );

  test(
    'Agents routes and verified profile data drop removal without restart',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final pins = store();
      await pins.saveAgentProfile('gw-one', AgentProfile.hermesDefaults);
      await pins.saveAgentProfile('gw-two', AgentProfile.hermesDefaults);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          hermesE2eGatewayStoreProvider.overrideWithValue(pins),
        ],
      );
      addTearDown(container.dispose);
      final routes = container.listen(hermesE2eGatewaysProvider, (_, _) {});
      final profiles = container.listen(agentProfilesProvider, (_, _) {});
      addTearDown(routes.close);
      addTearDown(profiles.close);
      await container.read(hermesE2eGatewaysProvider.future);
      await container.read(agentProfilesProvider.future);
      await pins.removeBinding('gw-one');
      await pumpEventQueue();
      expect((await container.read(hermesE2eGatewaysProvider.future)).keys, [
        'gw-two',
      ]);
      expect(container.read(cachedAgentProfilesProvider).keys, ['gw-two']);
    },
  );

  test(
    'stops before best-effort push clear, then commits and publishes',
    () async {
      final order = <String>[];
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final removal = E2eBindingRemoval(
        store: store(),
        requireCurrent: () {},
        stopBinding: (id) async => order.add('stop:$id'),
        clearPushTarget: (id) async {
          order.add('push:$id');
          throw StateError('private_failure_canary');
        },
        publishRemoval: () async {
          expect((await store().gateways()).keys, ['gw-two']);
          order.add('publish');
        },
      );
      await removal.removeBinding('gw-one');
      expect(order, ['stop:gw-one', 'push:gw-one', 'publish']);
      expect(lines.join(), contains('api.e2e_binding_removal.degraded'));
      expect(lines.join(), contains('errorCode=e2e_clear_failed'));
      expect(lines.join(), contains('api.e2e_binding_removal.ok'));
      expect(lines.join(), isNot(contains('private_failure_canary')));
      expect(lines.join(), isNot(contains('gw-one')));
    },
  );

  test(
    'push deadline cannot block removal and concurrent calls join',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var stops = 0;
      final removal = E2eBindingRemoval(
        store: store(),
        requireCurrent: () {},
        stopBinding: (id) async => stops++,
        clearPushTarget: (id) => Completer<void>().future,
        pushDeadline: const Duration(milliseconds: 10),
        publishRemoval: () async {},
      );
      await Future.wait([
        removal.removeBinding('gw-one'),
        removal.removeBinding('gw-one'),
      ]);
      expect(stops, 1);
      expect((await store().gateways()).keys, ['gw-two']);
      expect(lines.join(), contains('api.e2e_binding_removal.timed_out'));
      expect(lines.join(), contains('errorCode=e2e_clear_failed'));
      await removal.removeBinding('gw-one');
      expect(stops, 1);
    },
  );

  test(
    'hosted deletion retries before any local authority is erased',
    () async {
      final order = <String>[];
      var attempts = 0;
      E2eBindingRemoval removal() => E2eBindingRemoval(
        store: store(),
        requireCurrent: () {},
        stopBinding: (_) async {
          final state = await SecureProtocolStore(
            identity: identity,
            binding: 'gw-one',
            storage: storage,
            requireCurrent: () {},
          ).readSnapshot();
          expect(state['agentRemovalPending'], isTrue);
          order.add('stop');
        },
        protocolStoreFor: (binding) => SecureProtocolStore(
          identity: identity,
          binding: binding,
          storage: storage,
          requireCurrent: () {},
        ),
        deleteHostedMailbox: (_) async {
          order.add('delete');
          if (++attempts == 1) throw StateError('relay_offline');
          return true;
        },
        clearPushTarget: (_) async => order.add('push'),
        publishRemoval: () async => order.add('publish'),
      );
      await expectLater(
        removal().removeHostedBinding('gw-one'),
        throwsStateError,
      );
      expect((await store().gateways()).keys, ['gw-one', 'gw-two']);
      await removal().removeHostedBinding('gw-one');
      expect(order, ['stop', 'delete', 'stop', 'delete', 'publish']);
      expect((await store().gateways()).keys, ['gw-two']);
    },
  );

  group('owner removal failing after the committed pending intent', () {
    // Built per call, like a socket-layer error; never the mailbox's shared
    // const closed/unavailable failures.
    SocketException lostConnection([int errno = 101]) => SocketException(
      'Network is unreachable',
      osError: OSError('Network is unreachable', errno),
    );
    late List<String> lines;
    setUp(() {
      lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
    });
    SecureProtocolStore protocolStore(String binding) => SecureProtocolStore(
      identity: identity,
      binding: binding,
      storage: storage,
      requireCurrent: () {},
    );
    E2eBindingRemoval owner({
      Future<bool> Function(String)? delete,
      Future<void> Function(String)? stop,
    }) => E2eBindingRemoval(
      store: store(),
      requireCurrent: () {},
      protocolStoreFor: protocolStore,
      stopBinding: stop ?? (_) async {},
      deleteHostedMailbox: delete,
      clearPushTarget: (_) async => fail('owner does not clear push'),
      publishRemoval: () async {},
    );
    AgentRemovalController controller(E2eBindingRemoval removal) {
      final container = ProviderContainer(
        overrides: [
          agentRemovalOperationProvider.overrideWithValue(
            removal.removeHostedBinding,
          ),
          e2eBindingRemovalProvider.overrideWithValue(removal),
        ],
      );
      addTearDown(container.dispose);
      return container.read(agentRemovalControllerProvider.notifier);
    }

    Future<Object?> pending() async =>
        (await protocolStore('gw-one').readSnapshot())['agentRemovalPending'];
    Future<void> expectAuthorityKept() async {
      expect((await store().gateways()).keys, ['gw-one', 'gw-two']);
      expect(
        jsonDecode((await storage.read(key: record('gw-one', 'authority')))!),
        {'v': 1, 'private': 'gw-one'},
      );
    }

    for (final timedOut in [false, true]) {
      test('lost connection reports finishing and keeps authority; '
          'timedOut=$timedOut', () async {
        final Object cause = timedOut
            ? TimeoutException('private-canary')
            : lostConnection();
        final removal = owner(delete: (_) async => throw cause);
        expect(
          await controller(removal).remove('gw-one'),
          AgentRemovalOutcome.finishing,
        );
        expect(await pending(), isTrue);
        await expectAuthorityKept();
        final relay = lines
            .where((l) => l.contains('api.agent_removal.'))
            .where((l) => l.contains('stage=relay_delete'))
            .single;
        expect(
          relay,
          contains(
            timedOut
                ? 'api.agent_removal.timed_out'
                : 'api.agent_removal.failed',
          ),
        );
        expect(relay, contains('errorRuntimeType=${cause.runtimeType}'));
        expect(
          lines.where((l) => l.contains('api.e2e_binding_removal.degraded')),
          [
            allOf(
              contains('stage=relay_delete'),
              contains('state=finishing'),
              contains('errorRuntimeType=${cause.runtimeType}'),
              contains('errorCode=e2e_remove_failed'),
            ),
          ],
        );
        expect(lines.join(), isNot(contains('stage=operation')));
        expect(lines.join(), isNot(contains('api.agent_removal.ok')));
        expect(lines.join(), isNot(contains('private-canary')));
      });
    }

    test('direct callers still receive the original error', () async {
      final lost = lostConnection();
      await expectLater(
        owner(delete: (_) async => throw lost).removeHostedBinding('gw-one'),
        throwsA(same(lost)),
      );
      await expectLater(
        owner(
          delete: (_) async => throw TimeoutException('offline'),
        ).removeHostedBinding('gw-one'),
        throwsA(isA<TimeoutException>()),
      );
      await expectAuthorityKept();
    });

    test('failure before the pending write stays failed', () async {
      storage.failAt = storage.writes + 1;
      final removal = owner(
        delete: (_) async => fail('no relay deletion before the intent'),
      );
      expect(
        await controller(removal).remove('gw-one'),
        AgentRemovalOutcome.failed,
      );
      storage.failAt = null;
      expect(await pending(), isNull);
      expect(lines.join(), contains('stage=operation'));
      expect(lines.join(), isNot(contains('state=finishing')));
    });

    test('lost connection outside the relay deletion stays failed', () async {
      final removal = owner(
        stop: (_) async => throw lostConnection(),
        delete: (_) async => fail('stop failed first'),
      );
      expect(
        await controller(removal).remove('gw-one'),
        AgentRemovalOutcome.failed,
      );
      expect(await pending(), isTrue);
      expect(lines.join(), contains('stage=operation'));
      expect(lines.join(), isNot(contains('state=finishing')));
    });

    final notConfirmed = <String, Object?>{
      'relay forbidden': const E2eMailboxDeleteException(reason: 'forbidden'),
      'relay unauthenticated': const E2eMailboxDeleteException(
        reason: 'unauthenticated',
      ),
      'relay temporarily_unavailable': const E2eMailboxDeleteException(
        reason: 'temporarily_unavailable',
      ),
      'local protocol forbidden': const FormatException('forbidden'),
      'mailbox auth refusal': MailboxAuthException(
        'unauthenticated',
        closeCode: 4401,
      ),
      'websocket 410': const WebSocketException('deleted', 410),
      'websocket without status': const WebSocketException('closed'),
      'tls failure': const TlsException('handshake'),
      'shared mailbox_closed': const SocketException('mailbox_closed'),
      'shared mailbox_unavailable': const SocketException(
        'mailbox_unavailable',
      ),
      'missing deletion owner': null,
    };
    for (final MapEntry(key: name, value: error) in notConfirmed.entries) {
      test('$name after the pending write stays failed', () async {
        final removal = owner(
          delete: error == null ? null : (_) async => throw error,
        );
        expect(
          await controller(removal).remove('gw-one'),
          AgentRemovalOutcome.failed,
        );
        expect(await pending(), isTrue);
        await expectAuthorityKept();
        expect(
          lines.where((l) => l.contains('stage=relay_delete')),
          isNotEmpty,
        );
        expect(lines.join(), contains('stage=operation'));
        expect(lines.join(), isNot(contains('state=finishing')));
      });
    }

    test('the next route publication finishes a deferred removal', () async {
      var offline = true;
      var deletions = 0;
      final removal = owner(
        delete: (_) async {
          deletions++;
          if (offline) throw lostConnection();
          return true;
        },
      );
      final removing = controller(removal);
      expect(await removing.remove('gw-one'), AgentRemovalOutcome.finishing);
      offline = false;
      final outcomes = <AgentRemovalOutcome>[];
      final runnable = await removal.resumePending(
        await store().gateways(),
        remove: (binding) async {
          // A tap during the retry joins the same operation.
          final joined = await Future.wait([
            removing.remove(binding),
            removing.remove(binding),
          ]);
          outcomes.addAll(joined);
          return joined.first;
        },
      );
      expect(runnable.keys, ['gw-two']);
      expect(deletions, 2);
      expect(outcomes, [
        AgentRemovalOutcome.removedEverywhere,
        AgentRemovalOutcome.removedEverywhere,
      ]);
      expect((await store().gateways()).keys, ['gw-two']);
      expect(lines.join(), contains('scope=everywhere'));
    });
  });

  test('non-owner reports here only and does not claim a freed slot', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final removal = E2eBindingRemoval(
      store: store(),
      requireCurrent: () {},
      protocolStoreFor: (binding) => SecureProtocolStore(
        identity: identity,
        binding: binding,
        storage: storage,
        requireCurrent: () {},
      ),
      stopBinding: (_) async {},
      deleteHostedMailbox: (_) async => false,
      clearPushTarget: (_) async {},
      publishRemoval: () async {},
    );
    expect(
      await removal.removeHostedBinding('gw-one'),
      AgentRemovalOutcome.removedHereOnly,
    );
    expect((await store().gateways()).keys, ['gw-two']);
    expect(lines.join(), contains('api.agent_removal.ok'));
    expect(lines.join(), contains('scope=here_only'));
    expect(lines.join(), isNot(contains('scope=everywhere')));
  });

  test(
    'timeout retains intent; restart retries before runtime admission',
    () async {
      final lines = <String>[];
      final order = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var offline = true;
      E2eBindingRemoval owner() => E2eBindingRemoval(
        store: store(),
        requireCurrent: () {},
        protocolStoreFor: (binding) => SecureProtocolStore(
          identity: identity,
          binding: binding,
          storage: storage,
          requireCurrent: () {},
        ),
        stopBinding: (binding) async => order.add('stop:$binding'),
        deleteHostedMailbox: (_) async {
          if (offline) throw TimeoutException('private-canary');
          order.add('ack');
          return true;
        },
        clearPushTarget: (_) async => fail('owner does not clear push'),
        publishRemoval: () async => order.add('publish'),
      );
      await expectLater(
        owner().removeHostedBinding('gw-one'),
        throwsA(isA<TimeoutException>()),
      );
      expect((await store().gateways()).keys, ['gw-one', 'gw-two']);
      expect(lines.join(), contains('api.agent_removal.timed_out'));
      expect(lines.join(), contains('errorCode=agent_removal_failed'));
      expect(lines.join(), contains('stage=relay_delete'));
      expect(lines.join(), isNot(contains('private-canary')));
      // Another process lifetime, still offline: the route stays for retry, but
      // cannot be handed to the runtime. The other binding remains runnable.
      final retry = owner();
      expect((await retry.resumePending(await store().gateways())).keys, [
        'gw-two',
      ]);
      expect((await store().gateways()).keys, ['gw-one', 'gw-two']);
      offline = false;
      final runnable = await owner().resumePending(await store().gateways());
      order.add('runtime:${runnable.keys.join(',')}');
      expect(runnable.keys, ['gw-two']);
      expect(order, [
        'stop:gw-one',
        'stop:gw-one',
        'stop:gw-one',
        'ack',
        'publish',
        'runtime:gw-two',
      ]);
      expect(lines.join(), contains('api.agent_removal.observed'));
      expect(lines.join(), contains('state=resumed'));
      expect(lines.join(), contains('scope=everywhere'));
      expect((await store().gateways()).keys, ['gw-two']);
    },
  );

  for (final restartOffline in [false, true]) {
    test(
      'startup resumes before runtime admission; offline=$restartOffline',
      () async {
        await storage.write(
          key: registry,
          value: jsonEncode({'gw-one': route()}),
        );
        SecureProtocolStore protocolStore(String binding) =>
            SecureProtocolStore(
              identity: identity,
              binding: binding,
              storage: storage,
              requireCurrent: () {},
            );
        final interrupted = E2eBindingRemoval(
          store: store(),
          requireCurrent: () {},
          protocolStoreFor: protocolStore,
          stopBinding: (_) async {},
          deleteHostedMailbox: (_) async => throw TimeoutException('offline'),
          clearPushTarget: (_) async {},
          publishRemoval: () async {},
        );
        await expectLater(
          interrupted.removeHostedBinding('gw-one'),
          throwsA(isA<TimeoutException>()),
        );
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final repository = DriftHermesMessengerRepository(db);
        late ProviderContainer container;
        var runtimeConnections = 0;
        var deletions = 0;
        final deleting = Completer<void>();
        final acknowledge = Completer<void>();
        final restarting = E2eBindingRemoval(
          store: store(),
          requireCurrent: () {},
          protocolStoreFor: protocolStore,
          stopBinding: (binding) => container
              .read(hermesE2eRuntimeOwnerProvider)
              .stopBinding(binding),
          deleteHostedMailbox: (_) async {
            deletions++;
            if (!deleting.isCompleted) deleting.complete();
            await acknowledge.future;
            if (restartOffline) throw TimeoutException('offline');
            return true;
          },
          clearPushTarget: (_) async => fail('owner clears targets remotely'),
          publishRemoval: () async {
            container.invalidate(hermesE2eGatewaysProvider);
            await container.read(hermesE2eGatewaysProvider.future);
          },
        );
        container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            hermesE2eRepositoryProvider.overrideWithValue(repository),
            hermesE2eGatewayStoreProvider.overrideWithValue(store()),
            e2eBindingRemovalProvider.overrideWithValue(restarting),
            e2ePushRegistrationProvider.overrideWithValue(null),
            hermesAndroidFcmBridgeProvider.overrideWithValue(null),
            hermesE2eMailboxConnectorProvider.overrideWithValue(({
              required url,
              required binding,
              required endpoint,
              required sign,
              required epoch,
              required routing,
              pairId,
              now,
            }) async {
              runtimeConnections++;
              throw StateError('must not start');
            }),
          ],
        );
        addTearDown(() async {
          final runtime = container.read(hermesE2eRuntimeOwnerProvider);
          container.dispose();
          await runtime.close();
          await repository.settleIconAssignments();
          await db.close();
        });
        final subscription = container.listen(
          hermesE2eRuntimeProvider,
          (_, _) {},
        );
        addTearDown(subscription.close);
        final starting = container.read(hermesE2eRuntimeProvider.future);
        await deleting.future;
        expect(
          container.read(agentRemovalControllerProvider),
          contains('gw-one'),
        );
        expect(runtimeConnections, 0);
        acknowledge.complete();
        final runtime = await starting;
        await pumpEventQueue();
        expect(deletions, 1);
        expect(container.read(agentRemovalControllerProvider), isEmpty);
        expect(runtimeConnections, 0);
        expect(runtime.ownsGateway('gw-one'), isFalse);
        expect(
          (await store().gateways()).keys,
          restartOffline ? ['gw-one'] : isEmpty,
        );
      },
    );
  }

  test(
    'unreadable removal state is logged and never admitted to runtime',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await storage.write(key: record('gw-one', 'state'), value: '{');
      final removal = E2eBindingRemoval(
        store: store(),
        requireCurrent: () {},
        protocolStoreFor: (binding) => SecureProtocolStore(
          identity: identity,
          binding: binding,
          storage: storage,
          requireCurrent: () {},
        ),
        stopBinding: (_) async =>
            fail('unknown state must not erase authority'),
        clearPushTarget: (_) async {},
        publishRemoval: () async {},
      );
      expect((await removal.resumePending(await store().gateways())).keys, [
        'gw-two',
      ]);
      expect(lines.join(), contains('api.agent_removal.failed'));
      expect(lines.join(), contains('errorCode=agent_removal_failed'));
      expect(lines.join(), contains('stage=resume'));
    },
  );

  for (final absent in [false, true]) {
    test(
      'successful removal excludes stale route without errors; absent=$absent',
      () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final stale = await store().gateways();
        final removal = E2eBindingRemoval(
          store: store(),
          requireCurrent: () {},
          protocolStoreFor: (binding) => SecureProtocolStore(
            identity: identity,
            binding: binding,
            storage: storage,
            requireCurrent: () {},
          ),
          stopBinding: (_) async {},
          deleteHostedMailbox: (_) async => true,
          clearPushTarget: (_) async =>
              fail('relay deletion already clears push'),
          publishRemoval: () async {},
        );
        expect(
          await removal.removeHostedBinding('gw-one'),
          AgentRemovalOutcome.removedEverywhere,
        );
        if (absent) await storage.delete(key: record('gw-one', 'state'));
        expect((await removal.resumePending(stale)).keys, ['gw-two']);
        expect(lines.join(), isNot(contains('api.agent_removal.failed')));
        expect(lines.where((line) => line.contains('ERROR')), isEmpty);
      },
    );
  }

  test(
    'protected read failure still logs and excludes the stale route',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final routes = await store().gateways();
      storage.unreadableKey = record('gw-one', 'state');
      final removal = E2eBindingRemoval(
        store: store(),
        requireCurrent: () {},
        protocolStoreFor: (binding) => SecureProtocolStore(
          identity: identity,
          binding: binding,
          storage: storage,
          requireCurrent: () {},
        ),
        stopBinding: (_) async =>
            fail('unreadable state must not erase authority'),
        clearPushTarget: (_) async {},
        publishRemoval: () async {},
      );
      expect((await removal.resumePending(routes)).keys, ['gw-two']);
      expect(lines.join(), contains('api.agent_removal.failed'));
      expect(lines.join(), contains('stage=resume'));
      expect(lines.join(), contains('errorRuntimeType=StateError'));
      expect(lines.join(), contains('errorCode=agent_removal_failed'));
      expect(lines.join(), isNot(contains('private-read-canary')));
    },
  );

  test(
    'unreadable departure journal is logged and other bindings are admitted',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await storage.write(
        key: 'unboundchat.guest.e2e_v1.departures',
        value: '{',
      );
      await storage.write(
        key: record('gw-two', 'state'),
        value: jsonEncode({'v': 1, 'agentRemovalPending': true}),
      );
      SecureProtocolStore storeFor(String binding) => SecureProtocolStore(
        identity: identity,
        binding: binding,
        storage: storage,
        requireCurrent: () {},
      );
      final departure = E2eDeparture(
        journal: SecureProtocolStore.departures(
          identity: identity,
          storage: storage,
          requireCurrent: () {},
        ),
        storeFor: storeFor,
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
            }) async => fail('an unreadable journal must not connect'),
        eraseLocal: (_) async => fail('an unreadable journal must not erase'),
      );
      addTearDown(departure.close);
      var currentChecks = 0;
      final removal = E2eBindingRemoval(
        departure: departure,
        store: store(),
        requireCurrent: () => currentChecks++,
        protocolStoreFor: storeFor,
        stopBinding: (_) async {},
        clearPushTarget: (_) async {},
        publishRemoval: () async {},
      );
      final resumed = <String>[];
      final runnable = await removal.resumePending(
        await store().gateways(),
        remove: (binding) async {
          resumed.add(binding);
          return AgentRemovalOutcome.removedHereOnly;
        },
      );
      await departure.settled;
      expect(runnable.keys, ['gw-one']);
      expect(resumed, ['gw-two']);
      expect(currentChecks, 1);
      final failures = lines.where(
        (line) => line.contains('stage=departure_resume'),
      );
      expect(failures, hasLength(1));
      expect(failures.single, contains('api.e2e_binding_removal.failed'));
      expect(failures.single, contains('errorRuntimeType=FormatException'));
      expect(failures.single, contains('errorCode=e2e_remove_failed'));
      final checks = lines.where(
        (line) => line.contains('stage=departure_check'),
      );
      expect(checks, hasLength(2));
      expect(
        checks,
        everyElement(contains('errorRuntimeType=FormatException')),
      );
    },
  );

  test(
    'failed departure roll-forward keeps its binding out of admission',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await storage.write(
        key: record('gw-one', 'authority'),
        value: jsonEncode({'v': 1, 'endpoint': 'endpoint-one'}),
      );
      final journal = SecureProtocolStore.departures(
        identity: identity,
        storage: storage,
        requireCurrent: () {},
      );
      final future = DateTime.now().millisecondsSinceEpoch + 3600000;
      await journal.transaction((s) async {
        s['rows'] = {
          'endpoint-one': {
            'binding': 'gw-one',
            'endpoint': 'endpoint-one',
            'operationId': 'operation-one',
            'expires': future,
            'next': future,
            'attempts': 0,
            'erased': false,
            'wire': 'wire-one',
          },
        };
      });
      SecureProtocolStore storeFor(String binding) => SecureProtocolStore(
        identity: identity,
        binding: binding,
        storage: storage,
        requireCurrent: () {},
      );
      final erased = <String>[];
      final departure = E2eDeparture(
        journal: journal,
        storeFor: storeFor,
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
            }) async => fail('a local roll-forward must not connect'),
        eraseLocal: (binding) async {
          erased.add(binding);
          throw StateError('local retirement unavailable');
        },
      );
      addTearDown(departure.close);
      var currentChecks = 0;
      final removal = E2eBindingRemoval(
        departure: departure,
        store: store(),
        requireCurrent: () => currentChecks++,
        protocolStoreFor: storeFor,
        stopBinding: (_) async {},
        clearPushTarget: (_) async {},
        publishRemoval: () async {},
      );
      final runnable = await removal.resumePending(
        await store().gateways(),
        remove: (binding) async => fail('$binding is not marked pending'),
      );
      await departure.settled;
      expect(erased, ['gw-one']);
      expect(runnable.keys, ['gw-two']);
      expect(currentChecks, 1);
      final failures = lines.where(
        (line) => line.contains('stage=departure_resume'),
      );
      expect(failures, hasLength(1));
      expect(failures.single, contains('errorRuntimeType=StateError'));
      expect(
        lines.where((line) => line.contains('stage=departure_check')),
        isEmpty,
      );
      expect(
        lines.where(
          (line) =>
              line.contains('api.agent_removal.observed') &&
              line.contains('state=departing'),
        ),
        hasLength(1),
      );
    },
  );

  test('stop failure is logged and preserves protected authority', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final removal = E2eBindingRemoval(
      store: store(),
      requireCurrent: () {},
      stopBinding: (id) async => throw StateError('stop_failure'),
      clearPushTarget: (id) async => fail('must not clear'),
      publishRemoval: () async => fail('must not publish'),
    );
    await expectLater(removal.removeBinding('gw-one'), throwsStateError);
    expect((await store().gateways()).keys, ['gw-one', 'gw-two']);
    expect(lines.join(), contains('api.e2e_binding_removal.failed'));
    expect(lines.join(), contains('errorCode=e2e_remove_failed'));
  });

  test(
    'protected commit failure logs a code and retry finishes removal',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final removal = E2eBindingRemoval(
        store: store(),
        requireCurrent: () {},
        stopBinding: (_) async {},
        clearPushTarget: (_) async {},
        publishRemoval: () async {},
      );
      storage.failAt = 2;
      await expectLater(removal.removeBinding('gw-one'), throwsStateError);
      expect(lines.join(), contains('api.e2e_binding_removal.failed'));
      expect(lines.join(), contains('errorCode=e2e_remove_failed'));
      storage.failAt = null;
      await removal.removeBinding('gw-one');
      expect((await store().gateways()).keys, ['gw-two']);
    },
  );

  test(
    'removal retains saved chats and transcripts just like legacy revoke',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final repository = DriftHermesMessengerRepository(db);
      addTearDown(() async {
        await repository.settleIconAssignments();
        await db.close();
      });
      final chat = await repository.bindChannel(
        gatewayId: 'gw-one',
        localDeviceId: 'device',
        channelId: 'legacy',
        displayName: 'Private chat canary',
      );
      await repository.queueText(
        conversationId: chat.conversationId,
        text: 'Private transcript canary',
      );
      final conversations = await db.select(db.conversations).get();
      final messages = await db.select(db.messages).get();
      final removal = E2eBindingRemoval(
        store: store(),
        requireCurrent: () {},
        stopBinding: (_) async {},
        clearPushTarget: (_) async {},
        publishRemoval: () async {},
      );
      await removal.removeBinding('gw-one');
      expect(await db.select(db.conversations).get(), conversations);
      expect(await db.select(db.messages).get(), messages);
      expect(
        (await repository.loadConversationBinding(
          chat.conversationId,
        )).gatewayId,
        'gw-one',
      );
    },
  );

  for (final failAt in [1, 2, 3, 4, 5]) {
    test(
      'migrated source stays fenced across removal failure at write $failAt',
      () async {
        const source = 'gw-legacy-source';
        await storage.write(
          key: registry,
          value: jsonEncode({
            'gw-one': {...route(), 'legacySource': source},
            'gw-two': route(),
          }),
        );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        storage.writes = 0;
        storage.failAt = failAt;
        await expectLater(store().removeBinding('gw-one'), throwsStateError);
        expect(lines.join(), contains('event=api.e2e_binding_removal.failed'));
        expect(lines.join(), contains('errorCode=e2e_remove_failed'));
        if (failAt == 1) {
          expect(lines.join(), contains('stage=legacy_source_fence'));
          expect(await storage.read(key: record(source, 'state')), isNull);
        } else {
          expect(
            lines.any(
              (line) =>
                  line.contains('event=api.e2e_binding_removal.ok') &&
                  line.contains('stage=legacy_source_fence') &&
                  line.contains('reason=migrated_source_retired'),
            ),
            isTrue,
          );
          expect(
            jsonDecode((await storage.read(key: record(source, 'state')))!),
            {'v': 1, 'retired': true},
          );
        }
        expect(lines.join(), isNot(contains(source)));
        expect(lines.join(), isNot(contains('injected_storage_failure')));
        storage.failAt = null;
        final reopened = store();
        await expectLater(
          reopened.requireLegacy(source),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'code',
              'downgrade_refused',
            ),
          ),
        );
        await reopened.requireLegacy('gw-never-migrated');
        // Before the removal intent commits, retry must preserve the already
        // retired source instead of attempting to retire it a second time.
        await reopened.removeBinding('gw-one');
        await reopened.removeBinding('gw-one');
        expect((await reopened.gateways()).keys, ['gw-two']);
        await expectLater(store().requireLegacy(source), throwsFormatException);
      },
    );
  }

  for (final failAt in [1, 2, 3, 4]) {
    test(
      'restart recovers an interrupted protected commit at write $failAt',
      () async {
        storage.failAt = failAt;
        await expectLater(store().removeBinding('gw-one'), throwsStateError);
        storage.failAt = null;
        final routes = await store().gateways();
        // Before the intent commits, all old state survives. After it commits,
        // readers finish removal before exposing any routes.
        expect(routes.keys, failAt == 1 ? ['gw-one', 'gw-two'] : ['gw-two']);
        for (final kind in ['state', 'authority']) {
          final value = jsonDecode(
            (await storage.read(key: record('gw-one', kind)))!,
          );
          expect(
            value,
            failAt == 1
                ? {'v': 1, 'private': 'gw-one'}
                : {'v': 1, 'retired': true},
          );
        }
        expect(
          jsonDecode((await storage.read(key: record('gw-two', 'state')))!),
          {'v': 1, 'private': 'gw-two'},
        );
      },
    );
  }
}

class FailingStorage extends FlutterSecureStorage {
  int writes = 0;
  int? failAt;
  bool failPersistently = false;
  bool commitBeforeFailure = false;
  String? unreadableKey;
  int readFailuresAfterWriteFailure = 0;
  int remainingReadFailures = 0;
  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (key == unreadableKey) {
      if (remainingReadFailures > 0) {
        remainingReadFailures--;
        if (remainingReadFailures == 0) unreadableKey = null;
      }
      throw StateError('private-read-canary');
    }
    return super.read(
      key: key,
      iOptions: iOptions,
      aOptions: aOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    );
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    writes++;
    if (writes == failAt ||
        (failPersistently && failAt != null && writes >= failAt!)) {
      if (commitBeforeFailure) {
        await super.write(key: key, value: value);
      }
      if (readFailuresAfterWriteFailure != 0) {
        unreadableKey = key;
        remainingReadFailures = readFailuresAfterWriteFailure;
      }
      throw StateError('injected_storage_failure');
    }
    await super.write(
      key: key,
      value: value,
      iOptions: iOptions,
      aOptions: aOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    );
  }
}

class DepartureMailbox implements HermesMailboxSession {
  DepartureMailbox(this.frameCode);
  final String? frameCode;
  int connections = 0, fetches = 0, closes = 0;
  final wires = <List<int>>[];
  Completer<Map<String, dynamic>>? reply;
  void Function()? onPublish;
  @override
  Future<void> publish(List<int> wire) async {
    wires.add(wire);
    onPublish?.call();
  }

  @override
  Future<Map<String, dynamic>> next() async =>
      reply?.future ??
      Future.value(
        frameCode == null
            ? {'type': 'stored'}
            : {'type': 'error', 'code': frameCode},
      );
  @override
  void send(Map<String, dynamic> frame) {
    fetches++;
    fail('no fetch or encrypted reply allowed');
  }

  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async => throw UnimplementedError();
  @override
  Future<void> close() async {
    closes++;
  }
}

class RuleDepartureMailbox extends DepartureMailbox {
  RuleDepartureMailbox(this.list, this.endpoint, this.through) : super(null);
  final Map<String, dynamic> list;
  final String endpoint;
  final int through;
  final accepted = <Map<String, dynamic>>[];
  Map<String, dynamic> response = {};
  Future<void> Function(List<int>)? beforePublish;
  bool dropStoredOnce = false;
  @override
  Future<void> publish(List<int> wire) async {
    wires.add(wire);
    await beforePublish?.call(wire);
    final envelope = protocolMap(parseCanonical(wire));
    final result = await Process.run('bun', [
      'test/unit/services/e2e/departure_relay_fixture.ts',
      jsonEncode({
        'list': list,
        'endpoint': endpoint,
        'through': through,
        'accepted': accepted,
        'wire': envelope,
      }),
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    response = protocolMap(jsonDecode(result.stdout.toString()));
    if (response['type'] == 'stored' &&
        !accepted.any((e) => e['header']['id'] == envelope['header']['id'])) {
      accepted.add(envelope);
    }
  }

  @override
  Future<Map<String, dynamic>> next() async {
    if (response['type'] == 'stored' && dropStoredOnce) {
      dropStoredOnce = false;
      throw const SocketException('private-lost-receipt-canary');
    }
    return response;
  }
}
