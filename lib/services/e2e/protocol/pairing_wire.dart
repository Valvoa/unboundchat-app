// SPDX-License-Identifier: MIT
import 'package:cryptography/cryptography.dart';

import 'protocol.dart';

/// Sealed bootstrap traffic. It has no application-stream authority.
final class PairingWire {
  PairingWire({
    required Map<String, dynamic> qr,
    required Map<String, dynamic> device,
    required String owner,
    required this.store,
    required this.recipient,
    required this.sign,
  }) : _pairId = qr['pair_id'] as String,
       _list = {
         'body': {
           'v': 1,
           'binding': qr['binding'],
           'epoch': 1,
           'previous': '00' * 32,
           'owner_key': owner,
           'connector': {
             'id': qr['connector_id'],
             'key_id': qr['connector_key_id'],
             'sign_key': qr['connector_sign'],
             'enc_key': qr['connector_enc'],
             'admin': false,
           },
           'devices': [device],
         },
       };
  final SecureProtocolStore store;
  final String _pairId;
  final Map<String, dynamic> _list;
  final HpkeRecipient recipient;
  final Future<Signature> Function(List<int>) sign;

  /// Persists exact retries before release. New packets get collision-checked IDs.
  Future<List<int>> seal(
    String operation,
    Map<String, dynamic> body,
    int now,
  ) => store.transaction((state) async {
    final pair = protocolMap(state['pair']);
    if (pair['id'] != _pairId || now >= pair['qr']['expires']) {
      protocolFail('pair_expired');
    }
    final sent = protocolMap(pair['sent'] ?? <String, dynamic>{});
    final fingerprint = hex(
      await sha256(canonical({'operation': operation, 'body': body})),
    );
    final receiptKey = operation == 'chain_request'
        ? 'chain${body['after_epoch']}'
        : operation;
    if (sent[receiptKey] != null) {
      if (sent[receiptKey]['fingerprint'] != fingerprint) {
        protocolFail('idempotency_conflict');
      }
      return unhex(sent[receiptKey]['wire']);
    }
    var id = hex(randomBytes(16));
    while (sent.values.any((v) => v['id'] == id)) {
      id = hex(randomBytes(16));
    }
    if (![
      'hello',
      'proof',
      'confirm',
      'commit',
      'chain_request',
    ].contains(operation)) {
      protocolFail('unsupported_operation');
    }
    final payload = {
      'kind': operation == 'chain_request' ? 'trusted_add_v1' : 'pair',
      'operation': operation,
      'body': body,
    };
    var bucket = 1024;
    while (bucket < canonical(payload).length + 4 && bucket < 65536) {
      bucket *= 2;
    }
    final connector = _list['body']['connector'],
        device = _list['body']['devices'][0];
    final header = <String, dynamic>{
      'v': 1,
      'mode': 'e2e_v1',
      'binding': _list['body']['binding'],
      'epoch': 1,
      'sender': device['id'],
      'seq': 1,
      'id': id,
      'time': now,
      'notify_class': 'silent',
      'bucket': bucket,
      'nonce': hex(randomBytes(12)),
      'recipients': [
        {'id': connector['id'], 'key_id': connector['key_id']},
      ],
    };
    final envelope = await buildEnvelope(header, payload, _list, sign);
    final frame = canonical({
      'type': 'pair',
      'pair_id': _pairId,
      'envelope': envelope,
    });
    if (frame.length > 150000) protocolFail('limit_exceeded');
    sent[receiptKey] = {
      'id': id,
      'fingerprint': fingerprint,
      'wire': hex(frame),
    };
    pair['sent'] = sent;
    return frame;
  });

  Future<Map<String, dynamic>> open(List<int> wire) async {
    final frame = protocolMap(parseCanonical(wire, maxBytes: 150000));
    exact(frame, ['type', 'pair_id', 'envelope']);
    if (frame['type'] != 'pair' || frame['pair_id'] != _pairId) {
      protocolFail('invalid_shape');
    }
    final e = protocolMap(frame['envelope']), h = protocolMap(e['header']);
    if (h['seq'] != 1 ||
        h['epoch'] != 1 ||
        h['sender'] != _list['body']['connector']['id'] ||
        h['notify_class'] != 'silent' ||
        h['bucket'] is! int ||
        h['bucket'] > 65536) {
      protocolFail('invalid_shape');
    }
    final payload = protocolMap(
      await openEnvelope(
        e,
        _list['body']['devices'][0]['id'],
        recipient,
        _list,
      ),
    );
    exact(payload, ['kind', 'operation', 'body']);
    if ((payload['operation'] == 'chain_result'
            ? payload['kind'] != 'trusted_add_v1'
            : payload['kind'] != 'pair') ||
        ![
          'challenge',
          'candidate',
          'result',
          'chain_result',
        ].contains(payload['operation'])) {
      protocolFail('unsupported_operation');
    }
    final limit = payload['operation'] == 'challenge'
        ? 8192
        : payload['operation'] == 'candidate'
        ? 40960
        : payload['operation'] == 'chain_result'
        ? 49152
        : 32768;
    if (canonical(payload['body']).length > limit) {
      protocolFail('limit_exceeded');
    }
    return payload;
  }
}
