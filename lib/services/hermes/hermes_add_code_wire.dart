// SPDX-License-Identifier: MIT
import '../e2e/protocol/protocol.dart';
import '../e2e/protocol/trusted_add_code.dart';

/// Every protocol probe describes this client's support. Reachability probes
/// must not revoke the revision negotiated by the add-device entry point.
Map<String, dynamic> withAddCodeCapability(
  Map<String, dynamic> request, {
  bool includeAddAuto = false,
}) {
  exact(request, ['maxVersion', 'accept']);
  final accept = request['accept'];
  if (accept is! List) protocolFail('invalid_shape');
  return {
    ...request,
    'accept': [
      ...accept,
      if (!accept.contains('trusted_add_code_v1_r6')) 'trusted_add_code_v1_r6',
      if (!accept.contains('trusted_add_code_progress_v1'))
        'trusted_add_code_progress_v1',
      // Only an enabled creation switch or an already accepted local signing
      // identity may advertise the retained decoder during recovery.
      if (includeAddAuto && !accept.contains('trusted_add_auto_v1_r7'))
        'trusted_add_auto_v1_r7',
    ],
  };
}

/// Bootstrap replies authenticate against current saved pins, never a supplied
/// root. They do not enter the ordinary App stream or change its cursor.
Future<Map<String, dynamic>> openHermesAddCode(
  Map<String, dynamic> frame,
  ProtocolClient protocol,
) async {
  exact(frame, ['type', 'pair_id', 'envelope']);
  if (!{'pair', 'add_code_notice'}.contains(frame['type'])) {
    protocolFail('invalid_shape');
  }
  requireHex(frame['pair_id'], 16);
  final s = await protocol.store.readSnapshot();
  final device = await protocol.keys!.publicDevice();
  final list = protocolMap(s['list']);
  final h = protocolMap(frame['envelope']['header']);
  if (h['epoch'] != 1 ||
      h['seq'] != 1 ||
      h['notify_class'] != 'silent' ||
      h['sender'] != list['body']['connector']['id'] ||
      h['bucket'] is! int ||
      h['bucket'] > 65536) {
    protocolFail('invalid_shape');
  }
  final payload = protocolMap(
    await openEnvelope(
      protocolMap(frame['envelope']),
      device['id'],
      await protocol.keys!.recipient(),
      {
        'body': {
          ...protocolMap(list['body']),
          'epoch': 1,
          'devices': [device],
        },
      },
    ),
  );
  exact(payload, ['kind', 'revision', 'operation', 'body']);
  if (payload['kind'] != 'trusted_add_code_v1' || payload['revision'] != 6) {
    protocolFail('upgrade_required');
  }
  return payload;
}

/// Exact authenticated A status schema. Service-level receipt verification
/// still correlates every field with the immutable local comparison.
void validateAddCodeOwnerStatus(Map<String, dynamic> body) {
  exact(body, [
    'pair_id',
    'offer_hash',
    'state',
    'proof',
    'readiness',
    'comparison',
    'approval',
    'approval_hash',
    'plan_id',
    'plan_binding',
    'missing_survivors',
    'list',
    'receipt',
    'terminal',
  ]);
  requireHex(body['pair_id'], 16);
  requireHex(body['offer_hash'], 32);
  if (!{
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
  if (body['missing_survivors'] is! List ||
      body['missing_survivors'].length > 33) {
    protocolFail('invalid_shape');
  }
  for (final id in body['missing_survivors']) {
    requireHex(id, 16);
  }
  for (final entry in {
    'readiness': 'ready',
    'comparison': 'joiner-comparison',
    'approval': 'approve',
    'plan_binding': 'plan-binding',
    'receipt': 'commit-receipt',
    'terminal': 'terminal-receipt',
  }.entries) {
    final value = body[entry.key];
    if (value == null) continue;
    exact(value, ['body', 'signature']);
    requireHex(value['signature'], 64);
    TrustedAddCode.checkBody(entry.value, protocolMap(value['body']));
  }
  if (body['plan_id'] != null) requireHex(body['plan_id'], 16);
  if (body['approval_hash'] != null) requireHex(body['approval_hash'], 32);
}
