// SPDX-License-Identifier: MIT
import '../../../support/e2e_controller_fixture.dart';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'dart:convert';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/features/e2e/application/add_code_input.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/e2e/add_code_survivor.dart';
import 'package:unboundchat/services/e2e/add_code_deadline.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';

import '../../../support/add_code_app_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AddCodeAppHarness h;
  late List<String> logs;
  setUp(() async {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    h = AddCodeAppHarness();
    await h.init();
  });
  tearDown(() async {
    await h.close();
    AppLogger.instance.clearSessionSink();
  });

  test(
    'owner retries a failed durable rejection before allowing local exit',
    () async {
      await h.comparing();
      h.failRejectionWrites = 1;
      await h.a.reject(mismatch: false);
      expect(h.a.view.localRejectionDurable, isFalse);
      expect(h.a.view.isTerminal, isFalse);
      expect(logs.join(), contains('operation=rejection state=unavailable'));
      await h.a.reject(mismatch: false);
      expect(h.a.view.localRejectionDurable, isTrue);
    },
  );

  test(
    'old rejected bootstrap remains unknown without repeated queries',
    () async {
      await h.comparing();
      h.loseJoinStatus = true;
      await h.b.reject(mismatch: false);
      await h.a.reject(mismatch: false);
      await h.advance(1200001);
      final since = logs.length;
      await h.b.close();
      h.b = h.joiner();
      await h.b.start();
      for (var i = 0; i < 3; i++) {
        await h.b.check();
      }
      final pending = await h.joining();
      expect(pending['rejection'], 'user_cancelled');
      expect(pending['terminal'], isNot(true));
      expect(
        logs.skip(since).join(),
        isNot(contains('operation=rejection state=unavailable')),
      );
      expect(
        logs.skip(since).join(),
        isNot(contains('operation=receipt state=started')),
      );
      expect(logs.skip(since).join(), contains('state=bootstrap_retired'));
      await h.b.newCode();
      await h.a.newCode();
      await h.b.submit(h.a.view.code);
      expect(h.b.view.phase, AddCodePhase.comparing);
    },
  );

  test('fresh scan skips retired bootstrap abort on the same joiner', () async {
    await h.comparing();
    h.loseJoinStatus = true;
    await h.b.reject(mismatch: false);
    await h.a.reject(mismatch: false);
    await h.advance(1200001);
    await h.b.check();
    final since = logs.length;
    await h.b.newCode();
    expect(h.b.view.phase, AddCodePhase.entering);
    expect(
      logs.skip(since).join(),
      isNot(contains('operation=rejection state=started')),
    );
    await h.a.newCode();
    await h.b.submit(h.a.view.code);
    expect(h.b.view.phase, AddCodePhase.comparing);
  });

  test(
    'return after commit won cancellation retains the removal action',
    () async {
      await h.comparing();
      await h.confirmB();
      h.loseCommit = true;
      await h.a.match();
      await h.a.reject(mismatch: false);
      expect(h.a.view.phase, AddCodePhase.addedBeforeCancel);
      final controllerFixture =
          E2eControllerFixture<AddCodeController, AddCodeState>(
            () => AddCodeController((ref) => h.a),
          );
      final controller = controllerFixture.notifier;

      await controller.resumeOrReplace();
      expect(controller.view.phase, AddCodePhase.addedBeforeCancel);
      expect(controller.view.deviceId, isNotNull);
    },
  );

  test(
    'late commit is recovered after a lost cancel reply on return',
    () async {
      await h.close();
      final delayed = _LostCancelHarness();
      h = delayed;
      await h.init();
      await h.comparing();
      await h.confirmB();
      h.loseCommit = true;
      await h.a.match();
      delayed.loseCancel = true;
      await h.a.reject(mismatch: false);
      expect(h.a.view.phase, AddCodePhase.unknown);
      expect(h.a.view.localRejectionDurable, isTrue);
      final controllerFixture =
          E2eControllerFixture<AddCodeController, AddCodeState>(
            () => AddCodeController((ref) => h.a),
          );
      final controller = controllerFixture.notifier;

      await controller.resumeOrReplace();
      expect(controller.view.phase, AddCodePhase.addedBeforeCancel);
      expect(controller.view.deviceId, isNotNull);
      expect(delayed.cancels, 1);
      expect(logs.join(), contains('event=api.add_code.timed_out'));
    },
  );

  test(
    'an exhausted status budget still settles an expired owner offer',
    () async {
      await h.a.start();
      for (var i = 0; i < 35; i++) {
        await h.a.check();
      }
      await h.advance(600001);
      await h.a.check();
      expect(h.a.view.phase, AddCodePhase.cancelled);
      expect(
        (await h.ownerStore.readSnapshot())['addCodeOwner']['state'],
        'terminal',
      );
      expect(logs.join(), contains('state=status_budget_exhausted'));
    },
  );

  test(
    'pair status reads stay below the shared limit across manual flood and recovery',
    () async {
      await h.comparing();
      for (var i = 0; i < 40; i++) {
        await h.a.check();
        await h.b.check();
      }
      await h.a.close();
      await h.b.close();
      h.a = h.owner();
      h.b = h.joiner();
      await h.a.start();
      await h.b.start();
      for (var i = 0; i < 5; i++) {
        await h.a.check();
        await h.b.check();
      }
      final owner = (await h.ownerStore.readSnapshot())['addCodeOwner'];
      final joiner = (await h.local.readSnapshot())['joining'];
      expect(owner['statusReads'], 30);
      expect(joiner['statusReads'], 30);
      expect(owner['statusReads'] + joiner['statusReads'], lessThan(64));
      expect(logs.join(), contains('state=status_budget_exhausted'));
      expect(logs.join(), isNot(contains('reason=limit_exceeded')));
    },
  );

  test('complete enrollment consumes at most thirty status reads', () async {
    await h.comparing();
    await h.confirmB();
    await h.a.match();
    await h.b.check();
    expect(h.installed, 1);
    final owner = (await h.ownerStore.readSnapshot())['addCodeOwner'];
    final joiner = (await h.local.readSnapshot())['joining'];
    final total =
        (owner['statusReads'] as int) + (joiner['statusReads'] as int);
    expect(total, lessThanOrEqualTo(30));
  });
  test(
    'pending redemption, comparison and approval retain their outcomes',
    () async {
      await h.a.start();
      h.loseTicket = true;
      await h.b.submit(h.a.view.code);
      expect(h.b.view.outcome, AddCodeOutcome.pending);
      await h.advance(2000);
      await h.b.check();
      expect(h.b.view.phase, AddCodePhase.comparing);
      expect(h.b.view.outcome, AddCodeOutcome.pending);
      await h.b.presented();
      await h.settle();
      await h.a.check();
      expect(h.a.view.phase, AddCodePhase.comparingWaiting);
      await h.confirmB();
      expect(h.a.view.phase, AddCodePhase.comparing);
      expect(h.b.view.outcome, AddCodeOutcome.pending);
      await h.a.match();
      await h.b.check();
      expect(h.a.view.outcome, AddCodeOutcome.confirmed);
      expect(h.b.view.outcome, AddCodeOutcome.confirmed);
      expect(
        logs.join(),
        allOf(
          contains('side=owner'),
          contains('side=joiner'),
          contains('waitingFor=joiner_comparison'),
          contains('stageElapsedMs=2000'),
          contains('outcome=confirmed'),
        ),
      );
    },
  );

  test(
    'a status timeout preserves the comparison still awaiting a local tap',
    () async {
      await h.a.start();
      h.loseJoinStatus = true;
      await h.b.submit(h.a.view.code);
      expect(h.b.view.phase, AddCodePhase.comparing);
      expect(h.b.view.outcome, AddCodeOutcome.pending);
      expect(h.b.view.sas, isNotEmpty);
      expect(
        logs,
        contains(
          allOf(
            contains('event=api.add_code.timed_out'),
            contains('operation=reconcile'),
            contains('errorCode=e2e_pair_unknown'),
          ),
        ),
      );
      await h.b.presented();
      await h.settle();
      await h.confirmB();
      await h.a.match();
      await h.b.check();
      expect(h.b.view.outcome, AddCodeOutcome.confirmed);
    },
  );

  test('lost comparison consent sends abort and settles both peers', () async {
    await h.comparing();
    AddCodeDeadline.invalidateAll();
    await h.b.check();
    await h.settle();
    expect(
      (await h.call('inspect'))['diagnostics'],
      contains('trusted_add_code_terminal_cancelled'),
    );
    await h.a.check();
    expect(h.b.view.outcome, AddCodeOutcome.refused);
    expect(h.a.view.outcome, AddCodeOutcome.refused);
    expect(h.a.view.isTerminal, isTrue);
    expect(h.installed, 0);
    expect(logs.join(), contains('state=consent_unavailable'));
  });

  test(
    'lost consent settles by cancellation even when status is unavailable',
    () async {
      await h.comparing();
      AddCodeDeadline.invalidateAll();
      h.loseJoinStatus = true;
      h.loseStatus = true;
      await h.b.check();
      await h.a.check();
      expect(h.b.view.outcome, AddCodeOutcome.refused);
      expect(h.a.view.outcome, AddCodeOutcome.refused);
      expect(h.installed, 0);
      expect(h.loseStatus, isTrue);
      expect(h.loseJoinStatus, isTrue);
      expect(logs.join(), contains('state=consent_expired'));
    },
  );

  test('a forward wall jump still sends authenticated abort', () async {
    await h.comparing();
    // Only the app clock jumps; the relay/connector offer remains live.
    h.now += 600001;
    AddCodeDeadline.checkAll();
    await h.b.check();
    await h.settle();
    expect(
      (await h.call('inspect'))['diagnostics'],
      contains('trusted_add_code_terminal_cancelled'),
    );
    await h.a.check();
    expect(h.a.view.outcome, AddCodeOutcome.refused);
    expect(h.b.view.outcome, AddCodeOutcome.refused);
    expect(h.installed, 0);
    expect(
      logs.join(),
      allOf(
        contains('state=consent_witness_lost'),
        contains('outcome=drift_over_30s'),
        contains('state=abort_queued'),
      ),
    );
  });

  test('offer expiry is a logged timeout with unknown membership', () async {
    await h.a.start();
    h.loseTicket = true;
    await h.b.submit(h.a.view.code);
    await h.advance(600001);
    await h.b.check();
    expect(h.b.view.phase, AddCodePhase.unconfirmed);
    expect(h.b.view.outcome, AddCodeOutcome.timedOut);
    expect(h.installed, 0);
    expect(
      logs,
      contains(
        allOf(
          contains('event=api.add_code.timed_out'),
          contains('state=unconfirmed'),
          contains('outcome=timed_out'),
          contains('errorCode=e2e_pair_unknown'),
        ),
      ),
    );
  });

  test(
    'signed refusal differs from a pending ticket and own timeout',
    () async {
      await h.comparing();
      await h.a.reject(mismatch: false);
      await h.b.check();
      expect(h.b.view.outcome, AddCodeOutcome.refused);
      expect(h.installed, 0);
      expect(logs.join(), contains('outcome=refused'));
    },
  );

  for (final race in [false, true]) {
    test(
      'qa204 whole sequence retains revoked local binding until rejoin race=$race',
      () async {
        await h.comparing();
        final usedCode = h.a.view.code;
        final usedPacket = (await h.joining())['packet'];
        final usedProof = (await h
            .store('b', h.binding)
            .readSnapshot())['addCodePackets']['proof']['frame'];
        await h.confirmB();
        await h.a.match();
        await h.b.check();
        await h.chat('a');
        await h.chat('b');
        final firstDevice = (await h.joining())['device']['id'] as String;
        final stale = h.store('b', h.binding);
        h.refreshDuringRevoke = race;
        expect(await h.devices.revoke(firstDevice), E2eDeviceChange.applied);
        expect(await h.devices.authority(), E2eAddAuthority.allowed);
        expect((await h.ownerStore.readSnapshot())['deviceChange'], isNull);
        if (race) {
          expect(logs.join(), contains('state=membership_reconciled'));
          expect(logs.join(), contains('state=membership_unknown'));
        }
        // QA's Enter a new code clears the join journal, not installed authority.
        // Do not pre-erase the binding as the earlier regression did.
        await h.b.newCode();
        await h.a.newCode();
        final cancelled = h.a.view.code;
        await h.a.reject(mismatch: false);
        await h.a.newCode();
        expect(h.a.view.code, isNot(cancelled));
        for (final retiredCode in [usedCode, cancelled]) {
          await h.b.submit(retiredCode);
          expect(h.b.view.phase, AddCodePhase.unavailable);
          await h.b.newCode();
        }
        await h.b.submit(h.a.view.code);
        expect(h.b.view.phase, AddCodePhase.comparing);
        await h.b.presented();
        await h.settle();
        await h.confirmB();
        await h.a.match();
        await h.b.check();
        expect(h.a.view.phase, AddCodePhase.added);
        expect(h.b.view.phase, AddCodePhase.added);
        expect((await h.joining())['device']['id'], isNot(firstDevice));
        await h.chat('a');
        await h.chat('b');
        await expectLater(stale.readSnapshot(), throwsFormatException);
        await expectLater(
          h.call('admit_endpoint', {'endpoint': firstDevice}),
          throwsFormatException,
        );
        // Retired-key retry may return the old signed winner, never reenroll.
        await h.call('pair', protocolMap(usedProof));
        await expectLater(
          h.call('http', {'path': '/ticket', 'body': usedPacket}),
          throwsFormatException,
        );
        expect(logs.join(), contains('state=revoked_binding_replaced'));
        expect(
          (await h.call('inspect'))['list']['body']['devices'],
          hasLength(2),
        );
      },
    );
  }
  test(
    'an active binding cannot be overwritten and both sides recover',
    () async {
      await h.comparing();
      await h.confirmB();
      await h.a.match();
      await h.b.check();
      final before = await h.store('b', h.binding).readSnapshot();
      final authority = await h.keys('b', h.binding).store.readSnapshot();
      await h.b.newCode();
      expect(h.b.view.sas, isEmpty);
      await h.a.newCode();
      await h.b.submit(h.a.view.code);
      expect(h.b.view.phase, AddCodePhase.unavailable);
      expect(await h.store('b', h.binding).readSnapshot(), before);
      expect(
        canonicalString(await h.keys('b', h.binding).store.readSnapshot()) ==
            canonicalString(authority),
        isTrue,
      );
      expect(
        logs,
        contains(
          allOf(
            contains('state=binding_in_use'),
            contains('reason=pair_used'),
            contains('errorCode=e2e_code_unavailable'),
          ),
        ),
      );
      AddCodeDeadline.invalidateAll();
      await h.a.check();
      expect(h.a.view.phase, AddCodePhase.cancelled);
      await h.b.newCode();
      await h.b.check();
      expect(h.b.view.phase, AddCodePhase.entering);
      expect(logs.join(), contains('state=rejected_history_ok'));
      await h.a.newCode();
      expect(h.a.view.phase, AddCodePhase.showingCode);
      await h.chat('a');
      await h.chat('b');
    },
  );
  test(
    'a verified revoke already pinned locally permits re-enrollment',
    () async {
      await h.comparing();
      await h.confirmB();
      await h.a.match();
      await h.b.check();
      await h.devices.revoke((await h.joining())['device']['id']);
      final list = (await h.call('inspect'))['list'];
      await h
          .store('b', h.binding)
          .transaction((s) => pinDeviceList(s, protocolMap(list), s['owner']));
      await h.b.newCode();
      await h.a.newCode();
      await h.b.submit(h.a.view.code);
      expect(h.b.view.phase, AddCodePhase.comparing);
      expect(logs.join(), contains('state=revoked_binding_replaced'));
    },
  );
  test(
    'interrupted replacement reacquires its fenced handle and recovers',
    () async {
      await h.comparing();
      await h.confirmB();
      await h.a.match();
      await h.b.check();
      await h.devices.revoke((await h.joining())['device']['id']);
      await h.b.newCode();
      await h.a.newCode();
      h.failReplacementWrites = 1;
      await h.b.submit(h.a.view.code);
      expect(h.b.view.phase, AddCodePhase.waiting);
      expect(
        logs,
        contains(
          allOf(
            contains('operation=ticket'),
            contains('errorRuntimeType=StateError'),
            contains('errorCode=e2e_code_unavailable'),
          ),
        ),
      );
      await h.b.check();
      expect(h.b.view.phase, AddCodePhase.comparing);
      await h.b.presented();
      await h.settle();
      await h.confirmB();
      await h.a.match();
      await h.b.check();
      expect(h.b.view.phase, AddCodePhase.added);
    },
  );
  test('a fresh chain cannot replace a conflicting durable pin', () async {
    await h.comparing();
    await h.confirmB();
    await h.a.match();
    await h.b.check();
    await h.devices.revoke((await h.joining())['device']['id']);
    await h
        .store('b', h.binding)
        .transaction((s) async => s['listHash'] = '00' * 32);
    await h.b.newCode();
    await h.a.newCode();
    await h.b.submit(h.a.view.code);
    expect(h.b.view.phase, AddCodePhase.unavailable);
    expect((await h.store('b', h.binding).readSnapshot())['mode'], 'e2e_v1');
    expect(
      logs,
      contains(
        allOf(contains('state=binding_in_use'), contains('reason=pair_used')),
      ),
    );
    expect(logs.join().contains('state=revoked_binding_replaced'), isFalse);
  });
  for (final committed in [false, true]) {
    test(
      'lost consent reconciles ${committed ? 'a winning commit' : 'staging cancellation'}',
      () async {
        await h.comparing();
        await h.confirmB();
        h.holdCommit = !committed;
        h.loseCommit = committed;
        await h.a.match();
        AddCodeDeadline.invalidateAll();
        await h.a.check();
        await h.b.check();
        expect(
          h.a.view.phase,
          committed ? AddCodePhase.added : AddCodePhase.cancelled,
        );
        expect(
          h.b.view.phase,
          committed ? AddCodePhase.added : AddCodePhase.unavailable,
        );
        expect(h.installed, committed ? 1 : 0);
        expect((await h.ownerKeys.store.readSnapshot())['staged'], isNull);
        if (!committed) expect(logs.join(), contains('state=consent_expired'));
      },
    );
  }
  test(
    'restart settles an abandoned attempt and permits a fresh offer',
    () async {
      await h.a.start();
      h.loseTicket = true;
      await h.b.submit(h.a.view.code);
      expect(h.b.view.phase, AddCodePhase.waiting);
      await h.a.close();
      await h.b.close();
      AddCodeDeadline.invalidateAll();
      await h.call('restart');
      h.a = h.owner();
      h.b = h.joiner();
      await h.a.start();
      expect(h.a.view.phase, AddCodePhase.cancelled);
      expect(
        (await h.ownerStore.readSnapshot())['addCodeOwner']['state'],
        'terminal',
      );
      await h.b.start();
      await h.b.newCode();
      await h.a.newCode();
      expect(h.a.view.phase, AddCodePhase.showingCode);
      await h.b.submit(h.a.view.code);
      await h.b.presented();
      await h.settle();
      await h.confirmB();
      await h.a.match();
      await h.b.check();
      expect(h.b.view.phase, AddCodePhase.added);
      expect(logs.join(), contains('state=consent_expired'));
    },
  );
  test('local removal then owner revocation re-enrolls once from QR', () async {
    await h.comparing();
    await h.confirmB();
    await h.a.match();
    await h.b.check();
    final first = (await h.joining())['device'];
    await HermesE2eGatewayStore(
      identity: h.identity('b'),
      requireCurrent: () {},
    ).removeBinding(h.binding);
    h.refreshDuringRevoke = true;
    expect(await h.devices.revoke(first['id']), E2eDeviceChange.applied);
    await h.b.newCode();
    await h.a.newCode();
    final code = decodeAddCodePayload(encodeAddCodePayload(h.a.view.code));
    expect(code, h.a.view.code);
    await h.b.submit(code!);
    await h.b.presented();
    await h.settle();
    await h.confirmB();
    await h.a.match();
    await h.b.check();
    final joined = (await h.joining())['device'];
    expect(joined['id'], isNot(first['id']));
    expect(joined['key_id'], isNot(first['key_id']));
    expect(joined['sign_key'], isNot(first['sign_key']));
    expect(joined['enc_key'], isNot(first['enc_key']));
    expect(h.b.view.phase, AddCodePhase.added);
    expect(h.installed, 2);
    final members =
        (await h.call('inspect'))['list']['body']['devices'] as List;
    expect(members, hasLength(2));
    expect(members.where((d) => d['id'] == joined['id']), hasLength(1));
    expect(members.where((d) => d['id'] == first['id']), isEmpty);
  });

  for (final restart in [false, true]) {
    test('enroll revoke remove and enroll again (restart=$restart)', () async {
      await h.comparing();
      await h.confirmB();
      await h.a.match();
      await h.b.check();
      expect(h.b.view.phase, AddCodePhase.added);
      final firstDevice = (await h.joining())['device']['id'] as String;
      await h.devices.revoke(firstDevice);
      expect(
        (await h.call('inspect'))['list']['body']['devices'],
        hasLength(1),
      );
      final stale = h.store('b', h.binding);
      await HermesE2eGatewayStore(
        identity: h.identity('b'),
        requireCurrent: () {},
      ).removeBinding(h.binding);
      if (restart) {
        await h.b.close();
        h.b = h.joiner();
        await h.b.start();
      } else {
        await h.b.newCode();
      }
      expect(h.b.view.phase, AddCodePhase.entering);
      await h.a.newCode();
      final cancelled = h.a.view.code;
      await h.a.reject(mismatch: false);
      await h.a.newCode();
      expect(h.a.view.code, isNot(cancelled));
      await h.b.submit(h.a.view.code);
      expect(h.b.view.phase, AddCodePhase.comparing);
      await h.b.presented();
      await h.settle();
      await h.confirmB();
      await h.a.match();
      await h.b.check();
      expect(h.b.view.phase, AddCodePhase.added);
      expect(h.installed, 2);
      expect((await h.joining())['device']['id'], isNot(firstDevice));
      await expectLater(
        stale.transaction((s) async => s['stale'] = true),
        throwsFormatException,
      );
      expect(logs.join(), contains('state=removed_join_retired'));
    });
  }
  test(
    'lost ticket response stays pending until comparison is available',
    () async {
      await h.a.start();
      h.loseTicket = true;
      await h.b.submit(h.a.view.code);
      expect(h.b.view.phase, AddCodePhase.waiting);
      expect(h.b.view.outcome, AddCodeOutcome.pending);
      expect((await h.joining())['packet'], isNotNull);
      await h.a.check();
      expect(
        logs,
        contains(
          allOf(contains('side=owner'), contains('waitingFor=pairing_proof')),
        ),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=api.add_code.timed_out'),
            contains('operation=ticket'),
            contains('errorCode=e2e_pair_unknown'),
          ),
        ),
      );
      await h.b.check();
      expect(h.b.view.phase, AddCodePhase.comparing);
      expect(h.installed, 0);
    },
  );
  test(
    'cancel then reoffer joins when SAS paints during reconciliation',
    () async {
      await h.a.start();
      final oldCode = h.a.view.code;
      await h.a.reject(mismatch: false);
      await h.a.newCode();
      expect(h.a.view.phase, AddCodePhase.showingCode);
      expect(h.a.view.code, isNot(oldCode));
      final displayed = Completer<void>();
      var painted = false;
      h.b.onChanged = () {
        if (!painted && h.b.view.phase == AddCodePhase.comparing) {
          painted = true;
          // A frame can paint while submit/check still awaits signed status.
          h.b.presented().then(
            displayed.complete,
            onError: displayed.completeError,
          );
        }
      };
      await h.b.submit(h.a.view.code);
      await expectLater(displayed.future, completes);
      await h.settle();
      await h.a.check();
      expect(h.a.view.phase, AddCodePhase.comparingWaiting);
      expect(h.a.view.sas, h.b.view.sas);
      await h.confirmB();
      await h.a.match();
      await h.b.check();
      expect(h.a.view.phase, AddCodePhase.added);
      expect(h.b.view.phase, AddCodePhase.added);
      expect(h.installed, 1);
      expect(
        logs,
        contains(
          allOf(contains('operation=ready'), contains('state=display_pending')),
        ),
      );
      expect(
        logs,
        contains(
          allOf(contains('event=api.add_code.ok'), contains('operation=ready')),
        ),
      );
      expect(
        (await h.call('inspect'))['list']['body']['devices'],
        hasLength(2),
      );
    },
  );
  test(
    'cancel invalidates a painted SAS queued behind reconciliation',
    () async {
      await h.a.start();
      final displayed = Completer<void>(), rejected = Completer<void>();
      var painted = false;
      h.b.onChanged = () {
        if (!painted && h.b.view.phase == AddCodePhase.comparing) {
          painted = true;
          h.b.presented().then(
            displayed.complete,
            onError: displayed.completeError,
          );
          h.b
              .reject(mismatch: false)
              .then(rejected.complete, onError: rejected.completeError);
        }
      };
      await h.b.submit(h.a.view.code);
      await displayed.future;
      await rejected.future;
      await h.settle();
      final op = (await h.store('b', h.binding).readSnapshot())['addCode'];
      expect(op['ready'], isNull);
      expect(op['localConsent'], isNull);
      expect(h.installed, 0);
      expect(
        logs,
        contains(
          allOf(contains('operation=ready'), contains('state=display_retired')),
        ),
      );
      expect(
        logs.where(
          (line) =>
              line.contains('operation=ready') &&
              line.contains('event=api.add_code.ok'),
        ),
        isEmpty,
      );
    },
  );
  for (final expired in [false, true]) {
    test(
      'owner can replace a ${expired ? 'expired' : 'cancelled'} offer',
      () async {
        await h.a.start();
        final oldCode = h.a.view.code;
        if (expired) {
          await h.advance(600001);
          await h.a.check();
        } else {
          await h.a.reject(mismatch: false);
        }
        expect(h.a.view.phase, AddCodePhase.cancelled);
        expect(h.a.view.code, isEmpty);
        await h.a.newCode();
        expect(h.a.view.phase, AddCodePhase.showingCode);
        expect(h.a.view.code, isNot(oldCode));
        await h.b.submit(oldCode);
        expect(h.b.view.phase, AddCodePhase.unavailable);
        await h.b.newCode();
        await h.b.submit(h.a.view.code);
        await h.b.presented();
        await h.settle();
        expect(h.b.view.phase, AddCodePhase.comparing);
        expect(h.installed, 0);
      },
    );
  }
  for (final origin in [
    'https://hermes.unboundchat.net',
    'https://self-hosted.example:17443',
  ]) {
    test(
      'HTTPS setup accepts the connector WSS offer end to end ($origin)',
      () async {
        await h.close();
        h = AddCodeAppHarness(
          mailboxUrl: '$origin/e2e/v1',
          connectorUrl: '${origin.replaceFirst('https:', 'wss:')}/e2e/v1',
          relayOrigin: origin,
        );
        await h.init();
        await h.a.start();
        expect(h.a.view.phase, AddCodePhase.showingCode);
        expect(h.publishCalls, 1);
        final code = h.a.view.code;
        await h.b.submit(code);
        await h.b.presented();
        await h.settle();
        await h.a.check();
        await h.confirmB();
        await h.a.match();
        await h.b.check();
        expect(h.a.view.phase, AddCodePhase.added);
        expect(h.b.view.phase, AddCodePhase.added);
        expect(h.installed, 1);
        expect(logs.join(), isNot(contains(code)));
        expect(logs.join(), isNot(contains(code.replaceAll('-', ''))));
      },
    );
  }
  for (final url in [
    'wss://hermes.unboundchat.net/e2e/other',
    'wss://hermes.unboundchat.net/e2e/v1/',
  ]) {
    test(
      'a signed connector offer cannot change the mailbox path ($url)',
      () async {
        await h.close();
        h = AddCodeAppHarness(
          mailboxUrl: 'https://hermes.unboundchat.net/e2e/v1',
          connectorUrl: url,
          relayOrigin: 'https://hermes.unboundchat.net',
        );
        await h.init();
        await h.a.start();
        expect(h.a.view.phase, AddCodePhase.unavailable);
        expect(h.a.view.code, isEmpty);
        expect(h.publishCalls, 0);
        expect(h.installed, 0);
        expect(
          (await h.call('inspect'))['list']['body']['devices'],
          hasLength(1),
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=api.add_code.degraded'),
              contains('operation=offer'),
              contains('errorRuntimeType=FormatException'),
              contains('reason=scope_mismatch'),
              contains('errorCode=e2e_code_unavailable'),
            ),
          ),
        );
        final saved = (await h.ownerStore.readSnapshot())['addCodeOwner'];
        expect(saved['offer'], isNull);
        expect(logs.join(), isNot(contains(saved['code'])));
      },
    );
  }
  test(
    'lost publication stays unknown and retries the exact saved record',
    () async {
      h.losePublication = true;
      await h.a.start();
      expect(h.a.view.phase, AddCodePhase.unknown);
      expect(h.publishCalls, 1);
      final saved = (await h.ownerStore.readSnapshot())['addCodeOwner'];
      expect(saved['recordHash'], isNotNull);
      expect(logs.join(), contains('event=api.add_code.timed_out'));
      await h.a.check();
      expect(h.a.view.phase, AddCodePhase.showingCode);
      expect(h.publishCalls, 2);
      final retried = (await h.ownerStore.readSnapshot())['addCodeOwner'];
      expect(retried['record'], saved['record']);
      expect(logs.join(), isNot(contains(saved['code'])));
    },
  );
  test('lost first offer retries within the original live witness', () async {
    h.loseOffer = true;
    await h.a.start();
    expect(h.a.view.phase, AddCodePhase.unavailable);
    expect(h.publishCalls, 0);
    expect(logs.join(), contains('event=api.add_code.timed_out'));
    await h.a.check();
    expect(h.a.view.phase, AddCodePhase.showingCode);
    expect(h.publishCalls, 1);
  });
  test(
    'lost first offer cannot establish fresh consent after restart',
    () async {
      h.loseOffer = true;
      await h.a.start();
      expect(
        (await h.ownerStore.readSnapshot())['addCodeOwner']['offer'],
        isNull,
      );
      await h.a.close();
      AddCodeDeadline.invalidateAll();
      h.a = h.owner();
      await h.a.start();
      expect(
        (await h.ownerStore.readSnapshot())['addCodeOwner']['offer'],
        isNotNull,
      );
      expect(h.a.view.phase, AddCodePhase.unavailable);
      expect(h.publishCalls, 0);
      expect(
        logs,
        contains(
          allOf(contains('reason=pair_expired'), contains('errorCode=')),
        ),
      );
    },
  );
  for (final expired in [false, true]) {
    test(
      'substituted counterfeit connector cannot install B '
      '${expired ? 'after genuine expiry' : 'while genuine A never approves'}',
      () async {
        await h.a.start();
        final code = h.a.view.code;
        final genuine = (await h.ownerStore.readSnapshot())['addCodeOwner'];
        if (expired) {
          await h.advance(600001);
          await h.a.check();
        }
        final attacker = AddCodeAppHarness(namespace: 'counterfeit-');
        await attacker.init(resetStorage: false);
        try {
          if (attacker.now < h.now) {
            await attacker.advance(h.now - attacker.now);
          }
          final state = await attacker.ownerStore.readSnapshot();
          final requester = await attacker.ownerKeys.publicDevice();
          expect(
            state['owner'],
            isNot((await h.ownerStore.readSnapshot())['owner']),
          );
          final body = <String, dynamic>{
            ...protocolMap(genuine['request']['request']),
            'record_id': hex(randomBytes(16)),
            'record_salt': hex(randomBytes(16)),
            'requester': requester['id'],
            'clientActionId': hex(randomBytes(16)),
            'owner_key': state['owner'],
            'list_hash': state['listHash'],
          };
          final request = {
            'request': body,
            'owner_signature': hex(
              (await attacker.ownerKeys.sign(
                TrustedAddCode.signaturePayload('offer-request', body),
                owner: true,
              )).bytes,
            ),
          };
          // The attacker knows the genuine code. Its isolated relay substitutes
          // a correctly encrypted ticket backed by a different valid root.
          await attacker.ownerStore.transaction((s) async {
            s['addCodeOwner'] = {
              'request': request,
              'code': code,
              'predecessor': s['list'],
              'state': 'requesting',
              'statusReads': 0,
            };
            s['addCodeCreation'] = {
              'id': body['clientActionId'],
              'attempts': 1,
            };
          });
          AddCodeDeadline.create(
            body['clientActionId'],
            attacker.now,
            attacker.now + 600000,
            () => attacker.now,
          );
          await attacker.comparing();
          expect(attacker.b.view.sas, isNotEmpty);
          await attacker.counterfeitComparison();
          await attacker.a.match();
          expect(attacker.a.view.phase, AddCodePhase.added);
          await attacker.b.check();
          expect(attacker.installed, 0);
          final rejected = await attacker
              .store('b', attacker.binding)
              .readSnapshot();
          expect(rejected['mode'], isNull);
          expect(rejected['addCode']['localConsent'], isNull);
          expect(
            await HermesE2eGatewayStore(
              identity: attacker.identity('b'),
              requireCurrent: () {},
            ).gateways(),
            isEmpty,
          );
          expect(
            (await h.ownerStore.readSnapshot())['addCode']?['approval'],
            isNull,
          );
          expect(
            logs,
            contains(
              allOf(
                contains('operation=receipt'),
                contains('state=blocked'),
                contains('reason=comparison_required'),
                contains('errorCode='),
              ),
            ),
          );
        } finally {
          await attacker.close();
        }
      },
    );
  }
  test(
    'failed rejection journals keep B waiting until persistence retries',
    () async {
      await h.comparing();
      await h.confirmB();
      await h.a.match();
      h.failLocalWrites = 1;
      h.failRejectionWrites = 1;
      await expectLater(h.b.reject(mismatch: false), throwsStateError);
      expect(h.b.view.phase, AddCodePhase.waiting);
      expect(h.installed, 0);
      await h.b.check();
      expect(h.b.view.phase, AddCodePhase.rejected);
      expect(h.installed, 0);
      expect(
        logs,
        contains(
          allOf(
            contains('operation=rejection'),
            contains('state=blocked'),
            contains('errorCode='),
          ),
        ),
      );
    },
  );
  test(
    'binding rejection journal still commits when operation journal fails',
    () async {
      await h.comparing();
      await h.confirmB();
      await h.a.match();
      h.failLocalWrites = 1;
      await expectLater(h.b.reject(mismatch: false), throwsStateError);
      await h.b.close();
      h.b = h.joiner();
      await h.b.start();
      expect(h.installed, 0);
      expect(h.b.view.phase, AddCodePhase.rejected);
      expect(
        logs,
        contains(
          allOf(contains('state=intent_unavailable'), contains('errorCode=')),
        ),
      );
    },
  );
  test(
    'restart repairs operation-journal rejection before accepting receipt',
    () async {
      await h.comparing();
      await h.confirmB();
      await h.a.match();
      await h.local.transaction((s) async {
        s['joining']['rejection'] = 'user_cancelled';
      });
      await h.b.close();
      h.b = h.joiner();
      await h.b.start();
      expect(h.installed, 0);
      expect(h.b.view.phase, AddCodePhase.rejected);
      expect(
        (await h.store('b', h.binding).readSnapshot())['addCode']['fence'],
        'user_cancelled',
      );
      expect(
        logs,
        contains(allOf(contains('operation=rejection'), contains('state=ok'))),
      );
    },
  );
  test(
    'cancel before chain verification can enter and reconcile a new code',
    () async {
      await h.a.start();
      h.losePairResponse = true;
      await h.b.submit(h.a.view.code);
      expect((await h.store('b', h.binding).readSnapshot())['addCode'], isNull);
      await h.b.reject(mismatch: false);
      await h.b.newCode();
      await h.b.check();
      expect(h.b.view.phase, AddCodePhase.entering);
      expect(h.installed, 0);
      expect(
        (await h.local.readSnapshot())['rejectedJoins'].single['terminal'],
        isTrue,
      );
      expect(
        logs,
        contains(
          allOf(
            contains('operation=ticket'),
            contains('reason=timeout'),
            contains('errorCode='),
          ),
        ),
      );
    },
  );
  test(
    'unavailable survivor evidence preserves staging until signed terminal',
    () async {
      await h.comparing();
      await h.confirmB();
      h.holdCommit = true;
      await h.a.match();
      await h.advance(600001);
      h.loseEvidence = true;
      final relay = h.relay();
      try {
        final survivor = AddCodeSurvivor(
          store: h.ownerStore,
          keys: h.ownerKeys,
          relay: relay,
        );
        await expectLater(survivor.reconcile(), throwsA(isA<Exception>()));
        expect((await h.ownerKeys.store.readSnapshot())['staged'], isNotNull);
        expect(
          logs,
          contains(
            allOf(
              contains('state=survivors_unavailable'),
              contains('errorCode='),
            ),
          ),
        );
        await survivor.reconcile();
        expect((await h.ownerKeys.store.readSnapshot())['staged'], isNull);
      } finally {
        relay.close();
      }
    },
  );
  test(
    'suspended pre-proof redemption refuses both peers instead of stalling',
    () async {
      await h.a.start();
      h.loseTicket = true;
      await h.b.submit(h.a.view.code);
      expect((await h.joining())['offer'], isNull);
      AddCodeDeadline.invalidateAll();
      await h.b.check();
      await h.settle();
      expect(
        (await h.call('inspect'))['diagnostics'],
        contains('trusted_add_code_terminal_cancelled'),
      );
      await h.a.check();
      expect(h.b.view.outcome, AddCodeOutcome.refused);
      expect(h.a.view.outcome, AddCodeOutcome.refused);
      expect(h.installed, 0);
      expect(
        logs,
        contains(
          allOf(
            contains('state=consent_unavailable'),
            contains('reason=recovery_blocked'),
            contains('errorRuntimeType=FormatException'),
            contains('errorCode=e2e_code_unavailable'),
          ),
        ),
      );
      await h.b.newCode();
      await h.a.newCode();
      await h.b.submit(h.a.view.code);
      await h.b.presented();
      await h.settle();
      await h.confirmB();
      await h.a.match();
      await h.b.check();
      expect(h.b.view.phase, AddCodePhase.added);
      expect(h.installed, 1);
      expect(
        logs.join(),
        isNot(contains('state=rejected_history_unavailable')),
      );
    },
  );

  test(
    'restart retrieves exact reserved ticket and refuses without renewing consent',
    () async {
      await h.a.start();
      h.loseTicket = true;
      await h.b.submit(h.a.view.code);
      expect((await h.joining())['offer'], isNull);
      await h.b.close();
      AddCodeDeadline.invalidateAll();
      h.b = h.joiner();
      await h.b.start();
      expect((await h.joining())['offer'], isNotNull);
      expect(h.b.view.phase, AddCodePhase.rejected);
      await h.b.match();
      expect(h.installed, 0);
      expect(
        logs,
        contains(
          allOf(
            contains('operation=comparison'),
            contains('state=unavailable'),
            contains('errorCode='),
          ),
        ),
      );
    },
  );
  test(
    'replaced rejected join reconciles commit without admitting content',
    () async {
      await h.comparing();
      await h.confirmB();
      await h.a.match();
      await h.b.newCode();
      await h.b.check();
      final state = await h.store('b', h.binding).readSnapshot();
      expect(state['addCode'], isNull);
      expect(state['addCodeHistory'].values.single['state'], 'rejected_commit');
      expect(h.installed, 0);
      expect(
        (await h.local.readSnapshot())['rejectedJoins'].single['terminal'],
        isTrue,
      );
      expect(logs, contains(contains('state=rejected_history_ok')));
    },
  );
  test('survivor recovers evidence after ordinary key activation', () async {
    await h.comparing();
    await h.confirmB();
    await h.a.match();
    final relay = h.relay();
    try {
      await AddCodeSurvivor(
        store: h.ownerStore,
        keys: h.ownerKeys,
        relay: relay,
      ).reconcile();
    } finally {
      relay.close();
    }
    expect(
      (await h.ownerStore.readSnapshot())['addCodeSurvivors']
          .values
          .single['state'],
      'committed',
    );
    expect(
      (await h.ownerKeys.store.readSnapshot())['addCodeEvidenceKeys'],
      isEmpty,
    );
  });
  test('old committed evidence preserves a later staged revoke key', () async {
    await h.comparing();
    await h.confirmB();
    h.loseCommit = true;
    await h.a.match();
    final client = await h.ownerClient();
    final head = protocolMap((await h.call('inspect'))['list']);
    await client.installList(head, head['body']['owner_key']);
    for (final packet in (await h.call('snapshot'))['envelopes']) {
      await client.receive(canonical(packet));
    }
    final nextPlan = hex(randomBytes(16));
    final proposal = await h.ownerKeys.proposeRotation(
      nextPlan,
      head['body']['epoch'] + 1,
      hex(await sha256(canonical(head))),
    );
    final relay = h.relay();
    try {
      await AddCodeSurvivor(
        store: h.ownerStore,
        keys: h.ownerKeys,
        relay: relay,
      ).reconcile();
    } finally {
      relay.close();
    }
    expect(
      (await h.ownerKeys.store.readSnapshot())['staged']['proposal'],
      proposal,
    );
    expect(
      (await h.ownerStore.readSnapshot())['addCodeSurvivors']
          .values
          .single['state'],
      'committed',
    );
    expect(logs.join(), contains('state=survivors_ok'));
  });
  test(
    'locator overflow replaces terminal offers and stops at eight attempts',
    () async {
      h.capacityFailures = 2;
      await h.a.start();
      expect(h.publishCalls, 3);
      expect(h.a.view.phase, AddCodePhase.showingCode);
      final first = await h.ownerStore.readSnapshot();
      expect(first['addCodeOwnerHistory'].length, 2);
      expect(first['addCodeCreation']['attempts'], 3);
      await h.a.reject(mismatch: false);
      h.capacityFailures = 10;
      h.publishCalls = 0;
      await h.a.newCode();
      expect(h.publishCalls, 8);
      expect(h.a.view.phase, AddCodePhase.cancelled);
      expect(
        logs,
        contains(allOf(contains('state=locator_full'), contains('errorCode='))),
      );
    },
  );
  test(
    'verified success survives deletion timeout and retries cleanup',
    () async {
      await h.comparing();
      final saved = await h.ownerStore.readSnapshot();
      final secret =
          saved['addCodeOwner']['offer']['body']['invitation']['body']['qr']['secret']
              as String;
      await h.confirmB();
      h.deleteFailures = 1;
      await h.a.match();
      expect(h.a.view.phase, AddCodePhase.added);
      expect(
        (await h.ownerStore.readSnapshot())['addCodeOwner']['cleanupPending'],
        isTrue,
      );
      await h.a.check();
      expect(
        (await h.ownerStore.readSnapshot())['addCodeOwner']['cleanupPending'],
        isFalse,
      );
      expect(
        jsonEncode(await h.ownerStore.readSnapshot()).contains(secret),
        isFalse,
      );
      expect(
        logs,
        contains(
          allOf(
            contains('state=cleanup_unavailable'),
            contains('reason=timeout'),
          ),
        ),
      );
    },
  );

  test(
    'production Dart A/B services pair through real relay and connector',
    () async {
      await h.comparing();
      expect(h.b.view.phase, AddCodePhase.comparing);
      expect(h.a.view.phase, AddCodePhase.comparingWaiting);
      expect(h.a.view.sas, h.b.view.sas);
      await h.confirmB();
      await h.a.match();
      await h.a.check();
      await h.b.check();
      expect(h.a.view.phase, AddCodePhase.added);
      expect(h.b.view.phase, AddCodePhase.added);
      expect(h.installed, 1);
    },
  );
  test(
    'counterfeit root and valid network signatures cannot create B consent',
    () async {
      await h.comparing();
      await h.counterfeitComparison();
      await h.a.match();
      await h.b.check();
      expect(h.installed, 0);
      expect((await h.store('b', h.binding).readSnapshot())['mode'], isNull);
      expect(
        logs,
        contains(
          allOf(
            contains('operation=receipt'),
            contains('state=blocked'),
            contains('errorCode='),
          ),
        ),
      );
    },
  );
  for (final owner in [true, false]) {
    test(
      'SAS mismatch on ${owner ? 'A' : 'B'} prevents installation',
      () async {
        await h.comparing();
        await (owner ? h.a : h.b).reject(mismatch: true);
        await h.a.check();
        await h.b.check();
        expect(h.installed, 0);
        expect(
          logs,
          contains(
            allOf(contains('operation=rejection'), contains('state=ok')),
          ),
        );
      },
    );
  }
  test('expiry never installs B and is diagnosed', () async {
    await h.comparing();
    await h.advance(600001);
    await h.b.match();
    await h.a.check();
    await h.b.check();
    expect(h.installed, 0);
    expect(
      logs,
      contains(allOf(contains('errorCode='), contains('reason=pair_expired'))),
    );
  });
  test('lost commit response reconciles only from verified receipt', () async {
    await h.comparing();
    await h.confirmB();
    h.loseCommit = true;
    await h.a.match();
    expect(h.a.view.phase, AddCodePhase.unknown);
    await h.a.check();
    await h.b.check();
    expect(h.a.view.phase, AddCodePhase.added);
    expect(h.installed, 1);
  });
  test('cancel before commit wins and leaves B blocked', () async {
    await h.comparing();
    await h.confirmB();
    h.holdCommit = true;
    await h.a.match();
    await h.a.reject(mismatch: false);
    await h.b.check();
    expect(h.installed, 0);
    expect(h.a.view.phase, AddCodePhase.cancelled);
  });
  for (final committed in [false, true]) {
    test(
      'survivor independently reconciles ${committed ? 'commit' : 'expired staging'}',
      () async {
        await h.comparing();
        await h.confirmB();
        h.holdCommit = !committed;
        h.loseCommit = committed;
        await h.a.match();
        if (!committed) await h.advance(600001);
        final relay = h.relay();
        try {
          await AddCodeSurvivor(
            store: h.ownerStore,
            keys: h.ownerKeys,
            relay: relay,
          ).reconcile();
        } finally {
          relay.close();
        }
        final state = await h.ownerStore.readSnapshot();
        final records = state['addCodeSurvivors'] as Map;
        expect(
          records.values.single['state'],
          committed ? 'committed' : 'terminal',
        );
        expect(state['list']['body']['epoch'], committed ? 2 : 1);
        expect((await h.ownerKeys.store.readSnapshot())['staged'], isNull);
        if (!committed) expect(state['deviceChange'], isNull);
      },
    );
  }
  test('A cancel after commit reports device added before cancel', () async {
    await h.comparing();
    await h.confirmB();
    await h.a.match();
    await h.a.reject(mismatch: false);
    await h.b.check();
    expect(h.a.view.phase, AddCodePhase.addedBeforeCancel);
    expect(h.installed, 1);
  });
  test(
    'B rejection survives service/connector restart after commit won',
    () async {
      await h.comparing();
      await h.confirmB();
      await h.a.match();
      await h.b.reject(mismatch: false);
      await h.b.close();
      await h.call('restart');
      h.b = h.joiner();
      await h.b.start();
      await h.b.check();
      expect(h.installed, 0);
      expect(h.b.view.phase, AddCodePhase.rejected);
      final state = await h.store('b', h.binding).readSnapshot();
      expect(state['addCode']['fence'], 'user_cancelled');
      expect(state['addCodeContentBlocked'], isTrue);
      final routes = await HermesE2eGatewayStore(
        identity: LocalDataIdentity.authenticated('b'),
        requireCurrent: () {},
      ).gateways();
      expect(routes, isEmpty);
    },
  );
}

final class _LostCancelHarness extends AddCodeAppHarness {
  bool loseCancel = false;
  int cancels = 0;

  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body,
  ) async {
    final result = await super.request(operation, body);
    if (operation == 'trusted_add_cancel') {
      cancels++;
      if (loseCancel) {
        loseCancel = false;
        throw TimeoutException('fixture_cancel_unknown');
      }
    }
    return result;
  }
}
