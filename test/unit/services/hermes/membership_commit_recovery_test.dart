// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/mailbox_auth.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'an owned revoke plan leaves proposal submission to its request owner',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      final store = actor.transport.protocol.store;
      final before = await store.readSnapshot();
      final action = 'cd' * 16;
      await store.transaction((s) async {
        s['deviceChange'] = {'actionId': action, 'pairId': null};
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await f.mailbox.reply('membership_plan', {
        'plan_id': 'ab' * 16,
        'clientActionId': action,
        'previous': before['listHash'],
        'next_epoch': 2,
        'remove': [before['list']['body']['devices'][1]['id']],
        'added': null,
        'proposals': <Object?>[],
        'candidate_hash': null,
      });
      await actor.poll();
      expect(f.mailbox.keyProposals, isEmpty);
      expect((await store.readSnapshot())['normalProposal'], isNull);
      expect(logs.join(), contains('state=request_owner'));
    },
  );

  for (final (retirement, loss, stalled) in [
    for (final retirement in ['restart', 'tick'])
      for (final loss in ['none', 'before', 'after']) (retirement, loss, null),
    ('tick', 'none', 'agent_profile_v1'),
    ('tick', 'none', 'conversations'),
    ('tick', 'none', 'proof_failure'),
    ('tick', 'delayed', null),
    ('tick', 'auth_race', null),
    ('tick', 'delayed_notice', null),
  ]) {
    test(
      'a saved removal commits before a replacement reader negotiates: $retirement $loss stalled=$stalled',
      () async {
        final f = await runtimeTestFixture();
        final logs = <String>[];
        var remainingAdmissions = -1;
        Map<String, dynamic>? revisionNotice;
        _MembershipMailbox? revisionMailbox;
        var noticeInjected = false;
        AppLogger.instance.installSessionSink((line) {
          logs.add(line);
          if (!noticeInjected &&
              revisionNotice != null &&
              line.contains('stage=membership_revision_wait') &&
              line.contains('state=started')) {
            // This authenticated hint belongs to the predecessor socket while
            // registration is still pending. It must use the ordinary decoder.
            noticeInjected = true;
            revisionMailbox!.frames.add(revisionNotice);
          }
          if (stalled == 'proof_failure' &&
              line.contains('stage=membership_publish') &&
              line.contains('state=queued')) {
            remainingAdmissions = 1;
          }
        });
        addTearDown(AppLogger.instance.clearSessionSink);
        final store = SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-vector',
          requireCurrent: () {},
        );
        final keys = BindingKeys(store.related(ProtocolRecord.authority));
        final before = await store.readSnapshot();
        final list = protocolMap(before['list']);
        final self = await keys.publicDevice();
        if (loss == 'delayed_notice') {
          await store.transaction((s) async {
            s['r7AcceptedIdentity'] = {
              'endpoint': self['id'],
              'sign_key': self['sign_key'],
            };
            s['r7VerifiedLists'] = [s['list']];
          });
          revisionNotice = {
            'type': 'add_auto_notice',
            'group_id': 'aa' * 16,
            'envelope': await buildEnvelope(
              {
                ...protocolMap(f.mailbox.envelopes.first['header']),
                'id': 'bb' * 16,
                'recipients': [
                  {'id': self['id'], 'key_id': self['key_id']},
                ],
              },
              {
                'kind': 'trusted_add_auto_v1',
                'revision': 7,
                'operation': 'status_changed',
                'body': {
                  ...TrustedAddAuto.mode,
                  'group_id': 'aa' * 16,
                  'binding': store.binding,
                },
              },
              {
                'body': {
                  ...protocolMap(list['body']),
                  'devices': [self],
                },
              },
              f.mailbox.connector.sign,
            ),
          };
        }
        final plan = 'ab' * 16;
        final proposal = await keys.proposeRotation(
          plan,
          2,
          before['listHash'],
        );
        final connectorSeed = randomBytes(32);
        final connectorPair = await X25519().newKeyPairFromSeed(connectorSeed);
        final connector = {
          ...protocolMap(list['body']['connector']),
          'key_id': 'cd' * 16,
          'enc_key': hex((await connectorPair.extractPublicKey()).bytes),
        };
        connectorPair.destroy();
        final unsigned = {
          'body': {
            ...protocolMap(list['body']),
            'epoch': 2,
            'previous': before['listHash'],
            'connector': connector,
            'devices': [
              {
                ...self,
                'key_id': proposal['body']['key_id'],
                'enc_key': proposal['body']['enc_key'],
              },
            ],
          },
          'signer': 'owner',
        };
        final fixture = protocolMap(
          jsonDecode(
            File('test/fixtures/protocol/e2e-v1.json').readAsStringSync(),
          ),
        );
        final owner = await Ed25519().newKeyPairFromSeed(
          unhex(fixture['keys']['owner_seed']),
        );
        final candidate = {
          ...unsigned,
          'signature': hex(
            (await Ed25519().sign([
              ...domain('device-list'),
              ...canonical(unsigned),
            ], keyPair: owner)).bytes,
          ),
        };
        owner.destroy();
        await verifyDeviceList(candidate, before['owner'], list);
        Future<void> saveCandidate() => store.transaction((s) async {
          s['deviceChange'] = {
            'actionId': 'ef' * 16,
            'planId': plan,
            'previous': s['listHash'],
            'epoch': 1,
            'pairId': null,
            'candidate': candidate,
          };
        });
        if (retirement == 'restart') await saveCandidate();
        final mailbox =
            _MembershipMailbox(f.mailbox.connector, candidate, connectorSeed)
              ..loss = loss == 'delayed_notice' || loss == 'auth_race'
                  ? 'delayed'
                  : loss;
        revisionMailbox = mailbox;
        var connections = 0;
        mailbox.envelopes.addAll(f.mailbox.envelopes);
        final runtime = HermesE2eRuntime(
          identity: const LocalDataIdentity.guest(),
          repository: f.runtime.repository,
          requireCurrent: () {
            if (remainingAdmissions == 0) {
              throw StateError('partition_unavailable');
            }
            if (remainingAdmissions > 0) remainingAdmissions--;
          },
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
                connections++;
                if (loss == 'auth_race' && connections == 3) {
                  throw MailboxAuthException('stale_epoch');
                }
                mailbox.connectedEpoch = epoch;
                return mailbox;
              },
        );
        addTearDown(() async {
          await mailbox._adoption;
          await runtime.close();
          await f.runtime.close();
          await f.db.close();
        });
        await runtime.start(runtimeTestRoutes);
        Future<void>? tick;
        if (retirement == 'tick') {
          // The shared fixture starts as an admin. Restore owner authority
          // before its first owner-only membership scan.
          await keys.store.transaction((s) async {
            s['ownerSeed'] = base64Encode(unhex(fixture['keys']['owner_seed']));
          });
          // The reader is healthy when prepare finishes. Saving the candidate
          // during its poll fences the tick's next ordinary request, retiring
          // that reader while commit waits for the tick to settle.
          mailbox.holdFetch = Completer<void>();
          mailbox.fetchEntered = Completer<void>();
          tick = runtime.tick();
          await mailbox.fetchEntered!.future;
          await saveCandidate();
        }
        expect(mailbox.commits, 0);
        expect(logs.join(), contains('stage=open_protocol'));
        if (stalled != null && stalled != 'proof_failure') {
          mailbox.stallOperation = stalled;
          mailbox.initializationHold = Completer<void>();
        }
        final committed = runtime.commitMembership('gw-vector', {
          'plan_id': plan,
          'list': candidate,
        });
        mailbox.holdFetch?.complete();
        await tick;
        if (stalled == 'proof_failure') {
          try {
            await expectLater(committed, throwsStateError);
            expect(
              logs.join(),
              allOf(
                contains('stage=membership_proof'),
                contains('errorRuntimeType=StateError'),
                contains('errorCode=async_read_failed'),
              ),
            );
          } finally {
            remainingAdmissions = -1;
          }
          return;
        }
        try {
          await committed.timeout(const Duration(seconds: 2));
          if (stalled != null) {
            await mailbox.initializationEntered.future.timeout(
              const Duration(seconds: 2),
            );
            expect(mailbox.initializationHold!.isCompleted, isFalse);
            // Protocol and conversation reads remain independent after the
            // exact signed candidate has authenticated adoption evidence.
            expect(
              (await store.readSnapshot())['membershipConfirmed'],
              hex(await sha256(canonical(candidate))),
            );
          }
        } finally {
          mailbox.initializationHold?.complete();
        }
        if (retirement == 'tick') {
          expect(
            logs,
            contains(
              allOf(
                contains('stage=tick'),
                contains('reason=revision_conflict'),
              ),
            ),
          );
        }
        final settled = await store.readSnapshot();
        expect(mailbox.commits, 1);
        expect(settled['listHash'], hex(await sha256(canonical(candidate))));
        expect(settled['membershipConfirmed'], settled['listHash']);
        expect(settled['deviceChange'], isNull);
        expect(logs.join(), contains('state=membership_reconciled'));
        expect(logs.join(), contains('stage=membership_publish'));
        if (loss == 'before' || loss == 'after') {
          expect(
            logs,
            contains(
              allOf(
                contains('event=api.hermes_connect.timed_out'),
                contains('state=membership_unknown'),
                contains('errorCode='),
              ),
            ),
          );
        }
        if (loss == 'before') {
          expect(mailbox.commitWires, hasLength(2));
          expect(mailbox.commitWires[0], mailbox.commitWires[1]);
        }
        if (loss.startsWith('delayed')) {
          final opens = logs
              .where(
                (line) =>
                    line.contains('operation=e2e_runtime_open state=started'),
              )
              .length;
          debugPrint(
            'MEMBERSHIP delayedAdoptionMs=1300 connections=$connections '
            'runtimeOpens=$opens '
            'revisionConflicts=${logs.where((line) => line.contains('stage=membership_reconnect') && line.contains('reason=revision_conflict')).length}',
          );
          expect(
            logs.where(
              (line) =>
                  line.contains('stage=membership_reconnect') &&
                  line.contains('reason=revision_conflict'),
            ),
            isEmpty,
          );
          // One predecessor reader waits for invalidation; the successor
          // connection verifies the signed chain and connector scope.
          expect(opens, lessThanOrEqualTo(3));
          // Synchronizing a successor list reconnects once with its epoch.
          expect(connections, lessThanOrEqualTo(4));
          expect(
            logs,
            contains(
              allOf(
                contains('stage=membership_revision_wait'),
                contains('durationMs='),
                contains('errorRuntimeType='),
                contains('errorCode='),
              ),
            ),
          );
        }
        if (loss == 'auth_race') {
          expect(connections, greaterThanOrEqualTo(4));
          expect(
            logs,
            contains(
              allOf(
                contains('stage=membership_reconnect'),
                contains('errorRuntimeType=ApplicationError'),
              ),
            ),
          );
        }
        if (loss == 'delayed_notice') {
          expect(noticeInjected, isTrue);
          expect(logs.join(), contains('event=add_auto.notice.ok'));
        }
        // Re-entry after authenticated adoption only observes the signed head.
        await runtime.commitMembership('gw-vector', {
          'plan_id': plan,
          'list': candidate,
        });
        expect(mailbox.commits, 1);
      },
    );
  }
}

class _MembershipMailbox extends RuntimeTestMailbox {
  _MembershipMailbox(super.connector, this.candidate, this.seed);
  final Map<String, dynamic> candidate;
  final List<int> seed;
  int commits = 0;
  String loss = 'none';
  Completer<void>? initializationHold;
  final initializationEntered = Completer<void>();
  String? stallOperation;
  final commitWires = <List<int>>[];
  Future<void>? _adoption;
  int connectedEpoch = 1;

  @override
  Future<Map<String, dynamic>> next() async {
    if (frames.isEmpty && _adoption != null) {
      await _adoption;
      if (connectedEpoch < 2) throw const SocketException('epoch_invalidated');
    }
    if (frames.isEmpty && commits > 0 && connectedEpoch < 2) {
      throw const SocketException('epoch_invalidated');
    }
    return super.next();
  }

  @override
  Future<void> publish(List<int> wire) async {
    final envelope = protocolMap(parseCanonical(wire));
    final old = await connector.store.readSnapshot();
    final payload = protocolMap(
      await openEnvelope(
        envelope,
        connector.endpoint,
        connector.recipientKey,
        protocolMap(old['list']),
      ),
    );
    if (payload['operation'] != 'membership_commit') {
      if (commits > 0 && payload['operation'] == stallOperation) {
        if (!initializationEntered.isCompleted) {
          initializationEntered.complete();
        }
        await initializationHold?.future;
      }
      return super.publish(wire);
    }
    if (loss == 'delayed') {
      if (_adoption != null) return;
      loss = 'none';
      _adoption = Future<void>.delayed(
        const Duration(milliseconds: 1300),
      ).then((_) => _adopt(wire, old, payload));
      return;
    }
    commitWires.add(List<int>.of(wire));
    if (loss == 'before') {
      loss = 'none';
      throw TimeoutException('commit_publication_unknown');
    }
    await _adopt(wire, old, payload);
    if (loss == 'after') {
      loss = 'none';
      throw TimeoutException('commit_receipt_lost');
    }
  }

  Future<void> _adopt(
    List<int> wire,
    Map<String, dynamic> old,
    Map<String, dynamic> payload,
  ) async {
    await connector.receive(wire);
    expect(
      canonicalString(payload['body']['list']),
      canonicalString(candidate),
    );
    commits++;
    await connector.installList(candidate, old['owner']);
    connector = ProtocolClient(
      store: connector.store,
      endpoint: connector.endpoint,
      recipientKey: await HpkeRecipient.fromSeed(seed),
      sign: connector.sign,
      validatePayload: (_, _) {},
    );
    offeredLists = [candidate];
    envelopes.clear();
    await reply('device_scope', {
      'endpoint': candidate['body']['devices'][0]['id'],
      'scope': mailboxScope,
    });
  }
}
