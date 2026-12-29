// SPDX-License-Identifier: MIT
import '../../../support/e2e_controller_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_pairing_exchange.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final f = protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  final p = protocolMap(f['pairing']), t = protocolMap(p['transcript']);
  final device = {...protocolMap(t['device']), 'admin': false};
  t['device'] = device;
  final qr = {...t}
    ..remove('owner_key')
    ..remove('device')
    ..remove('device_nonce')
    ..remove('connector_nonce');
  qr['secret'] = p['secret'];
  late SecureProtocolStore store;
  late PairingSession session;
  late HermesE2ePairingExchange exchange;
  late PairingController controller;
  late E2eControllerFixture<PairingController, PairingState> controllerFixture;
  late _Mailbox first, next, member;
  late Map<String, dynamic> result;
  late Future<Signature> Function(List<int>) sign;
  late Future<Map<String, dynamic>> Function(String, Map<String, dynamic>)
  frame;
  late List<String> logs;
  late Future<void> Function() trustedAdd;
  late int clock;
  late Duration elapsed;
  var expiryFault = false;
  late Completer<void> reconnecting, release;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    clock = p['now'];
    elapsed = const Duration(hours: 2);
    expiryFault = false;
    store = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-vector',
      requireCurrent: () {},
    );
    final signing = await Ed25519().newKeyPairFromSeed(
      unhex(f['keys']['devices'][0]['sign_seed']),
    );
    final connector = await Ed25519().newKeyPairFromSeed(
      unhex(f['keys']['connector_sign_seed']),
    );
    final owner = await Ed25519().newKeyPairFromSeed(
      unhex(f['keys']['owner_seed']),
    );
    sign = (bytes) => Ed25519().sign(bytes, keyPair: signing);
    frame = (operation, body) async => {
      'type': 'pair',
      'pair_id': qr['pair_id'],
      'envelope': await buildEnvelope(
        {
          'v': 1,
          'mode': 'e2e_v1',
          'binding': 'gw-vector',
          'epoch': 1,
          'sender': t['connector_id'],
          'seq': 1,
          'id': hex(randomBytes(16)),
          'time': clock,
          'notify_class': 'silent',
          'bucket': 4096,
          'nonce': hex(randomBytes(12)),
          'recipients': [
            {'id': device['id'], 'key_id': device['key_id']},
          ],
        },
        {'kind': 'pair', 'operation': operation, 'body': body},
        {
          'body': {
            ...protocolMap(f['list']['body']),
            'devices': [device],
          },
        },
        (bytes) => Ed25519().sign(bytes, keyPair: connector),
      ),
    };
    final unsigned = {
      'body': {
        ...protocolMap(f['list']['body']),
        'devices': [device],
      },
      'signer': 'owner',
    };
    result = {
      ...unsigned,
      'signature': hex(
        (await Ed25519().sign([
          ...domain('device-list'),
          ...canonical(unsigned),
        ], keyPair: owner)).bytes,
      ),
    };
    trustedAdd = () async {
      Future<Map<String, dynamic>> signed(Map<String, dynamic> body) async {
        final unsigned = {'body': body, 'signer': 'owner'};
        return {
          ...unsigned,
          'signature': hex(
            (await Ed25519().sign([
              ...domain('device-list'),
              ...canonical(unsigned),
            ], keyPair: owner)).bytes,
          ),
        };
      }

      final prior = protocolMap(f['list']['body']['devices'][1]);
      final predecessor = await signed({
        ...protocolMap(f['list']['body']),
        'devices': [prior],
      });
      Map<String, dynamic> rotated(Map<String, dynamic> endpoint, String enc) =>
          {...endpoint, 'key_id': hex(randomBytes(16)), 'enc_key': enc};
      final connectorEnc = await X25519().newKeyPair();
      final survivorEnc = await X25519().newKeyPair();
      final devices = [
        device,
        rotated(prior, hex((await survivorEnc.extractPublicKey()).bytes)),
      ]..sort((a, b) => (a['id'] as String).compareTo(b['id'] as String));
      result = await signed({
        ...protocolMap(predecessor['body']),
        'epoch': 2,
        'previous': hex(await sha256(canonical(predecessor))),
        'connector': rotated(
          protocolMap(predecessor['body']['connector']),
          hex((await connectorEnc.extractPublicKey()).bytes),
        ),
        'devices': devices,
      });
      exchange.chain.add(predecessor);
      await store.transaction((state) async {
        state['pair']['trustedChain'] = [predecessor];
        state['pair']['trustedHead'] = {
          'epoch': 1,
          'hash': hex(await sha256(canonical(predecessor))),
        };
      });
      connectorEnc.destroy();
      survivorEnc.destroy();
    };
    first = _Mailbox();
    next = _Mailbox();
    member = _Mailbox();
    reconnecting = Completer<void>();
    release = Completer<void>();
    session = PairingSession(
      store: store,
      sign: sign,
      now: () => clock,
      elapsed: () => elapsed,
    );
    exchange = HermesE2ePairingExchange(
      mailbox: first,
      wire: PairingWire(
        qr: qr,
        device: device,
        owner: t['owner_key'],
        store: store,
        recipient: await HpkeRecipient.fromSeed(
          unhex(f['keys']['devices'][0]['enc_seed']),
        ),
        sign: sign,
      ),
      now: () => clock,
      elapsed: () => elapsed,
      retryDelay: Duration.zero,
      onExpiry: () {
        if (expiryFault) throw StateError('expiry_storage_unavailable');
        return session.expire();
      },
      reconnect: () async {
        reconnecting.complete();
        await release.future;
        return next;
      },
      memberConnection: () async {
        if (member.frames.isEmpty) {
          throw const SocketException('not admitted yet');
        }
        return member;
      },
    );
    // Use the fixed, verified vector nonce so the real challenge path is exercised.
    await session.begin(
      canonical(qr),
      device,
      t['owner_key'],
      deviceNonce: t['device_nonce'],
    );
    final proof = await pairing(t, unhex(p['secret']), clock);
    await session.challenge({
      'transcript': t,
      'connector_proof': proof['connector_proof'],
      'connector_signature': hex(
        (await Ed25519().sign([
          ...domain('pair-transcript'),
          ...canonical(t),
        ], keyPair: connector)).bytes,
      ),
    });
    controllerFixture = E2eControllerFixture<PairingController, PairingState>(
      () => PairingController(
        (ref) => _ConfirmActions(
          session,
          exchange,
          PairingComparison(
            sas: p['sas'],
            fingerprint: '00' * 32,
            expires: DateTime.fromMillisecondsSinceEpoch(qr['expires']),
          ),
        ),
        now: () => DateTime.fromMillisecondsSinceEpoch(clock),
        elapsed: () => elapsed,
      ),
    );
    controller = controllerFixture.notifier;
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    await controller.start('prepared fixture', null);
  });
  tearDown(() async {
    controllerFixture.container.dispose();
    await exchange.close();
    AppLogger.instance.clearSessionSink();
  });
  test(
    '15-second interruption stays pending and completes after reconnect',
    () async {
      first.failure = TimeoutException('15-second read deadline');
      final waiting = controller.confirm();
      await Future.any([reconnecting.future, waiting]);
      expect(controller.stage, PairingStage.waiting);
      expect((await store.readSnapshot())['pair']['state'], 'authorizing');
      clock += 15000;
      elapsed += const Duration(seconds: 15);
      // Reconnecting pair routes replay old pending traffic before the result.
      next.frames.add(await frame('challenge', {'transcript': t}));
      next.frames.add(await frame('result', result));
      release.complete();
      await waiting;
      expect(controller.stage, PairingStage.paired);
      expect((await store.readSnapshot())['pairs'][0]['state'], 'paired');
      expect(logs.join(), contains('event=api.hermes_pair_wait.degraded'));
      expect(logs.join(), contains('errorCode=e2e_wait_reconnect'));
      expect(logs.join(), contains('state=reconciliation_pending_ignored'));
      // Replayed pending data after verified success cannot replace the receipt.
      next.frames.add(await frame('challenge', {'transcript': t}));
      expect(
        await exchange.confirm({}, (_) async => fail('No new signing')),
        result,
      );
      expect((await store.readSnapshot())['pairs'][0]['receipt'], result);
    },
  );
  for (final jump in [-3600000, 3600000]) {
    test('signed packet timestamps retain wall time after jump $jump', () async {
      await exchange.proof({'initial': true});
      clock += jump;
      if (jump > 0) {
        await expectLater(
          exchange.proof({'initial': false}),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'reason',
              'pair_expired',
            ),
          ),
        );
      } else {
        // A new operation proves we did not substitute elapsed time in sealing.
        first.frames.add(await frame('challenge', {}));
        await exchange.challenge({});
        expect(first.sent.last['envelope']['header']['time'], clock);
      }
    });

    test('wall jump $jump during a live exchange keeps its window', () async {
      final reading = Completer<void>();
      final reply = Completer<Map<String, dynamic>>();
      first.read = () {
        first.read = null;
        reading.complete();
        return reply.future;
      };
      final waiting = controller.confirm();
      await reading.future;
      clock += jump;
      elapsed += const Duration(seconds: 1);
      first.frames.add(await frame('result', result));
      // An ignored pending reply forces another live deadline check.
      reply.complete(await frame('challenge', {'transcript': t}));
      await waiting;
      expect(controller.stage, PairingStage.paired);
      expect(first.sent.single['envelope']['header']['time'], p['now']);
      expect(logs.join(), contains('state=reconciliation_pending_ignored'));
    });

    test('wall jump $jump preserves the original reconnect window', () async {
      first.failure = TimeoutException('read deadline');
      final waiting = controller.confirm();
      await reconnecting.future;
      clock += jump;
      elapsed += const Duration(seconds: 15);
      next.frames.add(await frame('result', result));
      release.complete();
      await waiting;
      expect(controller.stage, PairingStage.paired);
      expect(next.sent.single, first.sent.single);
      expect(logs.join(), contains('errorCode=e2e_wait_reconnect'));
    });

    test('elapsed expiry after wall jump $jump forbids replay', () async {
      first.failure = TimeoutException('read deadline');
      final waiting = controller.confirm();
      await reconnecting.future;
      clock += jump;
      elapsed += Duration(milliseconds: qr['expires'] - p['now']);
      next.frames.add(await frame('result', result));
      release.complete();
      await waiting;
      expect(controller.stage, PairingStage.unknown);
      expect(next.sent, isEmpty);
      final state = await store.readSnapshot();
      expect(state['pair'], isNull);
      expect(state['pairs'][0]['state'], 'unknown');
      expect(jsonEncode(state), isNot(contains(p['secret'])));
      expect(logs.join(), contains('state=reconciliation_unknown'));
      expect(logs.join(), contains('errorCode=e2e_pair_unknown'));
    });
  }
  test('confirmation retains the first packet elapsed anchor', () async {
    await exchange.proof({});
    first.sent.clear();
    elapsed += Duration(milliseconds: qr['expires'] - p['now'] - 1);
    clock -= 3600000;
    first.failure = TimeoutException('read deadline');
    final waiting = controller.confirm();
    await reconnecting.future;
    expect(first.sent.single['envelope']['header']['time'], clock);
    elapsed += const Duration(milliseconds: 1);
    next.frames.add(await frame('result', result));
    release.complete();
    await waiting;
    expect(controller.stage, PairingStage.unknown);
    expect(next.sent, isEmpty);
    expect(logs.join(), contains('errorCode=e2e_pair_unknown'));
  });
  test('expiry during retry delay prevents the next reconnect dial', () async {
    first.failure = TimeoutException('read deadline');
    // Let a buggy reconnect finish so the regression fails without hanging.
    release.complete();
    var delays = 0;
    await runZoned(
      controller.confirm,
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          if (duration != exchange.retryDelay) {
            return parent.createTimer(zone, duration, callback);
          }
          return parent.createTimer(zone, duration, () {
            delays++;
            elapsed += Duration(milliseconds: qr['expires'] - p['now']);
            callback();
          });
        },
      ),
    );
    expect(delays, 1);
    expect(reconnecting.isCompleted, isFalse);
    expect(next.sent, isEmpty);
    expect(controller.stage, PairingStage.unknown);
    final state = await store.readSnapshot();
    expect(state['pair'], isNull);
    expect(state['pairs'][0]['state'], 'unknown');
    expect(jsonEncode(state), isNot(contains(p['secret'])));
    expect(logs.join(), contains('event=api.hermes_pair_wait.degraded'));
    expect(logs.join(), contains('state=reconciliation_unknown'));
    expect(logs.join(), contains('errorCode=e2e_pair_unknown'));
    expect(
      logs,
      contains(
        allOf(
          contains('event=api.hermes_pairing.timed_out'),
          contains('errorCode=e2e_pair_unknown'),
          contains('errorRuntimeType='),
        ),
      ),
    );
  });
  test('expiry storage errors remain visible during a pending wait', () async {
    first.failure = TimeoutException('read deadline');
    clock = qr['expires'] - 1;
    elapsed += Duration(milliseconds: clock - (p['now'] as int));
    expiryFault = true;
    final waiting = controller.confirm();
    await Future.any([reconnecting.future, waiting]);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(
      logs.any(
        (line) =>
            line.contains('event=api.hermes_pair_reconciliation.degraded') &&
            line.contains('errorRuntimeType=StateError') &&
            line.contains('errorCode=e2e_pair_unknown'),
      ),
      isTrue,
    );
    expiryFault = false;
    next.frames.add(await frame('result', result));
    release.complete();
    await waiting;
    expect(controller.stage, PairingStage.paired);
  });
  test(
    'expiry without a receipt remains unknown and erases the bearer',
    () async {
      first.failure = TimeoutException('read deadline');
      clock = qr['expires'] - 1;
      elapsed += Duration(milliseconds: clock - (p['now'] as int));
      final waiting = controller.confirm();
      await Future.any([reconnecting.future, waiting]);
      clock = qr['expires'];
      elapsed += const Duration(milliseconds: 1);
      release.complete();
      await waiting;
      expect(controller.stage, PairingStage.unknown);
      final state = await store.readSnapshot();
      expect(state['pair'], isNull);
      expect(state['pairs'][0]['state'], 'unknown');
      expect(state['pairs'][0]['reconciliation']['transcript'], t);
      expect(jsonEncode(state), isNot(contains(p['secret'])));
      expect(logs.join(), contains('state=reconciliation_unknown'));
      expect(logs.join(), contains('errorCode=e2e_pair_unknown'));
      expect(logs.join(), contains('errorRuntimeType=SocketException'));
    },
  );
  test(
    'expiry after uncertain commit recovers through device-key lists',
    () async {
      await trustedAdd();
      first.failure = TimeoutException('read deadline');
      clock = qr['expires'] - 1;
      elapsed += Duration(milliseconds: clock - (p['now'] as int));
      final waiting = controller.confirm();
      await Future.any([reconnecting.future, waiting]);
      clock = qr['expires'];
      elapsed += const Duration(milliseconds: 1);
      member.frames.add({
        'type': 'list_batch',
        'lists': [result],
        'more': false,
      });
      release.complete();
      await waiting;
      expect(controller.stage, PairingStage.paired);
      final state = await store.readSnapshot();
      expect(state['pair'], isNull);
      expect(state['pairs'][0]['state'], 'paired');
      expect(jsonEncode(state), isNot(contains(p['secret'])));
      expect(logs.join(), contains('state=reconciliation_committed'));
      expect(member.sent.single['type'], 'lists');
      expect(member.sent.single['after_epoch'], 1);
      expect(result['body']['connector']['enc_key'], isNot(t['connector_enc']));
      expect(result['body']['devices'], contains(equals(device)));
      expect(device['admin'], isFalse);
    },
  );
}

final class _ConfirmActions implements PairingActions {
  _ConfirmActions(this.session, this.exchange, this.comparison);
  final PairingSession session;
  final HermesE2ePairingExchange exchange;
  final PairingComparison comparison;
  @override
  Future<void> confirm() async {
    final result = await exchange.confirm(
      await session.confirm(),
      (_) async => fail('No genesis candidate expected'),
    );
    await session.acceptResult(result, chain: exchange.chain);
  }

  @override
  Future<void> cancel() async {
    await session.cancel();
    await exchange.close();
  }

  @override
  Future<PairingComparison> start(String qrText, String? binding) async =>
      comparison;
}

final class _Mailbox implements HermesMailboxSession {
  final frames = <Map<String, dynamic>>[], sent = <Map<String, dynamic>>[];
  Object? failure;
  Future<Map<String, dynamic>> Function()? read;
  @override
  Future<Map<String, dynamic>> next() async {
    if (read case final next?) return next();
    if (failure case final error?) {
      failure = null;
      throw error;
    }
    if (frames.isEmpty) throw const SocketException('disconnected');
    return frames.removeAt(0);
  }

  @override
  void send(Map<String, dynamic> frame) => sent.add(frame);
  @override
  Future<void> close() async {}
  @override
  Future<void> publish(List<int> envelope) async => throw UnimplementedError();
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async => throw UnimplementedError();
}
