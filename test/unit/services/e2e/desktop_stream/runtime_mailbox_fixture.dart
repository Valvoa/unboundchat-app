// SPDX-License-Identifier: MIT
import 'package:cryptography/cryptography.dart';
import 'package:unboundchat/services/e2e/desktop_stream/desktop_protocol.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';

/// An empty help catalog from the pinned connector, over real signed HPKE RPC.
class DesktopRuntimeMailbox implements HermesMailboxSession {
  DesktopRuntimeMailbox(this.fixture);
  final Map<String, dynamic> fixture;
  Future<Map<String, dynamic>>? _frame;
  Future<String>? _reply;
  int _sequence = 0;

  Future<String> _answer(String packet) async {
    final p = protocolMap(parseCanonical(protocolText(packet)));
    final h = protocolMap(p['header']);
    final key = await HpkeRecipient.fromSeed(
      unhex(fixture['keys']['connector_enc_seed']),
    );
    final plain = await hpkeOpen(
      key,
      unhex(p['enc']),
      desktopDomain('rpc'),
      canonical(h),
      unhex(p['ciphertext']),
    );
    final rpc = protocolMap(parseCanonical(plain));
    final header = {...h, 'sender': h['recipient'], 'recipient': h['sender']};
    final body = canonical({
      'channel': rpc['channel'],
      'sequence': ++_sequence,
      'id': rpc['id'],
      'operation': 'result',
      'body': {'ok': true, 'result': <Object?>[]},
    });
    final sealed = await hpkeSeal(
      unhex(fixture['list']['body']['devices'][0]['enc_key']),
      desktopDomain('rpc'),
      canonical(header),
      body,
    );
    final unsigned = {
      'header': header,
      'enc': hex(sealed.enc),
      'ciphertext': hex(sealed.ct),
    };
    final signing = await Ed25519().newKeyPairFromSeed(
      unhex(fixture['keys']['connector_sign_seed']),
    );
    final signature = await Ed25519().sign([
      ...desktopDomain('rpc-sign'),
      ...canonical(unsigned),
    ], keyPair: signing);
    return canonicalString({...unsigned, 'signature': hex(signature.bytes)});
  }

  @override
  void send(Map<String, dynamic> frame) {
    if (frame['type'] == 'live_send') {
      _reply = _answer(frame['packet'] as String);
      _frame = Future.value({'type': 'live_sent'});
    } else if (frame['type'] == 'live_open') {
      _frame = Future.value({
        'type': 'live_ready',
        'extension': 'desktop_stream_v1',
      });
    } else if (frame['type'] == 'live_pull') {
      final reply = _reply;
      _reply = null;
      _frame = (() async => {'type': 'live_packet', 'packet': await reply})();
    } else {
      throw StateError('unexpected_live_operation');
    }
  }

  @override
  Future<Map<String, dynamic>> next() => _frame!;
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
