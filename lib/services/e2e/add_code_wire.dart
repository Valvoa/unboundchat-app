// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'add_code_diagnostics.dart';
import 'protocol/protocol.dart';
import 'protocol/trusted_add_code.dart';

/// Revision-6 bootstrap envelopes retain the frozen envelope cryptography,
/// with a distinct exact payload schema. Nothing here advances App streams.
final class AddCodeWire {
  AddCodeWire({
    required this.store,
    required this.keys,
    required this.offer,
    required this.device,
  });
  final SecureProtocolStore store;
  final BindingKeys keys;
  final Map<String, dynamic> offer, device;

  Map<String, dynamic> get qr =>
      protocolMap(offer['body']['invitation']['body']['qr']);

  Map<String, dynamic> get bootstrap => {
    'body': {
      'v': 1,
      'binding': qr['binding'],
      'epoch': 1,
      'previous': '00' * 32,
      'owner_key': offer['body']['invitation']['body']['owner_key'],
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

  /// Exact bytes are durable before transmission, with the unchanged Pair
  /// budget. A retry never reseals a new packet or resets the original expiry.
  Future<Map<String, dynamic>> seal(
    String operation,
    Map<String, dynamic> body,
    int now,
  ) => store.transaction((s) async {
    if (![
      'chain_request',
      'hello',
      'proof',
      'ready',
      'comparison',
      'abort',
    ].contains(operation)) {
      protocolFail('unsupported_operation');
    }
    if (operation != 'abort' && s['addCode']?['fence'] != null) {
      protocolFail('pair_used');
    }
    checkProtocolTime(qr['issued'], qr['expires'], now);
    final packets = protocolMap(s['addCodePackets'] ?? <String, dynamic>{});
    final slot = operation == 'chain_request'
        ? 'chain_${body['after_epoch']}'
        : operation;
    final hash = await TrustedAddCode.hash(body);
    final old = packets[slot];
    if (old != null) {
      if (old['hash'] != hash) protocolFail('idempotency_conflict');
      return protocolMap(old['frame']);
    }
    final payload = {
      'kind': 'trusted_add_code_v1',
      'revision': 6,
      'operation': operation,
      'body': body,
    };
    var bucket = 1024;
    while (bucket < canonical(payload).length + 4 && bucket < 65536) {
      bucket *= 2;
    }
    final envelope = await buildEnvelope(
      {
        'v': 1,
        'mode': 'e2e_v1',
        'binding': qr['binding'],
        'epoch': 1,
        'sender': device['id'],
        'seq': 1,
        'id': hex(randomBytes(16)),
        'time': now,
        'notify_class': 'silent',
        'bucket': bucket,
        'nonce': hex(randomBytes(12)),
        'recipients': [
          {'id': qr['connector_id'], 'key_id': qr['connector_key_id']},
        ],
      },
      payload,
      bootstrap,
      keys.sign,
    );
    final frame = <String, dynamic>{
      'type': 'pair',
      'pair_id': qr['pair_id'],
      'envelope': envelope,
    };
    if (packets.length >= 16 ||
        canonical(frame).length > 150000 ||
        packets.values.fold<int>(
                  0,
                  (n, p) => n + canonical(p['frame']).length,
                ) +
                canonical(frame).length >
            1048576) {
      protocolFail('limit_exceeded');
    }
    packets[slot] = {'hash': hash, 'frame': frame};
    s['addCodePackets'] = packets;
    return frame;
  });

  Future<Map<String, dynamic>> open(Map<String, dynamic> frame) async {
    exact(frame, ['type', 'pair_id', 'envelope']);
    if (frame['type'] != 'pair' || frame['pair_id'] != qr['pair_id']) {
      protocolFail('scope_mismatch');
    }
    final e = protocolMap(frame['envelope']), h = protocolMap(e['header']);
    if (h['epoch'] != 1 ||
        h['seq'] != 1 ||
        h['sender'] != qr['connector_id'] ||
        h['notify_class'] != 'silent' ||
        h['bucket'] is! int ||
        h['bucket'] > 65536) {
      protocolFail('invalid_shape');
    }
    final payload = protocolMap(
      await openEnvelope(e, device['id'], await keys.recipient(), bootstrap),
    );
    exact(payload, ['kind', 'revision', 'operation', 'body']);
    if (payload['kind'] != 'trusted_add_code_v1' || payload['revision'] != 6) {
      protocolFail('upgrade_required');
    }
    return payload;
  }
}

/// The independent read channel authenticates the entire originating frame,
/// including its wrapper and signature. It grants no local consent, installation
/// or cleanup authority; those checks belong to the saved operation.
abstract final class AddCodeStatusWire {
  /// Use these exact bytes for retries of an outstanding read. A fresh request ID
  /// requests a new observation, rather than refreshing a cached pending result.
  static Future<Map<String, List<int>>> context(
    Map<String, dynamic> request,
  ) async {
    exact(request, ['type', 'request']);
    if (request['type'] != 'add_code_join_status') {
      protocolFail('invalid_shape');
    }
    final signed = protocolMap(request['request']);
    exact(signed, ['body', 'signature']);
    TrustedAddCode.checkBody('join-status', protocolMap(signed['body']));
    requireHex(signed['signature'], 64);
    if (canonical(request).length > 1024) protocolFail('limit_exceeded');
    return {
      'info': [
        ...TrustedAddCode.domainBytes('status-response'),
        ...await sha256(canonical(request)),
      ],
      'aad': canonical(request),
    };
  }

  /// A pending reply is queue state only. Even an authenticated committed status
  /// is only evidence for the consent/receipt verifier, never a pairing result.
  /// This boundary logs sanitized failures, including crypto-library exceptions.
  static Future<Map<String, dynamic>?> open(
    Map<String, dynamic> request,
    Map<String, dynamic> response, {
    required HpkeRecipient recipient,
    required String connectorSign,
  }) async {
    final operationId = nextAddCodeOperationId();
    final watch = Stopwatch()..start();
    addCodeEvent(
      AddCodeOperation.reconcile,
      'started',
      operationId: operationId,
    );
    try {
      final ctx = await context(request);
      final expected = protocolMap(request['request']['body']);
      if (response['request_id'] != expected['request_id']) {
        protocolFail('scope_mismatch');
      }
      if (response['type'] == 'add_code_read_pending') {
        exact(response, ['type', 'request_id']);
        addCodeEvent(
          AddCodeOperation.reconcile,
          'pending',
          elapsed: watch.elapsed,
          operationId: operationId,
        );
        return null;
      }
      exact(response, ['type', 'request_id', 'enc', 'ciphertext']);
      if (response['type'] != 'add_code_status_result') {
        protocolFail('invalid_shape');
      }
      requireHex(response['enc'], 32);
      requireHex(response['ciphertext'], 65552);
      final plaintext = await hpkeOpen(
        recipient,
        unhex(response['enc']),
        ctx['info']!,
        ctx['aad']!,
        unhex(response['ciphertext']),
      );
      final signed = unpadAddCode(plaintext, 65536);
      exact(signed, ['body', 'signature']);
      final body = protocolMap(signed['body']);
      exact(body, [
        'request_id',
        'offer_hash',
        'transcript_hash',
        'state',
        'missing_survivors',
        'approval',
        'plan_binding',
        'list',
        'receipt',
        'terminal',
      ]);
      requireHex(connectorSign, 32);
      requireHex(signed['signature'], 64);
      if (!await verifySignature(connectorSign, [
        ...TrustedAddCode.domainBytes('status-result'),
        ...canonical(body),
      ], signed['signature'])) {
        protocolFail('invalid_signature');
      }
      if (body['request_id'] != expected['request_id'] ||
          body['offer_hash'] != expected['offer_hash'] ||
          expected['transcript_hash'] != null &&
              body['transcript_hash'] != expected['transcript_hash']) {
        protocolFail('scope_mismatch');
      }
      if (body['transcript_hash'] != null) {
        requireHex(body['transcript_hash'], 32);
      }
      requireInteger(body['missing_survivors']);
      if (body['missing_survivors'] > 33 ||
          !const {
            'offered',
            'joining',
            'comparing',
            'joiner_confirmed',
            'approved',
            'staging',
            'committed',
            'cancelled',
            'expired',
            'stale',
            'failed',
          }.contains(body['state'])) {
        protocolFail('invalid_shape');
      }
      for (final key in [
        'approval',
        'plan_binding',
        'list',
        'receipt',
        'terminal',
      ]) {
        if (body[key] != null) protocolMap(body[key]);
      }
      addCodeEvent(
        AddCodeOperation.reconcile,
        'ok',
        elapsed: watch.elapsed,
        operationId: operationId,
      );
      return body;
    } on Object catch (error) {
      addCodeEvent(
        AddCodeOperation.reconcile,
        'unavailable',
        error: error,
        elapsed: watch.elapsed,
        operationId: operationId,
      );
      rethrow;
    }
  }
}

/// Fixed-size HPKE plaintext. Canonical parsing rejects nonzero padding and
/// never releases a partial ticket, invitation or receipt.
List<int> padAddCode(Object value, int bucket) {
  final encoded = canonical(value);
  if (encoded.length + 4 > bucket) protocolFail('limit_exceeded');
  final result = Uint8List(bucket);
  ByteData.sublistView(result).setUint32(0, encoded.length);
  result.setRange(4, encoded.length + 4, encoded);
  return result;
}

Map<String, dynamic> unpadAddCode(List<int> bytes, int bucket) {
  if (bytes.length != bucket) protocolFail('invalid_shape');
  final raw = Uint8List.fromList(bytes);
  final length = ByteData.sublistView(raw).getUint32(0);
  if (length > bucket - 4 || raw.skip(length + 4).any((b) => b != 0)) {
    protocolFail('invalid_padding');
  }
  return protocolMap(
    parseCanonical(raw.sublist(4, length + 4), maxBytes: bucket - 4),
  );
}
