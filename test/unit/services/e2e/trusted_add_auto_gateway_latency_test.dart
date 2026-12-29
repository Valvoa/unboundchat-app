// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/add_code_refresh.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_transport.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

class _NoDuplicateProposal implements HermesMailboxSession {
  _NoDuplicateProposal(this.inner, {this.allowReplay = false});
  final RuntimeTestMailbox inner;
  final bool allowReplay;
  @override
  void send(Map<String, dynamic> frame) => inner.send(frame);
  @override
  Future<Map<String, dynamic>> next() => inner.next();
  @override
  Future<void> publish(List<int> wire) async {
    await inner.publish(wire);
    if (!allowReplay && inner.keyProposals.length > 1) {
      throw StateError('duplicate_proposal');
    }
  }

  @override
  Future<void> close() => inner.close();
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) => inner.blob(method, file, index, sealed: sealed);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final mode in ['valid', 'tampered', 'conflict', 'limit']) {
    test('cached r7 notice waits for decoder acceptance: $mode', () async {
      final tamper = mode == 'tampered';
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      final old = actor.transport.protocol;
      final protocol = ProtocolClient(
        store: old.store,
        endpoint: old.endpoint,
        recipientKey: old.recipientKey,
        sign: old.sign,
        validatePayload: old.validatePayload,
        keys: old.keys,
        addAutoEnabled: true,
      );
      await old.store.transaction((s) async => s.remove('r7AcceptedIdentity'));
      final state = await old.store.readSnapshot();
      final device = await old.keys!.publicDevice();
      const group = 'abababababababababababababababab';
      await old.store.transaction((s) async {
        s['addAutoContentBlocked'] = false;
        s['addAuto'] = {
          'owner': false,
          'group': group,
          'state': 'paired',
          'device': device,
          'intent': 1,
          'generation': 1,
          'fence': null,
        };
      });
      final envelope = await buildEnvelope(
        {
          'v': 1,
          'mode': 'e2e_v1',
          'binding': old.store.binding,
          'epoch': 1,
          'seq': 1,
          'sender': state['list']['body']['connector']['id'],
          'id': 'cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd',
          'time': 1,
          'notify_class': 'silent',
          'bucket': 1024,
          'nonce': hex(randomBytes(12)),
          'recipients': [
            {'id': device['id'], 'key_id': device['key_id']},
          ],
        },
        {
          'kind': 'trusted_add_auto_v1',
          'revision': 7,
          'operation': 'status_changed',
          'body': {
            ...TrustedAddAuto.mode,
            'group_id': group,
            'binding': old.store.binding,
          },
        },
        {
          'body': <String, dynamic>{
            ...protocolMap(state['list']['body']),
            'devices': [device],
          },
        },
        f.mailbox.connector.sign,
      );
      if (tamper) {
        final bytes = unhex(envelope['ciphertext']);
        bytes[0] ^= 1;
        envelope['ciphertext'] = hex(bytes);
      }
      f.mailbox.frames.add({
        'type': 'add_auto_notice',
        'group_id': group,
        'envelope': envelope,
      });
      final gateway = HermesE2eGateway(
        transport: HermesE2eTransport(protocol: protocol, mailbox: f.mailbox),
        mailbox: f.mailbox,
        apply: actor.apply,
        requireCurrent: () {},
      );
      addTearDown(gateway.close);
      var delivered = 0;
      final subscription = AddCodeDelivery.evidence(
        old.store.binding,
        group,
      ).listen((_) => delivered++);
      addTearDown(subscription.cancel);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      if (mode == 'conflict' || mode == 'limit') {
        if (mode == 'conflict') {
          f.mailbox.frames.add({
            'type': 'add_auto_notice',
            'group_id': group,
            'envelope': {...envelope, 'ciphertext': '00' * 1040},
          });
        } else {
          f.mailbox.frames.clear();
          for (var batch = 0; batch < 2; batch++) {
            for (var i = 0; i < 64; i++) {
              f.mailbox.frames.add({
                'type': 'add_auto_notice',
                'group_id': group,
                'envelope': {
                  ...envelope,
                  'header': {
                    ...protocolMap(envelope['header']),
                    'id': (batch * 64 + i + 1)
                        .toRadixString(16)
                        .padLeft(32, '0'),
                  },
                },
              });
            }
            await gateway.poll();
          }
          f.mailbox.frames.add({
            'type': 'add_auto_notice',
            'group_id': group,
            'envelope': envelope,
          });
        }
        await expectLater(gateway.poll(), throwsFormatException);
        final code = mode == 'conflict'
            ? 'idempotency_conflict'
            : 'limit_exceeded';
        expect(
          logs.any(
            (line) =>
                line.contains('event=add_auto.notice.blocked') &&
                line.contains('errorRuntimeType=FormatException') &&
                line.contains('errorCode=$code'),
          ),
          true,
        );
        expect(delivered, 0);
        return;
      }
      await gateway.poll();
      expect(delivered, 0);
      expect((await old.store.readSnapshot())['r7AcceptedIdentity'], isNull);
      final request = gateway.request('protocol', {
        'maxVersion': 3,
        'accept': <String>[],
      });
      if (tamper) {
        await expectLater(request, throwsFormatException);
        expect(delivered, 0);
        expect(
          logs.any(
            (line) =>
                line.contains('event=add_auto.notice.blocked') &&
                line.contains('errorRuntimeType=FormatException') &&
                line.contains('errorCode='),
          ),
          true,
        );
      } else {
        await request;
        await Future<void>.delayed(Duration.zero);
        expect(delivered, 1);
      }
    });
  }

  for (final mode in [
    'erase_failure',
    'early_echo',
    'late_echo',
    'delivered_echo',
    'lost_echo',
    'poll_race',
  ]) {
    test('r7 survivor proposal latency: $mode', () async {
      final eraseFails = mode == 'erase_failure';
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      final mailbox = _NoDuplicateProposal(
        f.mailbox,
        allowReplay: mode == 'lost_echo',
      );
      final old = actor.transport.protocol;
      final transport = HermesE2eTransport(
        protocol: mode == 'poll_race'
            ? ProtocolClient(
                store: old.store,
                endpoint: old.endpoint,
                recipientKey: old.recipientKey,
                sign: old.sign,
                validatePayload: old.validatePayload,
                keys: old.keys,
                addAutoEnabled: true,
              )
            : old,
        mailbox: mailbox,
      );
      final store = transport.protocol.store;
      final state = await store.readSnapshot();
      const id = 'abababababababababababababababab';
      final plan = {
        'plan_id': id,
        'clientActionId': id,
        'next_epoch': state['list']['body']['epoch'] + 1,
        'previous': state['listHash'],
        'remove': <Object?>[],
        'added': null,
        'proposals': <Object?>[],
        'candidate_hash': null,
      };
      final gateway = HermesE2eGateway(
        transport: transport,
        mailbox: mailbox,
        requireCurrent: () {},
        apply: (payload) async {
          if (payload['operation'] != 'membership_plan') return null;
          if ((await store.readSnapshot())['normalProposal'] == id) return null;
          // Model the runtime's already verified, durable staging boundary.
          final proposal = await transport.protocol.keys!.proposeRotation(
            id,
            plan['next_epoch'] as int,
            plan['previous'] as String,
            retainAddCodeEvidence: true,
          );
          await store.transaction((s) async {
            s['normalProposal'] = id;
            s['r7Survivors'] = {
              id: {'proposal': proposal},
            };
          });
          await transport.enqueue('key_proposal', {
            'plan_id': id,
            'proposal': proposal,
          }, requestId: 'cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd');
          return null;
        },
      );
      addTearDown(gateway.close);
      await f.mailbox.reply('membership_plan', plan);
      if (eraseFails) f.mailbox.eraseErrorCode = 'unavailable';
      f.mailbox.mailboxOperations.clear();
      if (eraseFails) {
        await expectLater(gateway.poll(), throwsFormatException);
        expect(f.mailbox.keyProposals, hasLength(1));
        expect(
          f.mailbox.mailboxOperations.indexOf('publish'),
          lessThan(f.mailbox.mailboxOperations.indexOf('erase')),
        );
      } else {
        await gateway.poll();
        final proposal = f.mailbox.keyProposals.single['proposal'];
        final accepted = {
          ...plan,
          'proposals': [
            proposal,
            if (mode == 'poll_race')
              for (final member in [
                state['list']['body']['connector'],
                ...state['list']['body']['devices'] as List,
              ].where((d) => d['id'] != transport.protocol.endpoint))
                <String, dynamic>{
                  ...proposal,
                  'body': {
                    ...protocolMap(proposal['body']),
                    'endpoint_id': member['id'],
                  },
                },
          ],
        };
        if (mode == 'early_echo' || mode == 'poll_race') {
          await f.mailbox.reply('membership_plan', accepted);
          await gateway.poll();
        }
        Future<void>? racingPoll;
        if (mode == 'poll_race') {
          await store.transaction((s) async {
            s['addAuto'] = {
              'owner': true,
              'approvalAcknowledged': true,
              'intent': 1,
              'generation': 1,
              'start': {
                'body': {'plan_id': id},
              },
            };
          });
          f.mailbox.mailboxOperations.clear();
          AppLogger.instance.installSessionSink((line) {
            if (line.contains('state=cached') &&
                line.contains('operation=key_proposal')) {
              racingPoll ??= gateway.poll();
            }
          });
          addTearDown(AppLogger.instance.clearSessionSink);
        }
        if (mode == 'delivered_echo' || mode == 'lost_echo') {
          // Model delivery ACK compaction while the exact request still owns
          // its pending reply. Delivery alone must never count as acceptance.
          await store.transaction((s) async {
            (s['outbox'] as List).removeWhere(
              (row) => row['requestId'] == 'cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd',
            );
          });
          if (mode == 'delivered_echo') {
            await f.mailbox.reply(
              'membership_plan',
              accepted,
              requestId: 'cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd',
            );
          }
        }
        final result = expectLater(
          gateway.request('key_proposal', {
            'plan_id': id,
            'proposal': proposal,
          }),
          completion(accepted),
        );
        if (mode == 'late_echo' || mode == 'lost_echo') {
          for (var i = 0; i < 100; i++) {
            await Future<void>.delayed(Duration.zero);
          }
          await f.mailbox.reply(
            'membership_plan',
            accepted,
            requestId: 'cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd',
          );
        }
        await result;
        if (mode == 'poll_race') {
          await racingPoll;
          expect(racingPoll, isNotNull);
          expect(f.mailbox.mailboxOperations, isNot(contains('fetch')));
          // The continuation yields only once; recovery still polls afterward.
          await gateway.poll();
          expect(f.mailbox.mailboxOperations, contains('fetch'));
        }
        expect(f.mailbox.keyProposals, hasLength(mode == 'lost_echo' ? 2 : 1));
      }
    });
  }
}
