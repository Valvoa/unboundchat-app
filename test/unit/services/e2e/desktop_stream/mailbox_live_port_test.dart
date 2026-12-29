// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/desktop_stream/mailbox_desktop_live_port.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'fixtures.dart' as fixture;
import 'package:unboundchat/services/e2e/desktop_stream/desktop_protocol.dart';

class _Mailbox implements HermesMailboxSession {
  final frames = <Map<String, dynamic>>[];
  int pulls = 0, sends = 0, sequence = 0;
  bool holdReplies = false;
  final packets = <Future<String>>[];

  Future<String> answer(String packet) async {
    final sealed = protocolMap(parseCanonical(protocolText(packet)));
    final header = protocolMap(sealed['header']);
    final connector = await HpkeRecipient.fromSeed(List<int>.filled(32, 7));
    final plain = await hpkeOpen(
      connector,
      unhex(sealed['enc']),
      desktopDomain('rpc'),
      canonical(header),
      unhex(sealed['ciphertext']),
    );
    final rpc = protocolMap(parseCanonical(plain));
    final replyHeader = {
      ...header,
      'sender': header['recipient'],
      'recipient': header['sender'],
    };
    final reply = await hpkeSeal(
      unhex(fixture.vector['context']['phone']['enc_key']),
      desktopDomain('rpc'),
      canonical(replyHeader),
      canonical({
        'channel': rpc['channel'],
        'sequence': ++sequence,
        'id': rpc['id'],
        'operation': 'result',
        'body': {'ok': true, 'result': true},
      }),
    );
    final unsigned = {
      'header': replyHeader,
      'enc': hex(reply.enc),
      'ciphertext': hex(reply.ct),
    };
    return canonicalString({
      ...unsigned,
      'signature': hex(
        await fixture.signSeed('connector_sign', [
          ...desktopDomain('rpc-sign'),
          ...canonical(unsigned),
        ]),
      ),
    });
  }

  bool closed = false, malformed = false, refuse = false;
  @override
  void send(Map<String, dynamic> frame) {
    if (frame['type'] == 'live_send') {
      sends++;
      packets.add(answer(frame['packet'] as String));
    }
    Object? pulled;
    if (frame['type'] == 'live_pull') {
      pulls++;
      if (!holdReplies && packets.isNotEmpty) {
        pulled = packets.removeAt(0);
      }
    }
    frames.add(
      frame['type'] == 'live_open'
          ? (refuse
                ? {'type': 'error'}
                : {'type': 'live_ready', 'extension': 'desktop_stream_v1'})
          : frame['type'] == 'live_pull'
          ? {'type': 'live_packet', 'packet': malformed ? '{}' : pulled}
          : {'type': 'live_sent'},
    );
  }

  @override
  Future<Map<String, dynamic>> next() async {
    final frame = frames.removeAt(0);
    if (frame['packet'] case final Future<String> pending) {
      frame['packet'] = await pending;
    }
    return frame;
  }

  @override
  Future<void> close() async {
    closed = true;
  }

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

void main() {
  test(
    'remote timeouts stay unknown and untrusted error text is discarded',
    () {
      expect(
        desktopRpcFailure('stock_timeout_unknown').error,
        isA<TimeoutException>(),
      );
      expect(desktopRpcFailure('stream_expired').code, 'stream_expired');
      final opaque = desktopRpcFailure('private_server_error');
      expect(opaque.code, 'desktop_operation_rejected');
      expect(opaque.error.toString(), isNot(contains('private_server_error')));
    },
  );

  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> logs;
  late SecureProtocolStore store;
  late BindingKeys keys;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    store = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: fixture.context.binding,
      requireCurrent: () {},
    );
    keys = BindingKeys(
      SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: store.binding,
        record: ProtocolRecord.authority,
        requireCurrent: () {},
      ),
    );
    await keys.store.transaction((s) async {
      s['signing'] = base64Encode(unhex(fixture.vector['seeds']['phone_sign']));
    });
    await store.transaction((s) async {
      s['listHash'] = fixture.context.listHash;
    });
  });
  tearDown(AppLogger.instance.clearSessionSink);
  Future<MailboxDesktopLivePort> port(_Mailbox mailbox) async =>
      MailboxDesktopLivePort(
        mailbox: mailbox,
        store: store,
        keys: keys,
        phone: await fixture.recipient(),
        pinned: {
          'body': {
            'epoch': fixture.context.membershipEpoch,
            'connector': {
              ...protocolMap(fixture.vector['context']['connector']),
              'enc_key': hex(
                (await HpkeRecipient.fromSeed(
                  List<int>.filled(32, 7),
                )).publicKey,
              ),
            },
          },
          'hash': fixture.context.listHash,
          'phone': fixture.vector['context']['phone'],
        },
        requireCurrent: () {},
        authenticate: () async => false,
      );

  test(
    'reserves a saved floor before any request and rejects changed pins',
    () async {
      final p = await port(_Mailbox());
      expect(await p.reserveGeneration(store.binding), 1);
      expect(await p.reserveGeneration(store.binding), 2);
      final reopened = await port(_Mailbox());
      expect(await reopened.reserveGeneration(store.binding), 3);
      await store.transaction((s) async {
        s['listHash'] = '00' * 32;
      });
      await expectLater(
        p.reserveGeneration(store.binding),
        throwsFormatException,
      );
      p.stopLive();
      reopened.stopLive();
      expect(logs.join(), contains('operation=live_stop'));
    },
  );
  test(
    'idle live connection suspends pulls and close cancels the wait',
    () async {
      final mailbox = _Mailbox();
      final p = await port(mailbox);
      await p.start();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      final idlePulls = mailbox.pulls;
      await p.close();
      expect(idlePulls, lessThanOrEqualTo(1));
      expect(logs.join(), contains('state=live_idle'));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(mailbox.pulls, idlePulls);
      expect(mailbox.closed, isTrue);
    },
  );
  test('RPC wakes the idle reader and empty pending pulls back off', () async {
    final mailbox = _Mailbox()..holdReplies = true;
    final p = await port(mailbox);
    addTearDown(p.close);
    await p.start();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final result = p.release('11' * 16);
    // Give the real signed RPC time to send, then measure only its empty wait.
    while (mailbox.sends == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    final before = mailbox.pulls;
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(mailbox.pulls - before, lessThanOrEqualTo(7));
    expect(logs.join(), contains('state=live_reply_wait'));
    expect(logs.join(), contains('intervalMs=250'));
    mailbox.holdReplies = false;
    final wakeWatch = Stopwatch()..start();
    final overlapping = p.release('44' * 16);
    expect(await overlapping, isTrue);
    expect(await result, isTrue);
    expect(wakeWatch.elapsed, lessThan(const Duration(milliseconds: 200)));
    final settled = mailbox.pulls;
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(mailbox.pulls, settled);
    expect(await p.release('22' * 16), isTrue);
    expect(mailbox.sends, 3);
  });

  test('close cancels an RPC and its backoff timer', () async {
    final mailbox = _Mailbox()..holdReplies = true;
    final p = await port(mailbox);
    await p.start();
    final result = expectLater(p.release('33' * 16), throwsStateError);
    while (mailbox.sends == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await p.close();
    await result;
    final stopped = mailbox.pulls;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(mailbox.pulls, stopped);
    expect(logs.join(), contains('operation=live_reply'));
    expect(logs.join(), contains('errorCode=desktop_operation_failed'));
  });
  test('negotiation failure logs and retires the socket', () async {
    final mailbox = _Mailbox()..refuse = true;
    final p = await port(mailbox);
    await expectLater(p.start(), throwsStateError);
    await p.close();
    expect(mailbox.closed, isTrue);
    expect(logs.join(), contains('agent.desktop_operation.failed'));
    expect(logs.join(), contains('errorCode=desktop_operation_failed'));
    expect(logs.join(), contains('errorType=StateError'));
  });
  test('malformed sealed reply logs and stops the whole live lane', () async {
    final mailbox = _Mailbox()..malformed = true;
    final p = await port(mailbox);
    await p.start();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await p.close();
    expect(mailbox.closed, isTrue);
    expect(logs.join(), contains('operation=live_receive'));
    expect(logs.join(), contains('errorCode=desktop_operation_failed'));
    expect(logs.join(), contains('errorType=FormatException'));
  });
}
