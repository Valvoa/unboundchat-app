// SPDX-License-Identifier: MIT
import '../e2e/protocol/protocol.dart';
import 'hermes_e2e_gateway_store.dart';

/// Reconcile an older invitation only to cancel it, without retaining secrets.
/// Build the bootstrap recipient set from local pins, never the untrusted frame.
Future<Map<String, dynamic>> openHermesE2eOffer(
  Map<String, dynamic> frame,
  ProtocolClient protocol,
  String actionId,
) async {
  exact(frame, ['type', 'pair_id', 'envelope']);
  requireHex(frame['pair_id'], 16);
  if (frame['type'] != 'pair') protocolFail('invalid_shape');
  final state = await protocol.store.readSnapshot();
  final keys = protocol.keys;
  if (keys == null || state['deviceAdd']?['actionId'] != actionId) {
    protocolFail('forbidden');
  }
  final list = protocolMap(state['list']);
  final device = await keys.publicDevice();
  final members = (list['body']['devices'] as List).where(
    (d) => canonicalString(d) == canonicalString(device) && d['admin'] == true,
  );
  if (members.length != 1) protocolFail('forbidden');
  final bootstrap = {
    'body': {
      ...protocolMap(list['body']),
      'epoch': 1,
      'devices': [device],
    },
  };
  final envelope = protocolMap(frame['envelope']);
  final h = protocolMap(envelope['header']);
  if (h['sender'] != list['body']['connector']['id'] ||
      h['seq'] != 1 ||
      h['epoch'] != 1 ||
      h['notify_class'] != 'silent' ||
      h['bucket'] is! int ||
      h['bucket'] > 65536) {
    protocolFail('forbidden');
  }
  final payload = protocolMap(
    await openEnvelope(
      envelope,
      device['id'] as String,
      await keys.recipient(),
      bootstrap,
    ),
  );
  exact(payload, ['kind', 'operation', 'body']);
  if (payload['kind'] != 'pair' || payload['operation'] != 'offer') {
    protocolFail('unsupported_operation');
  }
  final invitation = await parseTrustedAddInvitation(
    canonical(payload['body']),
    DateTime.now().millisecondsSinceEpoch,
  );
  final qr = protocolMap(invitation['body']['qr']);
  if (invitation['body']['owner_key'] != state['owner'] ||
      invitation['body']['epoch'] != list['body']['epoch'] ||
      invitation['body']['list_hash'] != state['listHash'] ||
      invitation['body']['admin'] != false) {
    protocolFail('forbidden');
  }
  final connector = list['body']['connector'];
  if (validateHermesMailboxUrl(qr['url'] as String) !=
          validateHermesMailboxUrl(state['mailbox']['url'] as String) ||
      qr['pair_id'] != frame['pair_id'] ||
      qr['binding'] != protocol.store.binding ||
      qr['connector_id'] != connector['id'] ||
      qr['connector_key_id'] != connector['key_id'] ||
      qr['connector_sign'] != connector['sign_key'] ||
      qr['connector_enc'] != connector['enc_key']) {
    protocolFail('forbidden');
  }
  await protocol.store.transaction((s) async {
    if (s['listHash'] != state['listHash'] ||
        s['deviceAdd']?['actionId'] != actionId) {
      protocolFail('revision_conflict');
    }
    final previous =
        s['deviceAdd']['invitation']?['body']?['qr'] ?? s['deviceAdd']['qr'];
    if (previous != null && canonicalString(previous) != canonicalString(qr)) {
      protocolFail('idempotency_conflict');
    }
    final offers = List<dynamic>.from(s['offeredPairs'] as List? ?? []);
    if (offers.any(
      (r) =>
          r['actionId'] == actionId &&
          ['cancelled', 'expired', 'paired'].contains(r['state']),
    )) {
      protocolFail('pair_used');
    }
    final old = offers.where((r) => r['id'] == qr['pair_id']);
    if (old.isNotEmpty &&
        (old.single['actionId'] != actionId ||
            old.single['headerId'] != h['id'])) {
      protocolFail('pair_used');
    }
    if (old.isEmpty) {
      offers.add({
        'id': qr['pair_id'],
        'actionId': actionId,
        'headerId': h['id'],
      });
    }
    s['offeredPairs'] = offers;
    s['deviceAdd']['pairId'] = qr['pair_id'];
    s['deviceAdd']['expires'] = qr['expires'];
    s['deviceAdd']['state'] = 'cancel_pending';
    s['deviceAdd']['headHash'] = invitation['body']['list_hash'];
    s['deviceAdd']['epoch'] = invitation['body']['epoch'];
  });
  trustedAddEvent('cancel_offer_reconciled', binding: protocol.store.binding);
  return invitation;
}
