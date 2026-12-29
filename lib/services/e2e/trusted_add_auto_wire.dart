// SPDX-License-Identifier: MIT
import 'add_code_wire.dart' show unpadAddCode;
import 'protocol/protocol.dart';
import 'protocol/trusted_add_auto.dart';
import 'protocol/trusted_add_auto_adapter.dart';
import 'trusted_add_auto_diagnostics.dart';

/// One frozen bootstrap decoder for authenticated Pair and saved Notice paths.
/// Its connector and recipient are pinned local inputs, never frame claims.
Future<Map<String, dynamic>> openTrustedAddAuto(
  Map<String, dynamic> frame, {
  required Map<String, dynamic> connector,
  required Map<String, dynamic> device,
  required HpkeRecipient recipient,
  required String binding,
  String? group,
  String? pair,
}) => traceAddAuto(AddAutoOperation.notice, AddAutoSide.survivor, () async {
  final notice = frame['type'] == 'add_auto_notice';
  exact(
    frame,
    notice ? ['type', 'group_id', 'envelope'] : ['type', 'pair_id', 'envelope'],
  );
  if (!notice && frame['type'] != 'pair' ||
      notice && group != null && frame['group_id'] != group ||
      !notice && frame['pair_id'] != pair) {
    protocolFail('scope_mismatch');
  }
  if (notice) TrustedAddAutoAdapter.checkFrame(frame);
  final h = protocolMap(frame['envelope']['header']);
  if (h['epoch'] != 1 ||
      h['seq'] != 1 ||
      h['binding'] != binding ||
      h['sender'] != connector['id'] ||
      h['notify_class'] != 'silent' ||
      h['bucket'] is! int ||
      h['bucket'] > 65536) {
    protocolFail('invalid_shape');
  }
  final payload = protocolMap(
    await openEnvelope(
      protocolMap(frame['envelope']),
      device['id'],
      recipient,
      {
        'body': {
          'epoch': 1,
          'binding': binding,
          'connector': connector,
          'devices': [device],
        },
      },
    ),
  );
  TrustedAddAutoAdapter.checkBootstrap(payload);
  final operation = payload['operation'];
  if (notice
      ? [
          'chain_request',
          'chain_result',
          'hello',
          'challenge',
          'accept',
          'cancel',
        ].contains(operation)
      : !['chain_result', 'challenge'].contains(operation)) {
    protocolFail('forbidden');
  }
  final body = protocolMap(payload['body']);
  final context = operation == 'offer_bundle'
      ? body['request']['body']
      : operation == 'challenge'
      ? body['transcript']
      : body['body'] is Map
      ? body['body']
      : body;
  if (context['group_id'] != (notice ? frame['group_id'] : group) ||
      context['binding'] != null && context['binding'] != binding) {
    protocolFail('scope_mismatch');
  }
  return payload;
});

/// Read responses authenticate the complete saved request before any installer
/// sees evidence. A relay pending frame remains an unknown observation.
Future<Map<String, dynamic>?> openTrustedAddAutoEvidence(
  Map<String, dynamic> request,
  Map<String, dynamic> response, {
  required HpkeRecipient recipient,
  required String connectorSign,
}) => traceAddAuto(AddAutoOperation.read, AddAutoSide.survivor, () async {
  TrustedAddAutoAdapter.checkFrame(response);
  if (response['request_id'] != request['body']['request_id']) {
    protocolFail('receipt_mismatch');
  }
  if (response['type'] == 'add_auto_read_pending') return null;
  if (response['type'] != 'add_auto_evidence_result') {
    protocolFail('invalid_shape');
  }
  final ctx = await TrustedAddAuto.evidenceHpkeContext(request);
  final ciphertext = unhex(response['ciphertext']);
  final result = unpadAddCode(
    await hpkeOpen(
      recipient,
      unhex(response['enc']),
      ctx['info']!,
      ctx['aad']!,
      ciphertext,
    ),
    ciphertext.length - 16,
  );
  await TrustedAddAuto.verifyMessage('evidence-result', result, connectorSign);
  if (canonicalString(result['body']['request']) !=
      canonicalString(request['body'])) {
    protocolFail('scope_mismatch');
  }
  return result;
});
