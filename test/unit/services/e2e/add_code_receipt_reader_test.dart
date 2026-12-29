// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/add_code_refresh.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_transport.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final prepared in [false, true]) {
    for (final idle in prepared ? [true] : [false, true]) {
      for (final forged in [false, true]) {
        for (final pushedProposal
            in prepared && !forged ? [false, true] : [false]) {
          test(
            'notice reader prepared=$prepared idle=$idle forged=$forged proposal=$pushedProposal',
            () async {
              FlutterSecureStorage.setMockInitialValues({});
              final logs = <String>[];
              AppLogger.instance.installSessionSink(logs.add);
              addTearDown(AppLogger.instance.clearSessionSink);
              SecureProtocolStore store(
                String binding,
                ProtocolRecord record,
              ) => SecureProtocolStore(
                identity: const LocalDataIdentity.guest(),
                binding: binding,
                record: record,
                requireCurrent: () {},
              );
              final keys = BindingKeys(
                store('gw-receipt', ProtocolRecord.authority),
              );
              final connector = BindingKeys(
                store('gw-connector', ProtocolRecord.authority),
              );
              final device = await keys.create(owner: true, admin: true);
              final server = await connector.create();
              final owner = (await keys.ownerPublicKey())!;
              final unsigned = {
                'body': {
                  'v': 1,
                  'binding': 'gw-receipt',
                  'epoch': 1,
                  'previous': '00' * 32,
                  'owner_key': owner,
                  'connector': server,
                  'devices': [device],
                },
                'signer': 'owner',
              };
              final list = {
                ...unsigned,
                'signature': hex(
                  (await keys.sign([
                    ...domain('device-list'),
                    ...canonical(unsigned),
                  ], owner: true)).bytes,
                ),
              };
              final state = store('gw-receipt', ProtocolRecord.state);
              await state.transaction((s) async {
                await pinDeviceList(s, list, owner);
                s['appScope'] = <String, dynamic>{};
              });
              final applied = <Map<String, dynamic>>[];
              final protocol = ProtocolClient(
                store: state,
                keys: keys,
                endpoint: device['id'],
                recipientKey: await keys.recipient(),
                sign: keys.sign,
                validatePayload: (p, sender) {
                  if (prepared && sender != device['id']) {
                    validateHermesE2ePayload(
                      p,
                      sender: sender,
                      endpoint: device['id'],
                      connector: server['id'],
                      binding: state.binding,
                    );
                  }
                },
              );
              final pair = '11' * 16;
              final evidence = <String, dynamic>{
                'pair_id': pair,
                'offer_hash': '22' * 32,
                'plan_binding': null,
                'list': null,
                'receipt': null,
                'terminal': null,
              };
              Map<String, dynamic>? plan;
              Map<String, dynamic>? proposal;
              if (prepared) {
                final added = await BindingKeys(
                  store('gw-joining', ProtocolRecord.authority),
                ).create();
                final bindingBody = <String, dynamic>{
                  'extension': 'trusted_add_code_v1',
                  'revision': 6,
                  'binding': state.binding,
                  'plan_id': '66' * 16,
                  'pair_id': pair,
                  'offer_hash': '22' * 32,
                  'invitation_hash': '22' * 32,
                  'transcript_hash': '22' * 32,
                  'approval_hash': '22' * 32,
                  'b_confirmation_hash': '22' * 32,
                  'predecessor_epoch': 1,
                  'predecessor_hash': (await state.readSnapshot())['listHash'],
                  'next_epoch': 2,
                  'device': added,
                  'expires': DateTime.now().millisecondsSinceEpoch + 600000,
                };
                final binding = {
                  'body': bindingBody,
                  'signature': hex(
                    (await connector.sign(
                      TrustedAddCode.signaturePayload(
                        'plan-binding',
                        bindingBody,
                      ),
                    )).bytes,
                  ),
                };
                plan = {
                  'plan_id': bindingBody['plan_id'],
                  'clientActionId': '55' * 16,
                  'next_epoch': 2,
                  'previous': bindingBody['predecessor_hash'],
                  'remove': [],
                  'added': added,
                  'proposals': [],
                  'candidate_hash': null,
                  'plan_binding': binding,
                };
                if (pushedProposal) {
                  proposal = await keys.proposeRotation(
                    bindingBody['plan_id'] as String,
                    2,
                    bindingBody['predecessor_hash'] as String,
                  );
                  plan['proposals'] = [proposal];
                }
                evidence.addAll({
                  'state': 'staging',
                  'proof': null,
                  'readiness': null,
                  'comparison': null,
                  'approval': null,
                  'approval_hash': null,
                  'plan_id': bindingBody['plan_id'],
                  'plan_binding': binding,
                  'missing_survivors': [device['id']],
                });
              }
              final envelope = await buildEnvelope(
                {
                  'v': 1,
                  'mode': 'e2e_v1',
                  'binding': 'gw-receipt',
                  'epoch': 1,
                  'sender': server['id'],
                  'seq': 1,
                  'id': '33' * 16,
                  'time': DateTime.now().millisecondsSinceEpoch,
                  'notify_class': 'silent',
                  'bucket': prepared ? 4096 : 1024,
                  'nonce': '44' * 12,
                  'recipients': [
                    {'id': device['id'], 'key_id': device['key_id']},
                  ],
                },
                {
                  'kind': 'trusted_add_code_v1',
                  'revision': 6,
                  'operation': prepared ? 'owner_plan' : 'terminal_result',
                  'body': prepared
                      ? {'status': evidence, 'plan': plan}
                      : evidence,
                },
                list,
                connector.sign,
              );
              if (forged) envelope['signature'] = '00' * 64;
              final mailbox = _ReceiptMailbox({
                'type': 'add_code_notice',
                'pair_id': pair,
                'envelope': envelope,
              });
              final actor = HermesE2eGateway(
                transport: HermesE2eTransport(
                  protocol: protocol,
                  mailbox: mailbox,
                ),
                mailbox: mailbox,
                apply: (message) async {
                  applied.add(message);
                  return null;
                },
                requireCurrent: () {},
              );
              addTearDown(actor.close);
              if (!prepared && !forged && !idle) {
                // A replacement actor has not replayed the authenticated
                // capability notice that selected the owner's queue path.
                expect(actor.addCodeOwnerPassSupported, isFalse);
                final body = <String, dynamic>{
                  'extension': 'trusted_add_code_v1',
                  'revision': 6,
                  'binding': state.binding,
                  'pair_id': pair,
                  'offer_action_id': '55' * 16,
                  'approval_action_id': '66' * 16,
                  'requester': device['id'],
                  'offer_hash': '22' * 32,
                  'invitation_hash': '22' * 32,
                  'transcript_hash': '22' * 32,
                  'b_confirmation_hash': '22' * 32,
                  'device': await BindingKeys(
                    store('gw-queued-joining', ProtocolRecord.authority),
                  ).create(),
                  'owner_key': owner,
                  'epoch': 1,
                  'list_hash': (await state.readSnapshot())['listHash'],
                  'issued': 1000,
                  'expires': 601000,
                  'confirmed': true,
                };
                TrustedAddCode.checkBody('approve', body);
                final approval = {
                  'body': body,
                  'signature': hex(
                    (await keys.sign(
                      TrustedAddCode.signaturePayload('approve', body),
                      owner: true,
                    )).bytes,
                  ),
                };
                await actor.queueAddCodeApproval(approval);
                expect((await state.readSnapshot())['outbox'], hasLength(1));
                expect(mailbox.fetches, 0);
                expect(
                  logs.join(),
                  contains('operation=approval state=queued'),
                );
              }
              // A real durable outgoing envelope makes publication exercise the race.
              await protocol.queue({
                'kind': 'app_v3',
                'operation': 'membership_commit',
                'request_id': '55' * 16,
                'scope': null,
                'body': <String, dynamic>{},
                'preview': null,
              }, now: DateTime.now().millisecondsSinceEpoch);
              final received = <Map<String, dynamic>>[];
              final subscription = AddCodeDelivery.evidence(
                'gw-receipt',
                pair,
              ).listen(received.add);
              addTearDown(subscription.cancel);
              Future<void> readReceipt() async {
                if (pushedProposal) {
                  mailbox.serveFetch = true;
                  final response = await actor.request('key_proposal', {
                    'plan_id': plan!['plan_id'],
                    'proposal': proposal,
                  });
                  expect(response, plan);
                  expect(
                    logs.join(),
                    contains('state=accepted_proposal_reused'),
                  );
                  return;
                }
                if (!idle) return actor.flushAddCodeCommit(pair);
                mailbox.storedFirst = true;
                mailbox.delivery.complete(mailbox.notice);
                AddCodeDelivery.delivered(
                  'gw-receipt',
                  pair,
                  '33' * 16,
                  recipient: device['id'],
                );
                final watch = Stopwatch()..start();
                while (received.isEmpty && !mailbox.closed) {
                  if (watch.elapsed > const Duration(seconds: 2)) {
                    fail('idle notice reader did not run');
                  }
                  await Future<void>.delayed(const Duration(milliseconds: 10));
                }
              }

              if (forged) {
                if (idle) {
                  await readReceipt();
                } else {
                  await expectLater(readReceipt(), throwsFormatException);
                }
                expect(received, isEmpty);
                expect(applied, isEmpty);
                expect(mailbox.closed, isTrue);
                expect(logs.join(), contains('stage=gateway_serial'));
                expect(logs.join(), contains('errorCode='));
              } else {
                await readReceipt();
                await Future<void>.delayed(Duration.zero);
                expect(received, [evidence]);
                if (prepared) {
                  expect(applied.single['body'], plan);
                  expect(logs.join(), contains('state=prepared_plan_pushed'));
                  expect(
                    (await actor.request('membership_prepare', {
                      'clientActionId': plan!['clientActionId'],
                      'pair_id': pair,
                      'expectedEpoch': 1,
                      'remove': [],
                    }))['plan_id'],
                    plan['plan_id'],
                  );
                }
              }
              // A late hint for a frame already read cannot start an empty read.
              AddCodeDelivery.delivered(
                'gw-receipt',
                pair,
                '33' * 16,
                recipient: device['id'],
              );
              await Future<void>.delayed(Duration.zero);
              expect(mailbox.reads, idle ? 2 : 1);
              if (!idle) expect(mailbox.readerBeforePublish, isTrue);
              expect(mailbox.fetches, pushedProposal ? 1 : 0);
            },
          );
        }
      }
    }
  }
}

final class _ReceiptMailbox implements HermesMailboxSession {
  _ReceiptMailbox(this.notice);
  final Map<String, dynamic> notice;
  final delivery = Completer<Map<String, dynamic>>();
  bool reading = false, readerBeforePublish = false, closed = false;
  int fetches = 0, reads = 0;
  bool storedFirst = false, serveFetch = false;
  final replies = <Map<String, dynamic>>[];
  @override
  Future<Map<String, dynamic>> next() {
    reads++;
    reading = true;
    if (storedFirst && reads == 1) {
      return Future.value({
        'type': 'stored',
        'id': '77' * 16,
        'hash': '88' * 32,
        'expires': 100000,
      });
    }
    if (serveFetch && reads > 1) return Future.value(replies.removeAt(0));
    return delivery.future;
  }

  @override
  Future<void> publish(List<int> envelope) async {
    readerBeforePublish = reading;
    if (!delivery.isCompleted) delivery.complete(notice);
  }

  @override
  void send(Map<String, dynamic> frame) {
    if (frame['type'] == 'fetch') {
      fetches++;
      if (serveFetch) {
        replies.add({'type': 'batch', 'envelopes': <dynamic>[], 'more': false});
        return;
      }
    }
    throw StateError('unexpected_round_trip');
  }

  @override
  Future<void> close() async {
    closed = true;
    if (!delivery.isCompleted) delivery.completeError(StateError('closed'));
  }

  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) => throw StateError('unexpected_blob');
}
