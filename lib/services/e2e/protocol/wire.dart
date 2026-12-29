// SPDX-License-Identifier: MIT
part of 'protocol.dart';

List<int> unhex(String value) {
  if (!RegExp(r'^(?:[0-9a-f]{2})*$').hasMatch(value)) {
    throw const FormatException('invalid_encoding');
  }
  return [
    for (var i = 0; i < value.length; i += 2)
      int.parse(value.substring(i, i + 2), radix: 16),
  ];
}

String hex(List<int> bytes) =>
    bytes.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
Map<String, dynamic> protocolMap(dynamic value) {
  if (value is! Map<String, dynamic>) protocolFail('invalid_shape');
  return value;
}

List<int> protocolText(String s) => utf8.encode(s);
List<int> domain(String label) =>
    protocolText('UnboundChat/e2e_v1/$label\u0000');
Never protocolFail(String code) => throw FormatException(code);
String canonicalString(Object? value, [int depth = 0]) {
  if (depth > 32) protocolFail('limit_exceeded');
  if (value == null || value is bool) return jsonEncode(value);
  if (value is int && value >= 0 && value <= 9007199254740991) {
    return value.toString();
  }
  if (value is String) {
    for (var i = 0; i < value.length; i++) {
      final c = value.codeUnitAt(i);
      if (c >= 0xd800 && c <= 0xdbff) {
        if (++i >= value.length ||
            value.codeUnitAt(i) < 0xdc00 ||
            value.codeUnitAt(i) > 0xdfff) {
          protocolFail('invalid_encoding');
        }
      } else if (c >= 0xdc00 && c <= 0xdfff) {
        protocolFail('invalid_encoding');
      }
    }
    return jsonEncode(
      value,
    ).replaceAll(r'\u2028', '\u2028').replaceAll(r'\u2029', '\u2029');
  }
  if (value is List) {
    if (depth >= 32) protocolFail('limit_exceeded');
    if (value.length > 1000) protocolFail('limit_exceeded');
    return '[${value.map((v) => canonicalString(v, depth + 1)).join(',')}]';
  }
  if (value is Map<String, dynamic>) {
    if (depth >= 32) protocolFail('limit_exceeded');
    if (value.length > 128) protocolFail('limit_exceeded');
    final keys = value.keys.toList()..sort();
    for (final k in keys) {
      if (!RegExp(r'^[a-zA-Z][a-zA-Z0-9_]*$').hasMatch(k)) {
        protocolFail('invalid_encoding');
      }
    }
    return '{${keys.map((k) => '${jsonEncode(k)}:${canonicalString(value[k], depth + 1)}').join(',')}}';
  }
  protocolFail('invalid_encoding');
}

List<int> canonical(Object? value) => protocolText(canonicalString(value));
void exact(dynamic o, List<String> keys) {
  if (o is! Map<String, dynamic>) protocolFail('invalid_shape');
  final actual = o.keys.toList()..sort();
  final expected = [...keys]..sort();
  if (actual.join(',') != expected.join(',')) protocolFail('invalid_shape');
}

void requireHex(dynamic s, int n) {
  if (s is! String || !RegExp('^[0-9a-f]{${2 * n}}\$').hasMatch(s)) {
    protocolFail('invalid_shape');
  }
}

void requireInteger(dynamic n, [int min = 0]) {
  if (n is! int || n < min || n > 9007199254740991) {
    protocolFail('invalid_shape');
  }
}

List<int> u32(int i) => (ByteData(4)..setUint32(0, i)).buffer.asUint8List();
void checkEnvelope(Map<String, dynamic> e, Map<String, dynamic> list) {
  exact(e, ['header', 'wraps', 'ciphertext', 'signature']);
  if (canonical(e).length > 600000) protocolFail('limit_exceeded');
  final h = protocolMap(e['header']);
  exact(h, [
    'v',
    'mode',
    'binding',
    'epoch',
    'sender',
    'seq',
    'id',
    'time',
    'notify_class',
    'bucket',
    'nonce',
    'recipients',
  ]);
  if (h['mode'] != 'e2e_v1') protocolFail('downgrade_refused');
  if (h['v'] != 1) protocolFail('unsupported_version');
  if (h['binding'] is! String ||
      !RegExp(r'^gw-[a-zA-Z0-9_-]{1,80}$').hasMatch(h['binding'] as String)) {
    protocolFail('invalid_shape');
  }
  requireInteger(h['epoch'], 1);
  requireInteger(h['seq'], 1);
  requireInteger(h['time']);
  requireHex(h['sender'], 16);
  requireHex(h['id'], 16);
  requireHex(h['nonce'], 12);
  if (!['silent', 'answer', 'attention'].contains(h['notify_class'])) {
    protocolFail('invalid_shape');
  }
  final bucket = h['bucket'];
  if (bucket is! int ||
      bucket < 1024 ||
      bucket > 262144 ||
      (bucket & (bucket - 1)) != 0) {
    protocolFail('limit_exceeded');
  }
  final recipients = h['recipients'];
  if (recipients is! List ||
      recipients.isEmpty ||
      recipients.length > 32 ||
      canonical(h).length > 8192) {
    protocolFail('limit_exceeded');
  }
  var last = '';
  for (final r in recipients) {
    exact(r, ['id', 'key_id']);
    requireHex(r['id'], 16);
    requireHex(r['key_id'], 16);
    if ((r['id'] as String).compareTo(last) <= 0) protocolFail('invalid_shape');
    last = r['id'] as String;
  }
  final b = protocolMap(list['body']);
  if (h['binding'] != b['binding'] || h['epoch'] != b['epoch']) {
    protocolFail('stale_epoch');
  }
  final fromConnector = h['sender'] == b['connector']['id'];
  if (!fromConnector &&
      !(b['devices'] as List).any((d) => d['id'] == h['sender'])) {
    protocolFail('untrusted_signer');
  }
  final targets = fromConnector ? b['devices'] as List : [b['connector']];
  final expected = targets
      .map((d) => {'id': d['id'], 'key_id': d['key_id']})
      .toList();
  if (canonicalString(recipients) != canonicalString(expected)) {
    protocolFail('recipient_mismatch');
  }
  if (!fromConnector && h['notify_class'] != 'silent') {
    protocolFail('invalid_shape');
  }
  final wraps = e['wraps'];
  if (wraps is! List || wraps.length != recipients.length) {
    protocolFail('recipient_mismatch');
  }
  requireHex(e['ciphertext'], bucket + 16);
  requireHex(e['signature'], 64);
  for (var i = 0; i < wraps.length; i++) {
    final w = wraps[i];
    exact(w, ['id', 'enc', 'ct']);
    if (w['id'] != recipients[i]['id']) protocolFail('recipient_mismatch');
    requireHex(w['enc'], 32);
    requireHex(w['ct'], 48);
  }
}

Future<bool> verifyEnvelope(
  Map<String, dynamic> e,
  Map<String, dynamic> list,
) async {
  final body = protocolMap(list['body']);
  final endpoints = [body['connector'], ...body['devices'] as List];
  final sender = endpoints
      .map(protocolMap)
      .singleWhere((d) => d['id'] == protocolMap(e['header'])['sender']);
  final unsigned = Map<String, dynamic>.from(e)..remove('signature');
  return verifySignature(sender['sign_key'] as String, [
    ...domain('envelope'),
    ...canonical(unsigned),
  ], e['signature'] as String);
}

Future<Object?> openEnvelope(
  Map<String, dynamic> e,
  String recipient,
  HpkeRecipient recipientKey,
  Map<String, dynamic> list,
) async {
  checkEnvelope(e, list);
  final h = protocolMap(e['header']);
  if (!await verifyEnvelope(e, list)) {
    throw const FormatException('invalid_signature');
  }
  final matches = (e['wraps'] as List)
      .map(protocolMap)
      .where((r) => r['id'] == recipient);
  if (matches.length != 1) protocolFail('recipient_mismatch');
  final wrap = matches.single;
  final endpoints = [
    list['body']['connector'],
    ...list['body']['devices'] as List,
  ];
  final endpoint = endpoints.singleWhere((d) => d['id'] == recipient);
  if (hex(recipientKey.publicKey) != endpoint['enc_key']) {
    protocolFail('invalid_key');
  }
  final key = await hpkeOpen(
    recipientKey,
    unhex(wrap['enc'] as String),
    [...domain('wrap'), ...await sha256(canonical(h))],
    canonical({'header': h, 'recipient': recipient}),
    unhex(wrap['ct'] as String),
  );
  if (key.length != 32) protocolFail('invalid_key');
  final plain = await aesOpen(
    key,
    unhex(h['nonce'] as String),
    canonical(h),
    unhex(e['ciphertext'] as String),
  );
  if (plain.length != h['bucket']) protocolFail('invalid_shape');
  final size = ByteData.sublistView(
    Uint8List.fromList(plain.sublist(0, 4)),
  ).getUint32(0);
  if (size > plain.length - 4 || plain.sublist(4 + size).any((b) => b != 0)) {
    protocolFail('invalid_shape');
  }
  final payload = plain.sublist(4, 4 + size);
  try {
    return parseCanonical(payload);
  } on FormatException catch (error) {
    throw E2eDecodeException('json', error);
  }
}

/// Seals with fresh content and ephemeral keys. Persist returned exact bytes.
Future<Map<String, dynamic>> buildEnvelope(
  Map<String, dynamic> header,
  Object? payload,
  Map<String, dynamic> list,
  Future<Signature> Function(List<int>) sign,
) async {
  final bucketSize = header['bucket'];
  if (bucketSize is! int ||
      bucketSize < 1024 ||
      bucketSize > 262144 ||
      (bucketSize & (bucketSize - 1)) != 0) {
    protocolFail('limit_exceeded');
  }
  final h = protocolMap(parseCanonical(canonical(header), maxBytes: 8192));
  final unsigned = <String, dynamic>{
    'header': h,
    'wraps': [
      for (final r in h['recipients'])
        {'id': r['id'], 'enc': '00' * 32, 'ct': '00' * 48},
    ],
    'ciphertext': '00' * ((h['bucket'] as int) + 16),
  };
  checkEnvelope({...unsigned, 'signature': '00' * 64}, list);
  final encoded = canonical(payload);
  final bucket = h['bucket'] as int;
  if (encoded.length + 4 > bucket) protocolFail('limit_exceeded');
  final plain = Uint8List(bucket)
    ..setAll(0, u32(encoded.length))
    ..setAll(4, encoded);
  final key = Uint8List.fromList(randomBytes(32));
  try {
    final targets = h['sender'] == list['body']['connector']['id']
        ? list['body']['devices'] as List
        : [list['body']['connector']];
    final wraps = <Map<String, dynamic>>[];
    for (final r in targets) {
      final w = await hpkeSeal(
        unhex(r['enc_key']),
        [...domain('wrap'), ...await sha256(canonical(h))],
        canonical({'header': h, 'recipient': r['id']}),
        key,
      );
      wraps.add({'id': r['id'], 'enc': hex(w.enc), 'ct': hex(w.ct)});
    }
    unsigned['wraps'] = wraps;
    unsigned['ciphertext'] = hex(
      await aesSeal(key, unhex(h['nonce']), canonical(h), plain),
    );
    final signature = await sign([
      ...domain('envelope'),
      ...canonical(unsigned),
    ]);
    final result = {...unsigned, 'signature': hex(signature.bytes)};
    if (!await verifyEnvelope(result, list)) protocolFail('untrusted_signer');
    return result;
  } finally {
    key.fillRange(0, key.length, 0);
    plain.fillRange(0, plain.length, 0);
  }
}

/// Adds a decode step without changing the existing protocol verdict.
/// Diagnostics still allowlist the reason; no source bytes are retained.
final class E2eDecodeException extends FormatException {
  E2eDecodeException(this.stage, FormatException cause) : super(cause.message);
  final String stage;
}
