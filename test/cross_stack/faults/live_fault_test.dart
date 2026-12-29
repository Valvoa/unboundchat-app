// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

import '../../unit/services/e2e/cross_stack/live_app.dart';

Matcher rejectsCode(String code) => throwsA(
  isA<FormatException>().having((error) => error.message, 'code', code),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  final inputPath = Platform.environment['CROSS_STACK_INPUTS'];
  test(
    'seeded faults use the real cross-stack world',
    () async {
      final inputs = protocolMap(
        jsonDecode(File(inputPath!).readAsStringSync()),
      );
      installFileStorage(inputs['root'] as String);
      final app = LiveApp(inputs);
      app.http.idleTimeout = Duration.zero;
      addTearDown(app.close);
      await app.pair();
      app.qr['url'] = inputs['appProxy'];
      await app.connect();
      final conversations = await app.wait(
        (m) => m['operation'] == 'conversations_result',
      );
      final channel = conversations['body']['conversations'][0]['channelId'];
      final accepted = <String>{};
      var index = 0;
      var failures = 0;
      Future<Map<String, dynamic>> supervisor(
        String path,
        String id, [
        Map<String, dynamic> extra = const {},
      ]) => app.json('${inputs['supervisor']}$path', {'id': id, ...extra});
      Future<void> settle() async {
        await deadline(() async {
          for (;;) {
            final rows = (await app.control('/state'))['actions'] as List;
            if (accepted.every(
              (id) => rows.any(
                (r) =>
                    r['id'] == id &&
                    ['acknowledged', 'outcome_unknown'].contains(r['state']),
              ),
            )) {
              return;
            }
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        }());
      }

      Future<void> invariants() async {
        final rows = (await app.control('/state'))['actions'] as List;
        expect(
          accepted.every((id) => rows.where((r) => r['id'] == id).length == 1),
          isTrue,
          reason: 'no_lost_accepted_ids',
        );
        final effects = protocolMap(
          jsonDecode(File('${inputs['root']}/effects.json').readAsStringSync()),
        );
        expect(
          (effects['counts'] as Map).values.every((n) => n == 1),
          isTrue,
          reason: 'no_duplicate_dispatch',
        );
        expect(
          (effects['tools'] as Map).values.every((n) => n == 1),
          isTrue,
          reason: 'no_duplicate_test_effect',
        );
        expect(
          accepted.containsAll((effects['counts'] as Map).keys),
          isTrue,
          reason: 'no_foreign_stock_admission',
        );
        expect(
          accepted.containsAll((effects['tools'] as Map).keys),
          isTrue,
          reason: 'no_foreign_test_effect',
        );
        for (final id in accepted) {
          final row = rows.singleWhere((r) => r['id'] == id);
          expect(
            ['acknowledged', 'outcome_unknown'],
            contains(row['state']),
            reason: 'accepted_work_has_an_explicit_saved_outcome',
          );
          if (!(effects['counts'] as Map).containsKey(id)) {
            expect(
              row['state'],
              'outcome_unknown',
              reason: 'unobserved_dispatch_cannot_claim_handoff',
            );
          }
        }
        final events = app.messages
            .where((m) => m['operation'] == 'event')
            .map((m) => m['body']['eventId'])
            .toList();
        expect(
          events.toSet().length,
          events.length,
          reason: 'no_duplicate_app_event',
        );
      }

      Future<void> repairedReply(String text) async {
        // Stop the polling loop itself on timeout. A detached read loop would
        // race teardown after a deliberately broken recovery proof.
        final elapsed = Stopwatch()..start();
        while (elapsed.elapsed < const Duration(seconds: 25)) {
          if (app.messages.any(
            (m) =>
                m['operation'] == 'event' &&
                m['body']['content'] == 'echo:$text',
          )) {
            return;
          }
          await app.fetch();
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        throw TimeoutException('recovery_outcome_unknown');
      }

      final familyClients = <ProtocolClient>[];
      final familyStores = <SecureProtocolStore>[];
      final familyEnvelopes = <Map<String, dynamic>>[];
      final familyAdmissions = <int>[];
      Future<void> checkDartFamilyRoutes() async {
        if (familyClients.isEmpty) {
          final fixtures =
              jsonDecode(
                    File(
                      '${inputs['root']}/family-private.json',
                    ).readAsStringSync(),
                  )
                  as List;
          for (final raw in fixtures) {
            final f = protocolMap(raw);
            final index = familyClients.length;
            familyAdmissions.add(0);
            final store = SecureProtocolStore(
              identity: const LocalDataIdentity.guest(),
              binding: f['binding'] as String,
              requireCurrent: () {},
            );
            final key = await Ed25519().newKeyPairFromSeed(
              unhex(f['signingSeed'] as String),
            );
            final client = ProtocolClient(
              store: store,
              endpoint: f['endpoint'] as String,
              recipientKey: await HpkeRecipient.fromSeed(
                unhex(f['encryptionSeed'] as String),
              ),
              sign: (bytes) => Ed25519().sign(bytes, keyPair: key),
              validatePayload: (payload, sender) {
                familyAdmissions[index]++;
              },
            );
            final list = protocolMap(f['list']);
            await client.installList(list, list['body']['owner_key'] as String);
            final envelope = protocolMap(f['envelope']);
            // A valid self-binding envelope proves the receiver can admit data.
            expect(await client.receive(canonical(envelope)), isNotNull);
            expect(familyAdmissions[index], 1);
            familyClients.add(client);
            familyStores.add(store);
            familyEnvelopes.add(envelope);
          }
        }
        var pairs = 0;
        for (var source = 0; source < 4; source++) {
          for (var target = 0; target < 4; target++) {
            if (source == target) {
              continue;
            }
            pairs++;
            final store = familyStores[target];
            final before = await store.transaction(
              (state) async => jsonEncode(state),
            );
            await expectLater(
              familyClients[target].receive(canonical(familyEnvelopes[source])),
              throwsA(
                isA<FormatException>().having(
                  (e) => e.message,
                  'code',
                  'stale_epoch',
                ),
              ),
            );
            expect(
              await store.transaction((state) async => jsonEncode(state)) ==
                  before,
              isTrue,
              reason: 'foreign_binding_cannot_change_app_pins_inbox_or_ack',
            );
            expect(
              familyAdmissions[target],
              1,
              reason: 'foreign_content_never_reaches_app_projection',
            );
          }
        }
        expect(pairs, 12);
      }

      for (final raw in inputs['cases']) {
        final c = protocolMap(raw);
        final id = c['id'] as String;
        index++;
        var status = 'passed';
        var reason = 'recovered_exact_ids_once';
        try {
          if (c['operation'] == 'clock') {
            for (final offset in [-86400000, -300000, 300000, 86400000]) {
              final now = (app.qr['issued'] as int) + offset;
              if (offset == 300000) {
                expect(
                  parsePairingQr(canonical(app.qr), now)['expires'],
                  app.qr['expires'],
                );
              } else {
                expect(
                  () => parsePairingQr(canonical(app.qr), now),
                  rejectsCode('pair_expired'),
                );
              }
            }
            expect(
              () => parsePairingQr(canonical(app.qr), app.qr['expires'] as int),
              rejectsCode('pair_expired'),
            );
            final snapshot = jsonEncode(await app.snapshot());
            // Time does not reset the real receive replay cursor.
            final old = await app.fetchRaw(after: 0);
            await expectLater(
              app.client.receive(canonical(old.first)),
              rejectsCode('replay_rejected'),
            );
            expect(jsonEncode(await app.snapshot()), snapshot);
            final clock = protocolMap(
              jsonDecode(
                File('${inputs['root']}/clock-result.json').readAsStringSync(),
              ),
            );
            expect(clock['status'], 'passed');
            reason = 'independent_endpoint_clocks_expiry_and_replay_refused';
            if (clock['futureChallengeAccepted'] != 0) {
              expect(clock['futureChallengeAccepted'], 2);
              status = 'known_failure';
              reason =
                  'connector/src/e2e/mailbox.ts:235 LocalMailbox.authenticate checks expiry but not issued<=now; backward mailbox clock admits a future challenge';
            }
          } else if (c['operation'] == 'family') {
            final family = protocolMap(
              jsonDecode(
                File('${inputs['root']}/family-result.json').readAsStringSync(),
              ),
            );
            expect(family['pairs'], 12);
            expect(family['foreignContent'], 0);
            expect(family['sessionReads'], 0);
            expect(family['effects'], 0);
            expect(family['acceptedActions'], 0);
            await checkDartFamilyRoutes();
            reason = '12_directed_family_routes_refused_before_admission';
          } else {
            final isProcess = c.containsKey('process');
            final count = c['mode'] == 'reorder' ? 2 : 1;
            final identities = List.generate(count, (_) => uuid());
            final texts = List.generate(
              count,
              (n) => 'cross-stack-private-fault$index${n == 0 ? 'a' : 'b'}',
            );
            if (isProcess || c['link'] == 'connector') {
              await supervisor('/arm', id, {
                'actionId': identities.first,
                'marker': texts.first,
              });
            }
            final wires = <Map<String, dynamic>>[];
            for (var n = 0; n < count; n++) {
              final text = texts[n];
              final actionId = identities[n];
              final sent = await app.send('actions', {
                'type': 'send_text',
                'channelId': channel,
                'conversationId': uuid(),
                'clientMessageId': actionId,
                'text': text,
              });
              wires.add(sent);
              accepted.add(actionId);
            }
            if (isProcess) {
              final result = await supervisor('/restart', id);
              expect(result['signal'], 'SIGKILL');
              expect(result['exitCode'], -9);
              expect(result['boundary'], c['point']);
              await app.connect();
              await settle();
              for (final wire in wires) {
                await app.wait((m) => m['request_id'] == wire['request_id']);
              }
              if (inputs['fullGateway'] == true && c['point'] != 'before_ack') {
                final effects = protocolMap(
                  jsonDecode(
                    File('${inputs['root']}/effects.json').readAsStringSync(),
                  ),
                );
                expect(
                  effects['tools'][identities.first],
                  1,
                  reason:
                      'reply_and_mid_stream_boundaries_follow_one_tool_effect',
                );
              }
              // Reopening/reconnecting must never retry unclear tool execution.
              await app.connect();
              await Future<void>.delayed(const Duration(milliseconds: 400));
              await app.fetch();
              final evidence = await supervisor('/clear', id);
              expect(
                evidence['hermes']['maxInboundCopies'],
                lessThanOrEqualTo(1),
                reason: 'unknown_is_never_automatically_redispatched',
              );
              reason =
                  'SIGKILL_at_${c['point']}_accepted_ids_retained_no_retry';
            } else {
              if (c['link'] == 'app') {
                // Wait for the tool and connector ACK while withholding app fetch.
                await settle();
                await supervisor('/arm', id);
              }
              if (c['mode'] == 'drop') {
                final through = await app.through;
                final rows = await app.fetchRaw();
                expect(rows, isEmpty);
                expect(await app.through, through);
                for (final text in texts) {
                  expect(
                    app.messages.any(
                      (m) => m['body']?['content'] == 'echo:$text',
                    ),
                    isFalse,
                  );
                }
              } else if (c['mode'] == 'reorder') {
                final before = jsonEncode(await app.snapshot());
                final rows = await app.fetchRaw();
                expect(rows.length, greaterThan(1));
                await expectLater(
                  app.client.receive(canonical(rows.first)),
                  rejectsCode('sequence_gap'),
                );
                expect(jsonEncode(await app.snapshot()), before);
              } else if (['cut', 'close', 'abort'].contains(c['mode'])) {
                await expectLater(app.fetchRaw(), throwsA(anything));
                await app.connect();
              } else if (c['mode'] == 'partition' && c['link'] == 'app') {
                final through = await app.through;
                final waiting = app.fetch();
                await Future<void>.delayed(const Duration(milliseconds: 150));
                expect(
                  await app.through,
                  through,
                  reason: 'partition_is_not_delivery',
                );
                await waiting;
              }
              // Heal the exact persisted envelopes, without reissuing an action.
              // The env switch keeps withholding only in deliberate red runs.
              final needsHeal = [
                'drop',
                'reorder',
                'cut',
                'close',
                'abort',
              ].contains(c['mode']);
              final faultState = needsHeal
                  ? await supervisor('/clear', id)
                  : <String, dynamic>{};
              if (id == 'M04.drop' ||
                  c['link'] == 'app' &&
                      [
                        'reorder',
                        'cut',
                        'close',
                        'abort',
                      ].contains(c['mode'])) {
                expect(faultState[c['link']]['hits'], greaterThan(0));
              }
              for (final text in texts) {
                await repairedReply(text);
              }
              if (c['link'] == 'connector' ||
                  [
                    'partition',
                    'delay',
                    'duplicate',
                    'slow_loris',
                  ].contains(c['mode'])) {
                // These faults must get a chance to run before clearing them.
                // /clear preserves hit counters until the next arm.
                expect(
                  (await supervisor('/clear', id))[c['link']]['hits'],
                  greaterThan(0),
                );
              }
              await settle();
              final effects = protocolMap(
                jsonDecode(
                  File('${inputs['root']}/effects.json').readAsStringSync(),
                ),
              );
              expect(
                identities.every((id) => effects['counts'][id] == 1),
                isTrue,
              );
              if (inputs['fullGateway'] == true) {
                expect(
                  identities.every((id) => effects['tools'][id] == 1),
                  isTrue,
                  reason: 'completed_reply_requires_one_counted_effect',
                );
              }
            }
          }
        } catch (error, stack) {
          failures++;
          status = error is TimeoutException ? 'skip' : 'failed';
          reason = error is TimeoutException
              ? 'timeout_UNKNOWN_no_action_retry'
              : 'assertion_or_transport_${error.runtimeType}';
          // The exception text can hold test content. Only a type reaches reports.
          stdout.writeln('CROSS_STACK FAULT ERROR $id: ${error.runtimeType}');
          stdout.writeln(stack.toString().split('\n').take(5).join('\n'));
        }
        try {
          await invariants();
        } catch (error) {
          failures++;
          status = 'failed';
          reason = 'global_invariant_${error.runtimeType}';
        }
        final states = (await app.control('/state'))['actions'] as List;
        await app.json('${inputs['supervisor']}/case', {
          'id': id,
          'acceptedCount': accepted.length,
          'actionStates': {
            for (final name in [
              'accepted',
              'dispatching',
              'acknowledged',
              'outcome_unknown',
            ])
              name: states.where((r) => r['state'] == name).length,
          },
          'status': status,
          'reason': reason,
          'invariants': ['passed', 'known_failure'].contains(status)
              ? 'accepted_ids_retained_effects_at_most_once'
              : 'not_qualified',
        });
        await supervisor('/clear', id);
      }
      expect(failures, 0, reason: 'fault_cases_must_not_silently_skip');
      stdout.writeln(
        'CROSS_STACK FAULTS PASS: ${inputs['cases'].length} named cases; seed=${inputs['seed']}',
      );
    },
    skip: inputPath == null ? 'Requires bash test/cross_stack/run.sh' : false,
    timeout: const Timeout(Duration(minutes: 9)),
  );
}
