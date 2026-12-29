// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/add_code_refresh.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_survivor.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_transport.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final receipt in ['stored', 'lost', 'changed']) {
    test(
      'session publication honors exact storage receipt: $receipt',
      () async {
        final f = await runtimeTestFixture();
        addTearDown(() async {
          await f.runtime.close();
          await f.db.close();
        });
        await f.runtime.start(runtimeTestRoutes);
        final base = (await f.runtime.gateway('gw-vector')).transport.protocol;
        final mailbox = _StorageReceiptMailbox(f.mailbox, receipt);
        var elapsed = 0;
        final transport = HermesE2eTransport(
          protocol: base,
          mailbox: mailbox,
          monotonicNow: () => elapsed,
        );
        final actor = HermesE2eGateway(
          transport: transport,
          mailbox: mailbox,
          apply: (_) async => null,
          requireCurrent: () {},
        );
        addTearDown(actor.close);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final wire = await transport.enqueue('protocol', {
          'maxVersion': 3,
          'accept': <String>[],
        });
        final id = protocolMap(parseCanonical(wire))['header']['id'];
        await transport.flush();
        if (receipt == 'changed') {
          await expectLater(actor.poll(), throwsFormatException);
          expect(logs.join(), contains('stage=gateway_serial'));
          expect(logs.join(), contains('errorRuntimeType=FormatException'));
          expect(logs.join(), contains('errorCode=async_read_failed'));
          return;
        }
        await actor.poll();
        await transport.flush();
        expect(
          mailbox.publications.where((p) => p == id).length,
          receipt == 'stored' ? 1 : greaterThan(1),
        );
        if (receipt == 'stored') {
          expect(logs.join(), contains('stage=mailbox_publication'));
          expect(logs.join(), contains('state=retained'));
          // Relay storage is not DeliveryAck: keep the exact outbox and replay
          // it when the session is replaced, even without another App request.
          final outbox = (await base.store.readSnapshot())['outbox'] as List;
          expect(outbox.any((row) => row['id'] == id), true);
          await HermesE2eTransport(protocol: base, mailbox: mailbox).flush();
          expect(mailbox.publications.where((p) => p == id).length, 2);
          elapsed = 60001;
          await transport.flush();
          expect(
            mailbox.publications.where((p) => p == id).length,
            3,
            reason: 'a storage witness cannot suppress retry indefinitely',
          );
        }
      },
    );
  }
  for (final variant in ['valid', 'forged', 'malformed', 'wake']) {
    test('installed reader accepts retained join status: $variant', () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final base = (await f.runtime.gateway('gw-vector')).transport.protocol;
      final device = await base.keys!.publicDevice();
      final before = await base.store.readSnapshot();
      final list = protocolMap(before['list']);
      final envelope = await buildEnvelope(
        {
          'v': 1,
          'mode': 'e2e_v1',
          'binding': base.store.binding,
          'epoch': 1,
          'sender': list['body']['connector']['id'],
          'seq': 1,
          'id': 'ed' * 16,
          'time': 1,
          'notify_class': 'silent',
          'bucket': 32768,
          'nonce': 'ba' * 12,
          'recipients': [
            {'id': device['id'], 'key_id': device['key_id']},
          ],
        },
        {
          'kind': 'trusted_add_code_v1',
          'revision': 6,
          'operation': 'join_status',
          'body': {
            'request_id': 'aa' * 16,
            'offer_hash': 'bb' * 32,
            'transcript_hash': null,
            'state': 'joining',
            'missing_survivors': variant == 'malformed' ? 'invalid' : 0,
            'approval': null,
            'plan_binding': null,
            'list': null,
            'receipt': null,
            'terminal': null,
          },
        },
        {
          'body': {
            ...protocolMap(list['body']),
            'devices': [device],
          },
        },
        f.mailbox.connector.sign,
      );
      if (variant == 'forged') envelope['signature'] = '00' * 64;
      final mailbox = _NoticeBeforeEraseMailbox(f.mailbox, {
        'type': 'add_code_notice',
        'pair_id': 'cc' * 16,
        'envelope': envelope,
      });
      final wakeMailbox = variant == 'wake'
          ? _RequestWakeMailbox(mailbox, base.store.binding, base.endpoint)
          : null;
      if (wakeMailbox != null) mailbox.injected = true;
      final actor = HermesE2eGateway(
        transport: HermesE2eTransport(protocol: base, mailbox: mailbox),
        mailbox: wakeMailbox ?? mailbox,
        apply: (_) async => null,
        requireCurrent: () {},
      );
      addTearDown(actor.close);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final request = actor.request('protocol', {
        'maxVersion': 3,
        'accept': <String>[],
      });
      if (variant == 'valid' || variant == 'wake') {
        expect((await request)['protocolVersion'], 3);
        if (wakeMailbox == null) expect(mailbox.returnedErase, true);
        expect(logs.join(), contains('state=join_status'));
        expect(
          (await base.store.readSnapshot())['listHash'],
          before['listHash'],
        );
        expect(f.mailbox.peakReaders, 1);
        if (variant == 'wake') {
          expect(
            wakeMailbox!.nextFetchMs,
            lessThan(200),
            reason: 'a socket notice interrupts the request fallback timer',
          );
          expect(logs.join(), contains('state=notice_wake'));
        }
      } else {
        await expectLater(request, throwsFormatException);
        expect(logs.join(), contains('stage=gateway_serial'));
        expect(logs.join(), contains('errorRuntimeType=FormatException'));
        expect(logs.join(), contains('errorCode=async_read_failed'));
      }
    });
  }
  for (final cleanupLost in [false, true]) {
    test(
      'verified reply precedes erase acknowledgment cleanupLost=$cleanupLost',
      () async {
        final f = await runtimeTestFixture();
        addTearDown(() async {
          await f.runtime.close();
          await f.db.close();
        });
        await f.runtime.start(runtimeTestRoutes);
        final base = (await f.runtime.gateway('gw-vector')).transport.protocol;
        final mailbox = _HoldingEraseMailbox(f.mailbox)
          ..cleanupLost = cleanupLost;
        final protocol = ProtocolClient(
          store: base.store,
          keys: base.keys,
          endpoint: base.endpoint,
          recipientKey: base.recipientKey,
          sign: base.sign,
          validatePayload: base.validatePayload,
          addAutoEnabled: true,
        );
        final actor = HermesE2eGateway(
          transport: HermesE2eTransport(protocol: protocol, mailbox: mailbox),
          mailbox: mailbox,
          apply: (_) async => null,
          requireCurrent: () {},
        );
        addTearDown(actor.close);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var completed = false;
        final reply = actor
            .request('protocol', {'maxVersion': 3, 'accept': <String>[]})
            .then((v) {
              completed = true;
              return v;
            });
        await mailbox.entered.future;
        await Future<void>.delayed(Duration.zero);
        try {
          expect(
            completed,
            true,
            reason: 'verified App evidence must not wait on relay copy cleanup',
          );
        } finally {
          mailbox.release.complete();
          expect((await reply)['protocolVersion'], 3);
        }
        expect(f.mailbox.peakReaders, 1);
        if (cleanupLost) {
          await expectLater(actor.poll(), throwsA(isA<SocketException>()));
          expect(logs.join(), contains('stage=gateway_serial'));
          expect(logs.join(), contains('errorRuntimeType=SocketException'));
          expect(logs.join(), contains('errorCode=async_read_failed'));
        }
      },
    );
  }
  for (final background in [false, true]) {
    test(
      'next publication precedes previous erase ACK background=$background',
      () async {
        final f = await runtimeTestFixture();
        addTearDown(() async {
          await f.runtime.close();
          await f.db.close();
        });
        await f.runtime.start(runtimeTestRoutes);
        final base = (await f.runtime.gateway('gw-vector')).transport.protocol;
        final mailbox = _HoldingEraseMailbox(f.mailbox);
        final protocol = ProtocolClient(
          store: base.store,
          keys: base.keys,
          endpoint: base.endpoint,
          recipientKey: base.recipientKey,
          sign: base.sign,
          validatePayload: base.validatePayload,
          addAutoEnabled: true,
        );
        final actor = HermesE2eGateway(
          transport: HermesE2eTransport(protocol: protocol, mailbox: mailbox),
          mailbox: mailbox,
          apply: (_) async => null,
          requireCurrent: () {},
        );
        addTearDown(actor.close);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var firstDone = false;
        final first =
            (background
                    ? actor.poll()
                    : actor.request('protocol', {
                        'maxVersion': 3,
                        'accept': <String>[],
                      }))
                .then((_) => firstDone = true);
        await mailbox.entered.future;
        final previous = mailbox.publications;
        final second = actor.request('protocol', {
          'maxVersion': 3,
          'accept': <String>[],
        });
        await Future<void>.delayed(const Duration(milliseconds: 100));
        try {
          expect(firstDone, true, reason: 'cleanup does not own the reader');
          expect(
            mailbox.publications,
            greaterThan(previous),
            reason: 'copy cleanup cannot own the next publication',
          );
        } finally {
          mailbox.release.complete();
          await first;
          expect((await second)['protocolVersion'], 3);
        }
        expect(f.mailbox.peakReaders, 1);
        expect(logs.join(), contains('state=ack_deferred'));
      },
    );
  }
  for (final forged in [false, true]) {
    test(
      'commit reader dispatches authenticated r7 evidence forged=$forged',
      () async {
        final f = await runtimeTestFixture();
        addTearDown(() async {
          await f.runtime.close();
          await f.db.close();
        });
        await f.runtime.start(runtimeTestRoutes);
        final base = (await f.runtime.gateway('gw-vector')).transport.protocol;
        final v = protocolMap(
          jsonDecode(
            File(
              'protocol/vectors/trusted-add-auto-v1-r7.json',
            ).readAsStringSync(),
          ),
        );
        final start = v['start']['body'];
        final device = await base.keys!.publicDevice();
        await base.store.transaction((s) async {
          s['r7AcceptedIdentity'] = {
            'endpoint': device['id'],
            'sign_key': device['sign_key'],
          };
          s['addAuto'] = {
            'owner': true,
            'group': start['group_id'],
            'pairId': start['pair_id'],
            'approval': v['approval'],
            'evidenceRequest': v['evidence_request'],
          };
        });
        final list = protocolMap((await base.store.readSnapshot())['list']);
        final envelope = await buildEnvelope(
          {
            'v': 1,
            'mode': 'e2e_v1',
            'binding': base.store.binding,
            'epoch': 1,
            'sender': list['body']['connector']['id'],
            'seq': 1,
            'id': 'ed' * 16,
            'time': 1,
            'notify_class': 'silent',
            'bucket': 32768,
            'nonce': 'ba' * 12,
            'recipients': [
              {'id': device['id'], 'key_id': device['key_id']},
            ],
          },
          {
            'kind': 'trusted_add_auto_v1',
            'revision': 7,
            'operation': 'evidence',
            'body': v['evidence_result'],
          },
          {
            'body': {
              ...protocolMap(list['body']),
              'devices': [device],
            },
          },
          f.mailbox.connector.sign,
        );
        if (forged) envelope['signature'] = '00' * 64;
        final mailbox = _CommitPushMailbox({
          'type': 'add_auto_notice',
          'group_id': start['group_id'],
          'envelope': envelope,
        });
        final actor = HermesE2eGateway(
          transport: HermesE2eTransport(protocol: base, mailbox: mailbox),
          mailbox: mailbox,
          apply: (_) async => null,
          requireCurrent: () {},
        );
        addTearDown(actor.close);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final work = actor.flushAddCodeCommit(start['pair_id']);
        if (forged) {
          await expectLater(work, throwsFormatException);
          expect(
            (await base.store.readSnapshot())['addAuto']['notices'],
            isNull,
          );
          expect(logs.join(), contains('stage=gateway_serial'));
          expect(logs.join(), contains('errorCode='));
          expect(logs.join(), contains('stage=mailbox_frame'));
          expect(logs.join(), contains('state=add_auto_notice'));
        } else {
          await work;
          expect(
            (await base.store
                .readSnapshot())['addAuto']['notices']['evidence']['body'],
            v['evidence_result'],
          );
          expect(mailbox.readerBeforePublish, true);
        }
        expect(mailbox.reads, 1);
      },
    );
  }
  test(
    'late authenticated start makes the staged exact plan reusable',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final original = await f.runtime.gateway('gw-vector');
      final base = original.transport.protocol;
      final v = protocolMap(
        jsonDecode(
          File(
            'protocol/vectors/trusted-add-auto-v1-r7.json',
          ).readAsStringSync(),
        ),
      );
      final start = protocolMap(v['start']);
      final plan = <String, dynamic>{
        'plan_id': start['body']['plan_id'],
        'clientActionId': 'ac' * 16,
        'previous': start['body']['predecessor_hash'],
        'next_epoch': 2,
        'remove': <Object?>[],
        'added': v['device'],
        'proposals': <Object?>[],
        'candidate_hash': null,
      };
      await base.store.transaction((s) async {
        s['r7AcceptedIdentity'] = {
          'endpoint': base.endpoint,
          'sign_key': (await base.keys!.publicDevice())['sign_key'],
        };
        // Negotiation is bound to the current installed identity and head,
        // just like the authenticated protocol_result recorded in production.
        s['r7Negotiated'] = {
          ...protocolMap(s['r7AcceptedIdentity']),
          'list_hash': s['listHash'],
        };
        s['r7WaitingPlans'] = {plan['plan_id']: plan};
      });
      final mailbox = f.mailbox;
      final protocol = ProtocolClient(
        store: base.store,
        keys: base.keys,
        endpoint: base.endpoint,
        recipientKey: base.recipientKey,
        sign: base.sign,
        validatePayload: base.validatePayload,
        addAutoEnabled: true,
      );
      final actor = HermesE2eGateway(
        transport: HermesE2eTransport(protocol: protocol, mailbox: mailbox),
        mailbox: mailbox,
        requireCurrent: () {},
        apply: (message) async {
          final body = protocolMap(message['body']);
          expect(
            await saveAddAutoSurvivorPlan(base.store, body, enabled: true),
            true,
          );
          final proposal = await base.keys!.proposeRotation(
            body['plan_id'],
            2,
            body['previous'],
            retainAddCodeEvidence: true,
          );
          await base.store.transaction((s) async {
            s['r7Survivors'][body['plan_id']]['proposal'] = proposal;
          });
          return null;
        },
      );
      addTearDown(actor.close);
      final list = protocolMap((await base.store.readSnapshot())['list']);
      final device = await base.keys!.publicDevice();
      mailbox.frames.add({
        'type': 'add_auto_notice',
        'group_id': start['body']['group_id'],
        'envelope': await buildEnvelope(
          {
            'v': 1,
            'mode': 'e2e_v1',
            'binding': base.store.binding,
            'epoch': 1,
            'sender': list['body']['connector']['id'],
            'seq': 1,
            'id': 'ef' * 16,
            'time': 1,
            'notify_class': 'silent',
            'bucket': 4096,
            'nonce': 'ab' * 12,
            'recipients': [
              {'id': device['id'], 'key_id': device['key_id']},
            ],
          },
          {
            'kind': 'trusted_add_auto_v1',
            'revision': 7,
            'operation': 'plan_start',
            'body': start,
          },
          {
            'body': {
              ...protocolMap(list['body']),
              'devices': [device],
            },
          },
          f.mailbox.connector.sign,
        ),
      });
      mailbox.frames.add({
        'type': 'stored',
        'id': '12' * 16,
        'hash': '34' * 32,
        'expires': 1,
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await actor.membershipRevisionFrame();
      expect(
        await actor.request('membership_prepare', {
          'clientActionId': plan['clientActionId'],
          'expectedEpoch': 1,
          'remove': <Object?>[],
          'pair_id': start['body']['pair_id'],
        }),
        {...plan, 'add_auto_start': start},
      );
      expect(
        mailbox.requests.where((r) => r['operation'] == 'membership_prepare'),
        isEmpty,
      );
      expect(logs.join(), contains('state=prepared_plan_reused'));
      expect(mailbox.peakReaders, 1);
      mailbox.holdFetch = Completer<void>();
      mailbox.fetchEntered = Completer<void>();
      final held = mailbox.holdFetch!;
      final polling = actor.poll();
      await mailbox.fetchEntered!.future;
      try {
        // A verified memory reply has no socket work to serialize behind an
        // unrelated fetch/erase exchange.
        expect(
          await actor
              .request('membership_prepare', {
                'clientActionId': plan['clientActionId'],
                'expectedEpoch': 1,
                'remove': <Object?>[],
                'pair_id': start['body']['pair_id'],
              })
              .timeout(const Duration(milliseconds: 100)),
          {...plan, 'add_auto_start': start},
        );
      } finally {
        held.complete();
        await polling;
      }
    },
  );
}

final class _RequestWakeMailbox implements HermesMailboxSession {
  _RequestWakeMailbox(this.inner, this.binding, this.endpoint);
  final _NoticeBeforeEraseMailbox inner;
  final String binding, endpoint;
  bool started = false, notified = false;
  int? nextFetchMs;
  final elapsed = Stopwatch();
  Timer? timer;
  @override
  void send(Map<String, dynamic> frame) {
    if (frame['type'] == 'fetch' && !started) {
      started = true;
      inner.inner.emptyFetches = 1;
    } else if (frame['type'] == 'fetch' && elapsed.isRunning) {
      nextFetchMs ??= elapsed.elapsedMilliseconds;
    }
    inner.send(frame);
  }

  @override
  Future<Map<String, dynamic>> next() async {
    final frame = await inner.next();
    if (started &&
        !notified &&
        frame['type'] == 'batch' &&
        (frame['envelopes'] as List).isEmpty) {
      notified = true;
      elapsed.start();
      timer = Timer(const Duration(milliseconds: 20), () {
        inner.injected = true;
        inner.inner.frames.add(inner.notice);
        AddCodeDelivery.delivered(
          binding,
          inner.notice['pair_id'] as String,
          inner.notice['envelope']['header']['id'] as String,
          recipient: endpoint,
        );
      });
    }
    return frame;
  }

  @override
  Future<void> publish(List<int> wire) => inner.publish(wire);
  @override
  Future<void> close() async {
    timer?.cancel();
    await inner.close();
  }

  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) => inner.blob(method, file, index, sealed: sealed);
}

final class _StorageReceiptMailbox implements HermesMailboxSession {
  _StorageReceiptMailbox(this.inner, this.receipt);
  final RuntimeTestMailbox inner;
  final String receipt;
  final publications = <String>[];
  @override
  Future<void> publish(List<int> wire) async {
    final id = protocolMap(parseCanonical(wire))['header']['id'] as String;
    publications.add(id);
    if (receipt != 'lost') {
      inner.frames.add({
        'type': 'stored',
        'id': id,
        'hash': receipt == 'changed' ? '00' * 32 : hex(await sha256(wire)),
        'expires': DateTime.now().millisecondsSinceEpoch + 60000,
      });
    }
    await inner.publish(wire);
  }

  @override
  void send(Map<String, dynamic> frame) => inner.send(frame);
  @override
  Future<Map<String, dynamic>> next() => inner.next();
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

final class _CommitPushMailbox implements HermesMailboxSession {
  _CommitPushMailbox(this.notice);
  final Map<String, dynamic> notice;
  final delivery = Completer<Map<String, dynamic>>();
  int reads = 0;
  bool readerBeforePublish = false;
  @override
  Future<Map<String, dynamic>> next() {
    reads++;
    return delivery.future;
  }

  @override
  Future<void> publish(List<int> wire) async {
    readerBeforePublish = reads > 0;
    if (!delivery.isCompleted) delivery.complete(notice);
  }

  @override
  void send(Map<String, dynamic> frame) =>
      throw StateError('unexpected_round_trip');

  @override
  Future<void> close() async {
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

final class _HoldingEraseMailbox implements HermesMailboxSession {
  _HoldingEraseMailbox(this.inner);
  final RuntimeTestMailbox inner;
  bool cleanupLost = false;
  bool observedErase = false;
  int publications = 0;
  final entered = Completer<void>(), release = Completer<void>();
  @override
  void send(Map<String, dynamic> frame) {
    if (frame['type'] == 'erase' && !entered.isCompleted) entered.complete();
    inner.send(frame);
  }

  @override
  Future<Map<String, dynamic>> next() async {
    final frame = await inner.next();
    if (frame['type'] == 'erased' && !observedErase) {
      observedErase = true;
      await release.future;
      if (cleanupLost) throw const SocketException('copy_cleanup_unknown');
    }
    return frame;
  }

  @override
  Future<void> publish(List<int> wire) {
    publications++;
    return inner.publish(wire);
  }

  @override
  Future<void> close() async {
    if (!release.isCompleted) release.complete();
    await inner.close();
  }

  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) => inner.blob(method, file, index, sealed: sealed);
}

final class _NoticeBeforeEraseMailbox implements HermesMailboxSession {
  _NoticeBeforeEraseMailbox(this.inner, this.notice);
  final RuntimeTestMailbox inner;
  final Map<String, dynamic> notice;
  Map<String, dynamic>? held;
  bool injected = false, returnedErase = false;
  @override
  Future<Map<String, dynamic>> next() async {
    if (held != null) {
      final frame = held!;
      held = null;
      returnedErase = true;
      return frame;
    }
    final frame = await inner.next();
    if (frame['type'] == 'erased' && !injected) {
      injected = true;
      held = frame;
      return notice;
    }
    return frame;
  }

  @override
  void send(Map<String, dynamic> frame) => inner.send(frame);
  @override
  Future<void> publish(List<int> wire) => inner.publish(wire);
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
