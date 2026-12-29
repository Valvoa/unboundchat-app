// SPDX-License-Identifier: MIT
part of 'protocol.dart';

Future<void> verifyDeviceList(
  Map<String, dynamic> list,
  String owner, [
  Map<String, dynamic>? previous,
]) async {
  exact(list, ['body', 'signer', 'signature']);
  final b = protocolMap(list['body']);
  exact(b, [
    'v',
    'binding',
    'epoch',
    'previous',
    'owner_key',
    'connector',
    'devices',
  ]);
  canonical(list);
  if (canonical(list).length > 32768) protocolFail('limit_exceeded');
  if (b['v'] != 1) protocolFail('unsupported_version');
  requireInteger(b['epoch'], 1);
  requireHex(b['previous'], 32);
  requireHex(b['owner_key'], 32);
  requireHex(list['signature'], 64);
  if (b['binding'] is! String ||
      !RegExp(r'^gw-[a-zA-Z0-9_-]{1,80}$').hasMatch(b['binding'] as String)) {
    protocolFail('invalid_shape');
  }
  final devices = b['devices'];
  if (devices is! List || devices.isEmpty || devices.length > 32) {
    protocolFail('limit_exceeded');
  }
  final endpoints = [protocolMap(b['connector']), ...devices.map(protocolMap)];
  for (final d in endpoints) {
    exact(d, ['id', 'key_id', 'sign_key', 'enc_key', 'admin']);
    requireHex(d['id'], 16);
    requireHex(d['key_id'], 16);
    requireHex(d['sign_key'], 32);
    requireHex(d['enc_key'], 32);
    if (d['admin'] is! bool) protocolFail('invalid_shape');
  }
  if (endpoints.first['admin'] != false) protocolFail('invalid_shape');
  for (final field in ['id', 'key_id', 'sign_key', 'enc_key']) {
    if (endpoints.map((d) => d[field]).toSet().length != endpoints.length) {
      protocolFail('invalid_shape');
    }
  }
  final ids = devices.map((d) => d['id'] as String).toList();
  if (ids.join() != ([...ids]..sort()).join()) protocolFail('invalid_encoding');
  if (b['owner_key'] != owner) protocolFail('untrusted_signer');
  if (previous == null) {
    if (b['epoch'] != 1 ||
        b['previous'] != '00' * 32 ||
        list['signer'] != 'owner') {
      protocolFail('list_rollback');
    }
  } else {
    final old = protocolMap(previous['body']);
    if (old['owner_key'] != owner ||
        b['owner_key'] != old['owner_key'] ||
        b['connector']['id'] != old['connector']['id']) {
      protocolFail('untrusted_signer');
    }
    if (b['binding'] != old['binding'] ||
        b['epoch'] != (old['epoch'] as int) + 1 ||
        b['previous'] != hex(await sha256(canonical(previous)))) {
      protocolFail('list_rollback');
    }
    for (final d in [
      protocolMap(old['connector']),
      ...(old['devices'] as List).map(protocolMap),
    ]) {
      final next = endpoints.where((n) => n['id'] == d['id']);
      if (next.isNotEmpty) {
        if (next.single['sign_key'] != d['sign_key']) {
          protocolFail('untrusted_signer');
        }
        if (next.single['enc_key'] == d['enc_key'] ||
            next.single['key_id'] == d['key_id']) {
          protocolFail('rotation_required');
        }
      }
    }
    if (list['signer'] != 'owner') protocolFail('untrusted_signer');
  }
  if (!await verifySignature(owner, [
    ...domain('device-list'),
    ...canonical({'body': b, 'signer': list['signer']}),
  ], list['signature'] as String)) {
    protocolFail('invalid_signature');
  }
}
