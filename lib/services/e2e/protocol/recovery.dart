// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'protocol.dart';

/// One public recovery plan. The caller commits this state with the list CAS.
/// No application sequence, content or action can enter this management inbox.
final class RecoveryStore {
  RecoveryStore(Map<String, dynamic> list, [Map<String, dynamic>? saved])
    : list = _copy(list),
      _state = saved == null
          ? {
              'plan': null,
              'proposals': <dynamic>[],
              'committed': null,
              'cancelled': false,
              'receipts': <dynamic>[],
              'frames': <dynamic>[],
            }
          : _copy(saved);

  final Map<String, dynamic> list;
  final Map<String, dynamic> _state;
  Map<String, dynamic> toJson() => _copy(_state);
  Map<String, dynamic>? get committed => _state['committed'] == null
      ? null
      : _copy(protocolMap(_state['committed']));
  Map<String, dynamic>? get plan =>
      _state['plan'] == null ? null : _copy(protocolMap(_state['plan']));
  bool get terminal => committed != null || _state['cancelled'] == true;
  List<Map<String, dynamic>> get frames => [
    for (final f in _state['frames']) _copy(protocolMap(f)),
  ];

  Future<String> accept(Map<String, dynamic> frame) async {
    if (canonical(frame).length > 65536) protocolFail('limit_exceeded');
    exact(frame, ['body', 'signature']);
    final b = protocolMap(frame['body']), lb = protocolMap(list['body']);
    exact(b, [
      'v',
      'binding',
      'epoch',
      'list_hash',
      'sender',
      'id',
      'plan_id',
      'kind',
      'payload',
    ]);
    requireHex(b['id'], 16);
    requireHex(b['plan_id'], 16);
    requireHex(b['list_hash'], 32);
    requireHex(frame['signature'], 64);
    if (b['v'] != 1 ||
        b['binding'] != lb['binding'] ||
        b['epoch'] != lb['epoch'] ||
        b['list_hash'] != hex(await sha256(canonical(list)))) {
      protocolFail('invalid_shape');
    }
    final endpoints = [lb['connector'], ...lb['devices'] as List];
    final sender = endpoints.where((d) => d['id'] == b['sender']);
    final pk = b['sender'] == 'owner'
        ? lb['owner_key']
        : sender.isEmpty
        ? null
        : sender.single['sign_key'];
    if (pk == null) protocolFail('untrusted_signer');
    if (!await verifySignature(pk, [
      ...domain('recovery-exchange'),
      ...canonical(b),
    ], frame['signature'])) {
      protocolFail('invalid_signature');
    }
    final digest = hex(await sha256(canonical(frame)));
    final receipts = _state['receipts'] as List;
    final old = receipts.where((r) => r[0] == b['id']);
    if (old.isNotEmpty) {
      if (old.single[1] != digest) protocolFail('idempotency_conflict');
      return 'duplicate';
    }
    if (terminal) protocolFail('revision_conflict');
    final payload = protocolMap(b['payload']);
    final proposals = _state['proposals'] as List;
    if (b['kind'] == 'plan') {
      exact(payload, [
        'clientActionId',
        'next_epoch',
        'previous',
        'remove',
        'added',
      ]);
      requireHex(payload['clientActionId'], 16);
      requireHex(payload['previous'], 32);
      if (b['sender'] != lb['connector']['id']) {
        protocolFail('untrusted_signer');
      }
      final remove = payload['remove'];
      if (plan != null ||
          payload['next_epoch'] != lb['epoch'] + 1 ||
          payload['previous'] != b['list_hash'] ||
          payload['added'] != null ||
          remove is! List ||
          remove.length > 32 ||
          remove.toSet().length != remove.length ||
          remove.any(
            (id) => !(lb['devices'] as List).any((d) => d['id'] == id),
          ) ||
          remove.length == (lb['devices'] as List).length) {
        protocolFail('revision_conflict');
      }
      _state['plan'] = {..._copy(payload), 'plan_id': b['plan_id']};
    } else {
      final p = plan;
      if (p == null || p['plan_id'] != b['plan_id']) {
        protocolFail('revision_conflict');
      }
      final survivors = [
        lb['connector'],
        ...(lb['devices'] as List).where(
          (d) => !(p['remove'] as List).contains(d['id']),
        ),
      ];
      switch (b['kind']) {
        case 'proposal':
          exact(payload, ['body', 'signature']);
          final q = protocolMap(payload['body']);
          exact(q, [
            'plan_id',
            'binding',
            'next_epoch',
            'previous',
            'endpoint_id',
            'key_id',
            'enc_key',
          ]);
          requireHex(q['endpoint_id'], 16);
          requireHex(q['key_id'], 16);
          requireHex(q['enc_key'], 32);
          requireHex(payload['signature'], 64);
          final matches = survivors.where((d) => d['id'] == b['sender']);
          if (matches.isEmpty) protocolFail('revision_conflict');
          final d = matches.single;
          if (q['endpoint_id'] != b['sender'] ||
              q['plan_id'] != p['plan_id'] ||
              q['binding'] != lb['binding'] ||
              q['next_epoch'] != p['next_epoch'] ||
              q['previous'] != p['previous'] ||
              q['key_id'] == d['key_id'] ||
              q['enc_key'] == d['enc_key'] ||
              proposals.any((v) => v['body']['endpoint_id'] == b['sender'])) {
            protocolFail('revision_conflict');
          }
          if (!await verifySignature(d['sign_key'], [
            ...domain('key-proposal'),
            ...canonical(q),
          ], payload['signature'])) {
            protocolFail('invalid_signature');
          }
          proposals.add(_copy(payload));
        case 'commit':
          if (b['sender'] != 'owner') protocolFail('untrusted_signer');
          await verifyDeviceList(payload, lb['owner_key'], list);
          final next = [
            payload['body']['connector'],
            ...payload['body']['devices'] as List,
          ];
          if (next.length != survivors.length ||
              next.first['id'] != lb['connector']['id'] ||
              proposals.length != survivors.length ||
              survivors.any((d) {
                final n = next.where((n) => n['id'] == d['id']);
                final q = proposals.where(
                  (v) => v['body']['endpoint_id'] == d['id'],
                );
                return n.isEmpty ||
                    q.isEmpty ||
                    n.single['key_id'] != q.single['body']['key_id'] ||
                    n.single['enc_key'] != q.single['body']['enc_key'] ||
                    n.single['admin'] != d['admin'];
              })) {
            protocolFail('revision_conflict');
          }
          _state['committed'] = _copy(payload);
        case 'cancel':
          exact(payload, []);
          if (b['sender'] != 'owner') protocolFail('untrusted_signer');
          _state['cancelled'] = true;
        default:
          protocolFail('invalid_shape');
      }
    }
    receipts.add([b['id'], digest]);
    (_state['frames'] as List).add(_copy(frame));
    return b['kind'] == 'commit'
        ? 'committed'
        : b['kind'] == 'cancel'
        ? 'cancelled'
        : 'staged';
  }

  static Map<String, dynamic> _copy(Map<String, dynamic> value) =>
      protocolMap(jsonDecode(jsonEncode(value)));
}
