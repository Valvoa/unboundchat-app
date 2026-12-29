// SPDX-License-Identifier: MIT
// Independent read-only interop check. All fixture keys are public test data.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

part '../../helpers/protocol/review_contract.dart';

List<int> _hex(String value) {
  if (!RegExp(r'^(?:[0-9a-f]{2})*$').hasMatch(value)) {
    throw const FormatException('invalid_encoding');
  }
  return [
    for (var i = 0; i < value.length; i += 2)
      int.parse(value.substring(i, i + 2), radix: 16),
  ];
}

String _toHex(List<int> bytes) =>
    bytes.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
Map<String, dynamic> _map(dynamic value) {
  if (value is! Map<String, dynamic>) _fail('invalid_shape');
  return value;
}

List<int> _text(String s) => utf8.encode(s);
List<int> _domain(String label) => _text('UnboundChat/e2e_v1/$label\u0000');
Never _fail(String code) => throw FormatException(code);
String _encode(Object? value, [int depth = 0]) {
  if (depth > 32) _fail('limit_exceeded');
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
          _fail('invalid_encoding');
        }
      } else if (c >= 0xdc00 && c <= 0xdfff) {
        _fail('invalid_encoding');
      }
    }
    return jsonEncode(
      value,
    ).replaceAll(r'\u2028', '\u2028').replaceAll(r'\u2029', '\u2029');
  }
  if (value is List) {
    if (depth >= 32) _fail('limit_exceeded');
    if (value.length > 1000) _fail('limit_exceeded');
    return '[${value.map((v) => _encode(v, depth + 1)).join(',')}]';
  }
  if (value is Map<String, dynamic>) {
    if (depth >= 32) _fail('limit_exceeded');
    if (value.length > 128) _fail('limit_exceeded');
    final keys = value.keys.toList()..sort();
    for (final k in keys) {
      if (!RegExp(r'^[a-zA-Z][a-zA-Z0-9_]*$').hasMatch(k)) {
        _fail('invalid_encoding');
      }
    }
    return '{${keys.map((k) => '${jsonEncode(k)}:${_encode(value[k], depth + 1)}').join(',')}}';
  }
  _fail('invalid_encoding');
}

List<int> _canonical(Object? value) => _text(_encode(value));
Object? _parse(List<int> bytes) {
  if (bytes.length > 1048576) _fail('limit_exceeded');
  if (bytes.length >= 3 &&
      bytes[0] == 239 &&
      bytes[1] == 187 &&
      bytes[2] == 191) {
    _fail('invalid_encoding');
  }
  final text = utf8.decode(bytes);
  var depth = 0, quoted = false, escaped = false;
  for (final ch in text.codeUnits) {
    if (quoted) {
      if (escaped) {
        escaped = false;
      } else if (ch == 92) {
        escaped = true;
      } else if (ch == 34) {
        quoted = false;
      }
    } else if (ch == 34) {
      quoted = true;
    } else if (ch == 91 || ch == 123) {
      if (++depth > 32) _fail('limit_exceeded');
    } else if (ch == 93 || ch == 125) {
      depth--;
    }
  }
  final value = jsonDecode(text);
  if (_toHex(_canonical(value)) != _toHex(bytes)) _fail('invalid_encoding');
  return value;
}

void _exact(dynamic o, List<String> keys) {
  if (o is! Map<String, dynamic>) _fail('invalid_shape');
  final actual = o.keys.toList()..sort();
  final expected = [...keys]..sort();
  if (actual.join(',') != expected.join(',')) _fail('invalid_shape');
}

void _bytes(dynamic s, int n) {
  if (s is! String || !RegExp('^[0-9a-f]{${2 * n}}\$').hasMatch(s)) {
    _fail('invalid_shape');
  }
}

void _integer(dynamic n, [int min = 0]) {
  if (n is! int || n < min || n > 9007199254740991) _fail('invalid_shape');
}

List<int> _u32(int i) => (ByteData(4)..setUint32(0, i)).buffer.asUint8List();
void _checkEnvelope(Map<String, dynamic> e, Map<String, dynamic> list) {
  _exact(e, ['header', 'wraps', 'ciphertext', 'signature']);
  if (_canonical(e).length > 600000) _fail('limit_exceeded');
  final h = _map(e['header']);
  _exact(h, [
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
  if (h['mode'] != 'e2e_v1') _fail('downgrade_refused');
  if (h['v'] != 1) _fail('unsupported_version');
  if (h['binding'] is! String ||
      !RegExp(r'^gw-[a-zA-Z0-9_-]{1,80}$').hasMatch(h['binding'] as String)) {
    _fail('invalid_shape');
  }
  _integer(h['epoch'], 1);
  _integer(h['seq'], 1);
  _integer(h['time']);
  _bytes(h['sender'], 16);
  _bytes(h['id'], 16);
  _bytes(h['nonce'], 12);
  if (!['silent', 'answer', 'attention'].contains(h['notify_class'])) {
    _fail('invalid_shape');
  }
  final bucket = h['bucket'];
  if (bucket is! int ||
      bucket < 1024 ||
      bucket > 262144 ||
      (bucket & (bucket - 1)) != 0) {
    _fail('limit_exceeded');
  }
  final recipients = h['recipients'];
  if (recipients is! List ||
      recipients.isEmpty ||
      recipients.length > 32 ||
      _canonical(h).length > 8192) {
    _fail('limit_exceeded');
  }
  var last = '';
  for (final r in recipients) {
    _exact(r, ['id', 'key_id']);
    _bytes(r['id'], 16);
    _bytes(r['key_id'], 16);
    if ((r['id'] as String).compareTo(last) <= 0) _fail('invalid_shape');
    last = r['id'] as String;
  }
  final b = _map(list['body']);
  if (h['binding'] != b['binding'] || h['epoch'] != b['epoch']) {
    _fail('stale_epoch');
  }
  final fromConnector = h['sender'] == b['connector']['id'];
  if (!fromConnector &&
      !(b['devices'] as List).any((d) => d['id'] == h['sender'])) {
    _fail('untrusted_signer');
  }
  final targets = fromConnector ? b['devices'] as List : [b['connector']];
  final expected = targets
      .map((d) => {'id': d['id'], 'key_id': d['key_id']})
      .toList();
  if (_encode(recipients) != _encode(expected)) _fail('recipient_mismatch');
  if (!fromConnector && h['notify_class'] != 'silent') _fail('invalid_shape');
  final wraps = e['wraps'];
  if (wraps is! List || wraps.length != recipients.length) {
    _fail('recipient_mismatch');
  }
  _bytes(e['ciphertext'], bucket + 16);
  _bytes(e['signature'], 64);
  for (var i = 0; i < wraps.length; i++) {
    final w = wraps[i];
    _exact(w, ['id', 'enc', 'ct']);
    if (w['id'] != recipients[i]['id']) _fail('recipient_mismatch');
    _bytes(w['enc'], 32);
    _bytes(w['ct'], 48);
  }
}

Future<List<int>> _sha(List<int> b) async => (await Sha256().hash(b)).bytes;
Future<List<int>> _hmac(List<int> key, List<int> data) async =>
    (await Hmac.sha256().calculateMac(
      data,
      secretKey: SecretKey(key.isEmpty ? List.filled(32, 0) : key),
    )).bytes;
Future<List<int>> _expand(List<int> key, List<int> info, int size) async {
  var last = <int>[];
  final out = <int>[];
  for (var i = 1; out.length < size; i++) {
    last = await _hmac(key, [...last, ...info, i]);
    out.addAll(last);
  }
  return out.sublist(0, size);
}

List<int> _suite(bool kem) =>
    kem ? [..._text('KEM'), 0, 32] : [..._text('HPKE'), 0, 32, 0, 1, 0, 2];
Future<List<int>> _extractLabel(
  bool kem,
  List<int> salt,
  String label,
  List<int> ikm,
) =>
    _hmac(salt, [..._text('HPKE-v1'), ..._suite(kem), ..._text(label), ...ikm]);
Future<List<int>> _expandLabel(
  bool kem,
  List<int> key,
  String label,
  List<int> info,
  int size,
) => _expand(key, [
  size >> 8,
  size & 255,
  ..._text('HPKE-v1'),
  ..._suite(kem),
  ..._text(label),
  ...info,
], size);
Future<List<int>> _aesOpen(
  List<int> key,
  List<int> nonce,
  List<int> aad,
  List<int> ct,
) => AesGcm.with256bits().decrypt(
  SecretBox(
    ct.sublist(0, ct.length - 16),
    nonce: nonce,
    mac: Mac(ct.sublist(ct.length - 16)),
  ),
  secretKey: SecretKey(key),
  aad: aad,
);
Future<List<int>> _hpkeOpen(
  List<int> seed,
  List<int> enc,
  List<int> info,
  List<int> aad,
  List<int> ct,
) async {
  final x = X25519();
  final pair = await x.newKeyPairFromSeed(seed);
  final pk = (await pair.extractPublicKey()).bytes;
  final shared = await x.sharedSecretKey(
    keyPair: pair,
    remotePublicKey: SimplePublicKey(enc, type: KeyPairType.x25519),
  );
  final dh = await shared.extractBytes();
  expect(dh.any((b) => b != 0), isTrue);
  final eae = await _extractLabel(true, [], 'eae_prk', dh);
  final secretShared = await _expandLabel(true, eae, 'shared_secret', [
    ...enc,
    ...pk,
  ], 32);
  final context = [
    0,
    ...await _extractLabel(false, [], 'psk_id_hash', []),
    ...await _extractLabel(false, [], 'info_hash', info),
  ];
  final secret = await _extractLabel(false, secretShared, 'secret', []);
  final key = await _expandLabel(false, secret, 'key', context, 32);
  final nonce = await _expandLabel(false, secret, 'base_nonce', context, 12);
  return _aesOpen(key, nonce, aad, ct);
}

Future<bool> _verify(String pk, List<int> data, String sig) => Ed25519().verify(
  data,
  signature: Signature(
    _hex(sig),
    publicKey: SimplePublicKey(_hex(pk), type: KeyPairType.ed25519),
  ),
);
Future<bool> _verifyEnvelope(
  Map<String, dynamic> e,
  Map<String, dynamic> list,
) async {
  final body = _map(list['body']);
  final endpoints = [body['connector'], ...body['devices'] as List];
  final sender = endpoints
      .map(_map)
      .singleWhere((d) => d['id'] == _map(e['header'])['sender']);
  final unsigned = Map<String, dynamic>.from(e)..remove('signature');
  return _verify(sender['sign_key'] as String, [
    ..._domain('envelope'),
    ..._canonical(unsigned),
  ], e['signature'] as String);
}

Future<Object?> _openEnvelope(
  Map<String, dynamic> e,
  String recipient,
  String seed,
  Map<String, dynamic> list,
) async {
  _checkEnvelope(e, list);
  final h = _map(e['header']);
  if (!await _verifyEnvelope(e, list)) {
    throw const FormatException('invalid_signature');
  }
  final wrap = (e['wraps'] as List)
      .map(_map)
      .singleWhere((r) => r['id'] == recipient);
  final key = await _hpkeOpen(
    _hex(seed),
    _hex(wrap['enc'] as String),
    [..._domain('wrap'), ...await _sha(_canonical(h))],
    _canonical({'header': h, 'recipient': recipient}),
    _hex(wrap['ct'] as String),
  );
  if (key.length != 32) _fail('invalid_key');
  final plain = await _aesOpen(
    key,
    _hex(h['nonce'] as String),
    _canonical(h),
    _hex(e['ciphertext'] as String),
  );
  if (plain.length != h['bucket']) _fail('invalid_shape');
  final size = ByteData.sublistView(
    Uint8List.fromList(plain.sublist(0, 4)),
  ).getUint32(0);
  if (size > plain.length - 4 || plain.sublist(4 + size).any((b) => b != 0)) {
    _fail('invalid_shape');
  }
  final payload = plain.sublist(4, 4 + size);
  return _parse(payload);
}

void main() {
  final f = _map(
    jsonDecode(File('protocol/vectors/e2e-v1.json').readAsStringSync()),
  );
  final list = _map(f['list']);
  final keys = _map(f['keys']);
  test('Dart opens the RFC 9180 base-mode first encryption', () async {
    final vectors =
        jsonDecode(
              File(
                'protocol/vectors/rfc9180-0020-0001-0002.json',
              ).readAsStringSync(),
            )
            as List;
    final v = vectors.map(_map).singleWhere((v) => v['mode'] == 0);
    final e = _map((v['encryptions'] as List).first);
    expect(
      _toHex(
        await _hpkeOpen(
          _hex(v['skRm'] as String),
          _hex(v['enc'] as String),
          _hex(v['info'] as String),
          _hex(e['aad'] as String),
          _hex(e['ct'] as String),
        ),
      ),
      e['pt'],
    );
  });
  test('Dart opens all five TypeScript recipient wraps', () async {
    for (final item in (f['envelopes'] as List).map(_map)) {
      final e = _map(item['envelope']);
      final h = _map(e['header']);
      final envelopeList = _map(item['list'] ?? f['list']);
      for (final r in (h['recipients'] as List).map(_map)) {
        final seed = r['id'] == _map(list['body'])['connector']['id']
            ? keys['connector_enc_seed'] as String
            : (keys['devices'] as List)
                      .map(_map)
                      .singleWhere((d) => d['id'] == r['id'])['enc_seed']
                  as String;
        expect(
          await _openEnvelope(e, r['id'] as String, seed, envelopeList),
          item['payload'],
        );
      }
    }
  });
  test('Dart verifies owner-only list and revocation', () async {
    await _checkList(list, _map(list['body'])['owner_key'] as String);
    await _checkList(
      _map(f['revocation']),
      _map(list['body'])['owner_key'] as String,
      list,
    );
    await expectLater(
      _checkList(
        _map(f['adminList']),
        _map(list['body'])['owner_key'] as String,
        list,
      ),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'code',
          'untrusted_signer',
        ),
      ),
    );
    final oldBody = _map(list['body']);
    final revoke = _map(f['revocation']);
    final newBody = _map(revoke['body']);
    expect(newBody['epoch'], (oldBody['epoch'] as int) + 1);
    expect(newBody['previous'], _toHex(await _sha(_canonical(list))));
    expect(newBody['owner_key'], oldBody['owner_key']);
    for (final entry in [list, revoke]) {
      expect(entry['signer'], 'owner');
      final pk = oldBody['owner_key'] as String;
      final signed = {'body': entry['body'], 'signer': entry['signer']};
      expect(
        await _verify(pk, [
          ..._domain('device-list'),
          ..._canonical(signed),
        ], entry['signature'] as String),
        isTrue,
      );
      final changed = {...signed, 'signer': 'forged'};
      expect(
        await _verify(pk, [
          ..._domain('device-list'),
          ..._canonical(changed),
        ], entry['signature'] as String),
        isFalse,
      );
    }
    expect(
      (newBody['devices'] as List).map(_map).map((d) => d['id']),
      isNot(contains(_map((oldBody['devices'] as List)[1])['id'])),
    );
  });
  test(
    'Dart derives the same SAS, role proofs and transcript signatures',
    () async {
      final p = _map(f['pairing']);
      final t = _map(p['transcript']);
      final digest = await _sha(_canonical(t));
      final secret = _hex(p['secret'] as String);
      expect(_toHex(digest), p['hash']);
      final prk = await _hmac(digest, secret);
      final sas = _toHex(await _expand(prk, [..._domain('sas'), ...digest], 6));
      expect(
        '${sas.substring(0, 4)}-${sas.substring(4, 8)}-${sas.substring(8)}',
        p['sas'],
      );
      for (final role in ['device', 'connector']) {
        expect(
          _toHex(await _hmac(secret, [..._domain('pair-$role'), ...digest])),
          p['${role}_proof'],
        );
        expect(
          await _verify(
            role == 'device'
                ? _map(t['device'])['sign_key'] as String
                : t['connector_sign'] as String,
            [..._domain('pair-transcript'), ..._canonical(t)],
            _map(p['signatures'])[role] as String,
          ),
          isTrue,
        );
      }
    },
  );
  test('Dart rejects a changed signature, ciphertext and downgrade', () async {
    final e = _map((f['envelopes'] as List).first['envelope']);
    final recipient = _map(list['body'])['connector']['id'] as String;
    final seed = keys['connector_enc_seed'] as String;
    for (final bad in [
      {...e, 'signature': '00' * 64},
      {...e, 'ciphertext': 'ff${(e['ciphertext'] as String).substring(2)}'},
      {
        ...e,
        'header': {..._map(e['header']), 'mode': 'legacy'},
      },
    ]) {
      await expectLater(
        _openEnvelope(bad, recipient, seed, list),
        throwsA(isA<FormatException>()),
      );
    }
  });
  test('Dart opens chunked media and verifies the full file digest', () async {
    final media = _map(f['media']);
    final m = _map(media['manifest']);
    final output = <int>[];
    for (var i = 0; i < (m['chunks'] as int); i++) {
      final aad = {
        'binding': m['binding'],
        'epoch': m['epoch'],
        'file_id': m['file_id'],
        'index': i,
        'chunks': m['chunks'],
        'size': m['size'],
      };
      final plain = await _aesOpen(
        _hex(m['key'] as String),
        [..._hex(m['nonce_prefix'] as String), ..._u32(i)],
        [..._domain('media'), ..._canonical(aad)],
        _hex((media['ciphertexts'] as List)[i] as String),
      );
      final size = i == (m['chunks'] as int) - 1
          ? (m['size'] as int) - i * 65536
          : 65536;
      expect(plain.sublist(size).every((b) => b == 0), isTrue);
      output.addAll(plain.sublist(0, size));
    }
    expect(_toHex(await _sha(output)), m['sha256']);
    expect(output, [for (var i = 0; i < output.length; i++) i % 251]);
  });
  test('Dart enforces UCJ-1 limits and forbidden wire bytes', () {
    for (final v in (f['canonicalNegative'] as List).map(_map)) {
      expect(() => _parse(_hex(v['hex'] as String)), throwsFormatException);
    }
    for (final value in [
      -1,
      1.2,
      9007199254740992,
      double.nan,
      String.fromCharCode(0xd800),
      List.filled(1001, 0),
      {'bad-key': 0},
      {for (var i = 0; i < 129; i++) 'k$i': 0},
    ]) {
      expect(() => _canonical(value), throwsFormatException);
    }
    expect(
      () => _parse(_text('${'[' * 40}0${']' * 40}')),
      throwsFormatException,
    );
    expect(_parse(_canonical({'a': 'Ž 👋\u2028\u2029'})), {
      'a': 'Ž 👋\u2028\u2029',
    });
  });
  test('Dart rejects signed envelopes with wrong scope or shape', () async {
    final recipient =
        _map((_map(list['body'])['devices'] as List).first)['id'] as String;
    final seed = _map((keys['devices'] as List).first)['enc_seed'] as String;
    for (final v in (f['negativeEnvelopes'] as List).map(_map)) {
      await expectLater(
        _openEnvelope(_map(v['envelope']), recipient, seed, list),
        throwsA(
          isA<FormatException>().having((e) => e.message, 'code', v['error']),
        ),
      );
    }
  });
  test(
    'Dart opens fresh-epoch envelopes and refuses old or removed keys',
    () async {
      final v = _map(f['newEpoch']),
          e = _map(v['envelope']),
          fresh = _map(v['list']);
      for (final r in (v['seeds'] as List).map(_map)) {
        expect(
          await _openEnvelope(e, r['id'] as String, r['seed'] as String, fresh),
          v['payload'],
        );
        await expectLater(
          _openEnvelope(e, r['id'] as String, r['seed'] as String, list),
          throwsFormatException,
        );
      }
      for (final r in (keys['devices'] as List).map(_map)) {
        await expectLater(
          _openEnvelope(e, r['id'] as String, r['enc_seed'] as String, fresh),
          throwsA(anything),
        );
      }
    },
  );
  test('Dart uses full big-endian media nonce at 255, 256 and 1599', () async {
    final b = _map(f['mediaBoundaries']), m = _map(b['manifest']);
    for (final v in (b['vectors'] as List).map(_map)) {
      final index = v['index'] as int;
      final nonce = [..._hex(m['nonce_prefix'] as String), ..._u32(index)];
      expect(_toHex(nonce), v['nonce']);
      final aad = {
        'binding': m['binding'],
        'epoch': m['epoch'],
        'file_id': m['file_id'],
        'index': index,
        'chunks': m['chunks'],
        'size': m['size'],
      };
      final plain = await _aesOpen(_hex(m['key'] as String), nonce, [
        ..._domain('media'),
        ..._canonical(aad),
      ], _hex(v['ciphertext'] as String));
      expect(_toHex(await _sha(plain)), v['sha256']);
      expect(plain, [for (var j = 0; j < 65536; j++) (index + j) % 251]);
      await expectLater(
        _aesOpen(
          _hex(m['key'] as String),
          [
            ..._hex(m['nonce_prefix'] as String),
            ..._u32(index == 256 ? 255 : 256),
          ],
          [..._domain('media'), ..._canonical(aad)],
          _hex(v['ciphertext'] as String),
        ),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
    }
  });
  test('Dart rejects reused envelope IDs after receipt-store reload', () {
    var state = _Replay(_map(f['replay'])['epoch'] as int, {});
    for (final step in (_map(f['replay'])['steps'] as List).map(_map)) {
      if (step['error'] != null) {
        expect(
          () => state.accept(step),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'code',
              step['error'],
            ),
          ),
        );
      } else {
        expect(state.accept(step), step['result']);
      }
      state = _Replay.load(state.save());
    }
  });
  test('Dart keeps lifetime envelope IDs across new epochs', () {
    final old = _Replay(1, {});
    old.accept({'epoch': 1, 'seq': 1, 'id': '31' * 16, 'hash': '32' * 32});
    final next = _Replay(2, old.ids);
    expect(
      () => next.accept({
        'epoch': 2,
        'seq': 1,
        'id': '31' * 16,
        'hash': '32' * 32,
      }),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'code',
          'idempotency_conflict',
        ),
      ),
    );
  });
  Matcher code(String value) =>
      throwsA(isA<FormatException>().having((e) => e.message, 'code', value));
  Map<String, dynamic> reviewInput(String name) => _map(
    (f['review'] as List)
        .map(_map)
        .singleWhere((v) => v['name'] == name)['input'],
  );
  test(
    'Dart accepts an answer once, then refuses it before and after reload',
    () {
      final x = reviewInput('unchanged approval');
      final store = _PromptStore()..publish(x['review'], x['version']);
      expect(store.accept(_map(x['answer'])), 'accepted');
      expect(() => store.accept(_map(x['answer'])), code('prompt_outdated'));
      final loaded = _PromptStore(store.save())
        ..publish(x['review'], x['version']);
      expect(() => loaded.accept(_map(x['answer'])), code('prompt_outdated'));
      expect(
        () => loaded.accept({..._map(x['answer']), 'answerId': 'other'}),
        code('prompt_outdated'),
      );
    },
  );
  test(
    'Dart records the first recovery ID and keeps it after reload',
    () async {
      final hint = _map(_map(f['recoveryFlow'])['hint']), seen = <String>{};
      expect(
        await _checkRecovery(hint, list, seen),
        'owner_rotation_requested',
      );
      expect(seen, contains(_map(hint['body'])['id']));
      expect(await _checkRecovery(hint, list, seen), 'duplicate');
      final loaded = Set<String>.from(
        jsonDecode(jsonEncode(seen.toList())) as List,
      );
      expect(await _checkRecovery(hint, list, loaded), 'duplicate');
    },
  );
  test(
    'Dart consumes the first PUT/GET nonce and keeps it after reload',
    () async {
      for (final name in ['blob session proof', 'blob GET proof']) {
        final x = reviewInput(name), used = <String>{};
        expect(await _checkBlob(x, used), 'authorized');
        expect(used, contains(_map(_map(x['proof'])['body'])['nonce']));
        await expectLater(_checkBlob(x, used), code('unauthenticated'));
        final loaded = Set<String>.from(
          jsonDecode(jsonEncode(used.toList())) as List,
        );
        await expectLater(_checkBlob(x, loaded), code('unauthenticated'));
      }
    },
  );
  test(
    'Dart out-of-reservation cases have valid endpoint signatures',
    () async {
      for (final v
          in (f['review'] as List)
              .map(_map)
              .where(
                (v) =>
                    (v['name'] as String).contains('exceeds one-chunk') ||
                    (v['name'] as String).contains('equals reserved chunk'),
              )) {
        final x = _map(v['input']), proof = _map(x['proof']);
        expect(
          await _verify(x['pk'] as String, [
            ..._domain('blob-auth'),
            ..._canonical(proof['body']),
          ], proof['signature'] as String),
          isTrue,
        );
      }
    },
  );
  test(
    'Dart completes gap, exchange, owner rotation and decrypted snapshot',
    () async {
      final flow = _map(f['recoveryFlow']);
      final old = _Replay(1, {'20' * 16: (epoch: 1, seq: 9, hash: '21' * 32)})
        ..through = 9
        ..lastId = '20' * 16
        ..lastHash = '21' * 32;
      expect(
        () => old.accept({
          'epoch': 1,
          'seq': 20,
          'id': '22' * 16,
          'hash': '23' * 32,
        }),
        code('sequence_gap'),
      );
      expect(
        await _checkRecovery(_map(flow['hint']), list, {}),
        'owner_rotation_requested',
      );
      var recovery = _RecoveryStore(list);
      for (final frame in (flow['frames'] as List).map(_map)) {
        final kind = _map(frame['body'])['kind'];
        expect(
          await recovery.accept(frame),
          kind == 'commit' ? 'committed' : 'staged',
        );
        expect(await recovery.accept(frame), 'duplicate');
        recovery = _RecoveryStore(list, recovery.save());
        expect(await recovery.accept(frame), 'duplicate');
        expect(old.through, 9);
        if (kind != 'commit') expect(recovery.state['committed'], isNull);
      }
      final fresh = _map(recovery.state['committed']);
      expect(fresh, f['revocation']);
      var next = _Replay(2, _Replay.load(old.save()).ids);
      for (final step in (flow['repair'] as List).map(_map)) {
        final e = _map(step['envelope']);
        for (final recipient in (_map(f['newEpoch'])['seeds'] as List).map(
          _map,
        )) {
          expect(
            await _openEnvelope(
              e,
              recipient['id'] as String,
              recipient['seed'] as String,
              fresh,
            ),
            step['payload'],
          );
        }
        final h = _map(e['header']);
        final receipt = {
          'epoch': h['epoch'],
          'seq': h['seq'],
          'id': h['id'],
          'hash': _toHex(await _sha(_canonical(e))),
        };
        expect(next.accept(receipt), 'new');
        expect(next.accept(receipt), 'duplicate');
        next = _Replay.load(next.save());
        expect(next.accept(receipt), 'duplicate');
      }
      expect(next.through, 3);
      final repair = flow['repair'] as List;
      expect(
        repair[1]['payload']['body']['conversations'][0]['conversationId'],
        (f['envelopes'] as List)[0]['payload']['body']['conversationId'],
      );
      expect(
        repair[2]['payload']['body']['events'][0]['eventId'],
        'original-event',
      );
      expect(repair[2]['payload']['body']['nextCursor'], 77);
      expect(
        () => next.accept({
          'epoch': 2,
          'seq': 4,
          'id': '20' * 16,
          'hash': '21' * 32,
        }),
        code('idempotency_conflict'),
      );
      expect(
        () => next.accept({
          'epoch': 1,
          'seq': 10,
          'id': '22' * 16,
          'hash': '23' * 32,
        }),
        code('stale_epoch'),
      );
    },
  );
  for (final v in (f['review'] as List).map(_map)) {
    test('Dart ${v['name']}', () async {
      if (v['error'] != null) {
        await expectLater(
          _contractCase(v, list),
          throwsA(
            isA<FormatException>().having((e) => e.message, 'code', v['error']),
          ),
        );
      } else {
        expect(await _contractCase(v, list), v['expected']);
      }
    });
  }
}
