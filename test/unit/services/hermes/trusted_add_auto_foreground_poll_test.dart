// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:cryptography/cryptography.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_survivor.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_transport.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final cached in [true, false]) {
    for (final mode in ['complete', 'missing', 'disabled', 'rejected']) {
      test(
        'foreground proposal yields one idle poll only when $mode, cached=$cached',
        () async {
          final f = await runtimeTestFixture();
          addTearDown(() async {
            await f.runtime.close();
            await f.db.close();
          });
          await f.runtime.start(runtimeTestRoutes);
          final base = (await f.runtime.gateway(
            'gw-vector',
          )).transport.protocol;
          final v = protocolMap(
            jsonDecode(
              File(
                'protocol/vectors/trusted-add-auto-v1-r7.json',
              ).readAsStringSync(),
            ),
          );
          final start = protocolMap(v['start']);
          final before = await base.store.readSnapshot();
          final planId = start['body']['plan_id'] as String;
          final proposal = await base.keys!.proposeRotation(
            planId,
            2,
            before['listHash'],
            retainAddCodeEvidence: true,
          );
          final connectorBody = {
            ...protocolMap(proposal['body']),
            'endpoint_id': before['list']['body']['connector']['id'],
            'key_id': v['successor']['body']['connector']['key_id'],
            'enc_key': v['successor']['body']['connector']['enc_key'],
          };
          final signature = await f.mailbox.connector.sign([
            ...domain('key-proposal'),
            ...canonical(connectorBody),
          ]);
          final fixture = protocolMap(
            jsonDecode(
              File('test/fixtures/protocol/e2e-v1.json').readAsStringSync(),
            ),
          );
          final peers = <Map<String, dynamic>>[];
          final devices = before['list']['body']['devices'] as List;
          for (var i = 0; i < devices.length; i++) {
            if (devices[i]['id'] == base.endpoint) continue;
            final enc = await X25519().newKeyPair();
            final body = {
              ...protocolMap(proposal['body']),
              'endpoint_id': devices[i]['id'],
              'key_id': hex(randomBytes(16)),
              'enc_key': hex((await enc.extractPublicKey()).bytes),
            };
            final signer = await Ed25519().newKeyPairFromSeed(
              unhex(fixture['keys']['devices'][i]['sign_seed']),
            );
            peers.add({
              'body': body,
              'signature': hex(
                (await Ed25519().sign([
                  ...domain('key-proposal'),
                  ...canonical(body),
                ], keyPair: signer)).bytes,
              ),
            });
          }
          final plan = <String, dynamic>{
            'plan_id': planId,
            'clientActionId': 'ab' * 16,
            'previous': before['listHash'],
            'next_epoch': 2,
            'remove': <Object?>[],
            'added': v['device'],
            'proposals': [
              proposal,
              ...peers,
              if (mode != 'missing')
                {'body': connectorBody, 'signature': hex(signature.bytes)},
            ],
            'candidate_hash': null,
          };
          await saveAddAutoPlanStart(base.store, start);
          await base.store.transaction((s) async {
            s['addAuto'] = {
              'owner': true,
              'group': start['body']['group_id'],
              'approval': v['approval'],
              'approvalAcknowledged': true,
              'start': start,
              'intent': 1,
              'generation': 1,
              if (mode == 'rejected') 'fence': {'generation': 2},
            };
            s['r7Survivors'][planId]['proposal'] = proposal;
          });
          final protocol = ProtocolClient(
            store: base.store,
            keys: base.keys,
            endpoint: base.endpoint,
            recipientKey: base.recipientKey,
            sign: base.sign,
            validatePayload: base.validatePayload,
            addAutoEnabled: mode != 'disabled',
          );
          final actor = HermesE2eGateway(
            transport: HermesE2eTransport(
              protocol: protocol,
              mailbox: f.mailbox,
            ),
            mailbox: f.mailbox,
            requireCurrent: () {},
            apply: (_) async => null,
          );
          addTearDown(actor.close);
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          await f.mailbox.reply(
            'membership_plan',
            cached
                ? plan
                : {
                    ...plan,
                    'proposals': (plan['proposals'] as List)
                        .where((p) => p['body']['endpoint_id'] != base.endpoint)
                        .toList(),
                  },
          );
          await actor.poll();
          final response = actor.request('key_proposal', {
            'plan_id': planId,
            'proposal': proposal,
          });
          if (!cached) {
            for (
              var turn = 0;
              turn < 1000 && f.mailbox.keyProposals.isEmpty;
              turn++
            ) {
              await Future<void>.delayed(Duration.zero);
            }
            expect(f.mailbox.keyProposals, hasLength(1));
            final request = f.mailbox.requests.lastWhere(
              (r) => r['operation'] == 'key_proposal',
            );
            await f.mailbox.reply(
              'membership_plan',
              plan,
              requestId: request['request_id'],
            );
          }
          expect(await response, plan);
          final count = f.mailbox.fetchAfters.length;
          await actor.poll();
          expect(
            f.mailbox.fetchAfters.length,
            count + (mode == 'complete' ? 0 : 1),
          );
          if (mode == 'complete') {
            expect(logs.join(), contains('state=foreground_continuation'));
          }
          await actor.poll();
          expect(
            f.mailbox.fetchAfters.length,
            count + (mode == 'complete' ? 1 : 2),
          );
          expect(f.mailbox.peakReaders, 1);
        },
      );
    }
  }
}
