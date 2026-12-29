// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/add_code_survivor.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final stagedFirst in [false, true]) {
    for (final newer in [false, true]) {
      test(
        'terminal fences a late plan: staged=$stagedFirst newer=$newer',
        () async {
          final f = await runtimeTestFixture();
          addTearDown(() async {
            await f.runtime.close();
            await f.db.close();
          });
          await f.runtime.start(runtimeTestRoutes);
          final actor = await f.runtime.gateway('gw-vector');
          final store = actor.transport.protocol.store;
          final keys = actor.transport.protocol.keys!;
          final state = await store.readSnapshot();
          final epoch = state['list']['body']['epoch'] as int;
          final planId = 'ab' * 16;
          Future<Map<String, dynamic>> signed(
            String kind,
            Map<String, dynamic> body,
          ) async => {
            'body': body,
            'signature': hex(
              (await f.mailbox.connector.sign(
                TrustedAddCode.signaturePayload(kind, body),
              )).bytes,
            ),
          };

          Future<Map<String, dynamic>> plan(String id) async {
            final body = <String, dynamic>{
              'extension': 'trusted_add_code_v1',
              'revision': 6,
              'binding': store.binding,
              'plan_id': id,
              'pair_id': id,
              'offer_hash': '12' * 32,
              'invitation_hash': '23' * 32,
              'transcript_hash': '34' * 32,
              'approval_hash': '45' * 32,
              'b_confirmation_hash': '56' * 32,
              'predecessor_epoch': epoch,
              'predecessor_hash': state['listHash'],
              'next_epoch': epoch + 1,
              'device': {
                ...protocolMap(state['list']['body']['devices'][0]),
                'id': 'cd' * 16,
                'admin': false,
              },
              'expires': DateTime.now().millisecondsSinceEpoch + 600000,
            };
            return {
              'plan_id': id,
              'clientActionId': id,
              'next_epoch': epoch + 1,
              'previous': state['listHash'],
              'remove': <Object?>[],
              'added': body['device'],
              'proposals': <Object?>[],
              'candidate_hash': null,
              'plan_binding': await signed('plan-binding', body),
            };
          }

          final old = await plan(planId);
          if (stagedFirst) {
            await f.mailbox.reply('membership_plan', old);
            await actor.poll();
            expect((await keys.store.readSnapshot())['staged'], isNotNull);
          }
          final binding = protocolMap(old['plan_binding']);
          final body = protocolMap(binding['body']);
          final terminal = await signed('terminal-receipt', {
            for (final key in [
              'extension',
              'revision',
              'binding',
              'pair_id',
              'offer_hash',
              'invitation_hash',
              'transcript_hash',
              'predecessor_epoch',
              'predecessor_hash',
            ])
              key: body[key],
            'plans': [
              {
                'plan_id': planId,
                'plan_binding_hash': await TrustedAddCode.hash(binding),
              },
            ],
            'state': 'cancelled',
            'reason': 'user_cancelled',
          });
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          if (!stagedFirst && !newer) {
            await expectLater(
              settleAddCodeTerminal(store, keys, {
                ...terminal,
                'signature': '00' * 64,
              }),
              throwsFormatException,
            );
            expect(
              (await store.readSnapshot())['addCodeTerminalPlans'],
              isNull,
            );
            expect(logs.join(), contains('state=terminal_unavailable'));
            expect(logs.join(), contains('errorRuntimeType=FormatException'));
            expect(logs.join(), contains('errorCode='));
            logs.clear();
            await store.transaction((s) async {
              s['addCodeTerminalPlans'] = {
                for (var i = 0; i < 128; i++)
                  i.toRadixString(16).padLeft(32, '0'): terminal,
              };
            });
            await expectLater(
              settleAddCodeTerminal(store, keys, terminal),
              throwsFormatException,
            );
            expect(logs.join(), contains('state=terminal_unavailable'));
            expect(logs.join(), contains('reason=limit_exceeded'));
            expect(logs.join(), contains('errorCode='));
            await store.transaction((s) async {
              s.remove('addCodeTerminalPlans');
            });
          }
          await settleAddCodeTerminal(store, keys, terminal);
          expect(logs.join(), contains('state=terminal_fenced'));
          expect((await keys.store.readSnapshot())['staged'], isNull);
          if (newer) {
            await f.mailbox.reply('membership_plan', await plan('ef' * 16));
            await actor.poll();
          }
          final before = (await keys.store.readSnapshot())['staged'];
          await f.mailbox.reply('membership_plan', old);
          await actor.poll();
          expect(
            canonicalString((await keys.store.readSnapshot())['staged']) ==
                canonicalString(before),
            isTrue,
          );
          expect(logs.join(), contains('state=terminal_plan_ignored'));
          expect(
            (await store.readSnapshot())['normalProposal'],
            newer ? 'ef' * 16 : isNull,
          );
        },
      );
    }
  }
}
