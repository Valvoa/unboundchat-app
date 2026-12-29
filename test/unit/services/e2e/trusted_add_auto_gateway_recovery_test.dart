// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_survivor.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_relay.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_transport.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final mode in [
    'accepted',
    'unmatched_reply',
    'withdrawn',
    'stale_offer',
    'no_request',
    'waiting_plan',
    'waiting_terminal',
    'waiting_unmarked',
    'ordinary_qr',
  ]) {
    test('r7 plan replay during negotiation: $mode', () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final old = (await f.runtime.gateway('gw-vector')).transport.protocol;
      final protocol = ProtocolClient(
        store: old.store,
        endpoint: old.endpoint,
        recipientKey: old.recipientKey,
        sign: old.sign,
        validatePayload: old.validatePayload,
        keys: old.keys,
        addAutoEnabled: true,
      );
      final transport = HermesE2eTransport(
        protocol: protocol,
        mailbox: f.mailbox,
      );
      final store = protocol.store, initial = await store.readSnapshot();
      const planId = 'abababababababababababababababab';
      const requestId = 'cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd';
      final plan = <String, dynamic>{
        'plan_id': planId,
        'clientActionId': planId,
        'next_epoch': initial['list']['body']['epoch'] + 1,
        'previous': initial['listHash'],
        'remove': <Object?>[],
        'added': initial['list']['body']['devices'][0],
        'proposals': <Object?>[],
        'candidate_hash': null,
      };
      // Model a saved, authenticated start. The real staging admission check
      // below still requires a matching current-head negotiation response.
      await store.transaction((s) async {
        s['r7Survivors'] = {
          planId: {
            'start': {
              'body': {'group_id': planId},
            },
            'state': 'announced',
          },
        };
      });
      if (mode == 'ordinary_qr' || mode == 'waiting_unmarked') {
        await store.transaction((s) async => s.remove('r7Survivors'));
      }
      f.mailbox.dropOperation = 'protocol';
      await transport.enqueue('protocol', {
        'maxVersion': 3,
        'accept': [trustedAddAutoCapability],
      }, requestId: requestId);
      await transport.flush();
      expect((await store.readSnapshot())['r7Negotiated'], isNull);
      if (mode == 'stale_offer' || mode == 'no_request') {
        await store.transaction((s) async {
          if (mode == 'stale_offer') {
            s['r7Offer']['list_hash'] = '00' * 32;
          } else {
            s['pendingRequests'].remove(requestId);
          }
        });
      }
      if (mode == 'waiting_terminal') {
        await store.transaction(
          (s) async => s['r7Survivors'][planId]['state'] = 'terminal',
        );
      }
      var applicationAttempts = 0;
      final gateway = HermesE2eGateway(
        transport: transport,
        mailbox: f.mailbox,
        requireCurrent: () {},
        apply: (payload) async {
          if (payload['operation'] == 'membership_plan') {
            requireAddAutoStaging(
              store,
              await store.readSnapshot(),
              planId,
              enabled: protocol.addAutoEnabled,
            );
            applicationAttempts++;
            await store.transaction(
              (s) async => s['r7WaitingPlans']?.remove(planId),
            );
          }
          return null;
        },
      );
      addTearDown(gateway.close);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      if (mode == 'waiting_plan' ||
          mode == 'waiting_terminal' ||
          mode == 'waiting_unmarked') {
        await store.transaction(
          (s) async => s['r7WaitingPlans'] = {planId: plan},
        );
      } else {
        await f.mailbox.reply('membership_plan', plan);
      }
      if (mode == 'stale_offer' || mode == 'no_request') {
        await expectLater(gateway.poll(), throwsFormatException);
        expect(applicationAttempts, 0);
        expect(
          logs.any(
            (l) =>
                l.contains('event=api.hermes_connect.degraded') &&
                l.contains('errorRuntimeType=FormatException'),
          ),
          isTrue,
        );
        return;
      }
      await gateway.poll();
      if (mode == 'ordinary_qr') {
        expect(applicationAttempts, 1);
        expect((await store.readSnapshot())['r7WaitingPlans'], isNull);
        return;
      }
      if (mode == 'waiting_unmarked') {
        expect(applicationAttempts, 0);
        expect((await store.readSnapshot())['r7WaitingPlans'], isNull);
        expect(logs.join(), contains('event=add_auto.plan.degraded'));
        expect(logs.join(), contains('errorCode=upgrade_required'));
        return;
      }
      expect(applicationAttempts, 0);
      if (mode == 'waiting_plan' || mode == 'waiting_terminal') {
        expect(
          (await store.readSnapshot())['r7WaitingPlans']?[planId],
          mode == 'waiting_terminal' ? isNull : isNotNull,
        );
      } else {
        expect(
          (await transport.pending()).where(
            (p) => p['operation'] == 'membership_plan',
          ),
          hasLength(1),
        );
      }
      if (mode != 'waiting_plan' && mode != 'waiting_terminal') {
        expect(
          logs.any(
            (l) =>
                l.contains('stage=membership_proposals') &&
                l.contains('state=negotiation_pending'),
          ),
          isTrue,
        );
      }
      final response = <String, dynamic>{
        'protocolVersion': 3,
        'capabilities': [
          'typed_text_actions',
          'typed_text_events',
          'history_gaps',
          'conversation_threads',
          if (mode != 'withdrawn') trustedAddAutoCapability,
        ],
        'actions': ['send_text'],
        'eventTypes': ['message_created', 'message_edited'],
      };
      if (mode == 'unmatched_reply') {
        await f.mailbox.reply(
          'protocol_result',
          response,
          requestId: 'ef' * 16,
        );
        await gateway.poll();
        expect(applicationAttempts, 0);
        expect((await store.readSnapshot())['r7Negotiated'], isNull);
      }
      await f.mailbox.reply('protocol_result', response, requestId: requestId);
      await gateway.poll();
      if (mode == 'withdrawn') {
        await expectLater(gateway.poll(), throwsFormatException);
        expect(applicationAttempts, 0);
        expect(
          logs.any(
            (l) =>
                l.contains('event=api.hermes_connect.degraded') &&
                l.contains('errorRuntimeType=FormatException'),
          ),
          isTrue,
        );
      } else if (mode == 'waiting_terminal') {
        expect(applicationAttempts, 0);
        await gateway.poll();
        expect(applicationAttempts, 0);
      } else {
        expect(applicationAttempts, 1);
        await gateway.poll();
        expect(applicationAttempts, 1);
        expect(f.mailbox.peakReaders, lessThanOrEqualTo(1));
      }
    });
  }
}
