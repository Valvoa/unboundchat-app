// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final newer in [false, true]) {
    test('correlated cancellation cannot stage keys (newer=$newer)', () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      f.mailbox.dropOperation = 'membership_cancel';
      final store = actor.transport.protocol.store;
      final keys = BindingKeys(
        SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-vector',
          record: ProtocolRecord.authority,
          requireCurrent: () {},
        ),
      );
      final state = await store.readSnapshot();
      final plan = 'ab' * 16, action = 'cd' * 16, request = 'ef' * 16;
      final stagedPlan = newer ? '12' * 16 : plan;
      await keys.proposeRotation(stagedPlan, 2, state['listHash'] as String);
      final staged = (await keys.store.readSnapshot())['staged'];
      await store.transaction((s) async => s['normalProposal'] = stagedPlan);
      final reply = <String, dynamic>{
        'plan_id': plan,
        'clientActionId': action,
        'previous': state['listHash'],
        'next_epoch': 2,
        'remove': [(state['list']['body']['devices'] as List).last['id']],
        'added': null,
        'proposals': <Object?>[],
        'candidate_hash': null,
      };
      await f.mailbox.reply('membership_plan', reply, requestId: request);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      expect(
        await actor.request('membership_cancel', {
          'plan_id': plan,
          'clientActionId': action,
        }, requestId: request),
        reply,
      );
      expect(
        (await keys.store.readSnapshot())['staged'],
        newer ? staged : isNull,
      );
      expect(
        (await store.readSnapshot())['normalProposal'],
        newer ? stagedPlan : isNull,
      );
      expect(f.mailbox.keyProposals, isEmpty);
      expect(logs.join(), contains('state=membership_cancelled'));
      // The connector may have queued a broadcast before cancellation won. Its
      // late copy must not recreate the erased staging slot on the same epoch.
      await f.mailbox.reply('membership_plan', reply);
      await actor.poll();
      expect(
        (await keys.store.readSnapshot())['staged'],
        newer ? staged : isNull,
      );
      expect(f.mailbox.keyProposals, isEmpty);
    });
  }
  test(
    'mismatched cancellation receipt preserves keys and logs the refusal',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      final protocol = actor.transport.protocol;
      final state = await protocol.store.readSnapshot();
      final plan = '78' * 16, action = '9a' * 16, request = 'bc' * 16;
      await protocol.keys!.proposeRotation(
        plan,
        2,
        state['listHash'] as String,
      );
      final staged = (await protocol.keys!.store.readSnapshot())['staged'];
      await rememberMembershipCancellation(protocol.store, request, {
        'plan_id': plan,
        'clientActionId': action,
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await expectLater(
        acceptMembershipCancellation(protocol, {
          'operation': 'membership_plan',
          'request_id': request,
          'body': {
            'plan_id': plan,
            'clientActionId': 'de' * 16,
            'previous': state['listHash'],
            'next_epoch': 2,
            'candidate_hash': null,
          },
        }),
        throwsFormatException,
      );
      expect((await protocol.keys!.store.readSnapshot())['staged'], staged);
      expect(logs.join(), contains('state=membership_cancel_unknown'));
      expect(logs.join(), contains('reason=revision_conflict'));
      expect(logs.join(), contains('errorCode='));
    },
  );
  for (final journal in [true, false]) {
    test('cancellation evidence cap is logged (journal=$journal)', () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final protocol = (await f.runtime.gateway(
        'gw-vector',
      )).transport.protocol;
      final state = await protocol.store.readSnapshot();
      final request = 'fe' * 16, plan = 'ed' * 16, action = 'dc' * 16;
      final body = <String, dynamic>{
        'plan_id': plan,
        'clientActionId': action,
        'previous': state['listHash'],
        'next_epoch': 2,
        'candidate_hash': null,
      };
      if (!journal) {
        await rememberMembershipCancellation(protocol.store, request, {
          'plan_id': plan,
          'clientActionId': action,
        });
      }
      await protocol.store.transaction((s) async {
        s[journal ? 'membershipCancellations' : 'cancelledMembershipPlans'] = {
          for (var i = 0; i < 128; i++)
            i.toRadixString(16).padLeft(32, '0'): {
              'epoch': s['list']['body']['epoch'],
              'next_epoch': 2,
            },
        };
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await expectLater(
        journal
            ? rememberMembershipCancellation(protocol.store, request, {
                'plan_id': plan,
                'clientActionId': action,
              })
            : acceptMembershipCancellation(protocol, {
                'operation': 'membership_plan',
                'request_id': request,
                'body': body,
              }),
        throwsFormatException,
      );
      expect(logs.join(), contains('state=membership_cancel_unknown'));
      expect(logs.join(), contains('reason=limit_exceeded'));
      expect(logs.join(), contains('errorCode=e2e_state_full'));
    });
  }
}
