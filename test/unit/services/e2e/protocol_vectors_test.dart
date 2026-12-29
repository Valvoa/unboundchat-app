// SPDX-License-Identifier: MIT
// Shared public vectors run through the production library, never test crypto.
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

part 'protocol_review_cases.dart';

const _map = protocolMap;
const _hex = unhex;
const _toHex = hex;
const _text = protocolText;
const _domain = domain;
const _canonical = canonical;
const _parse = parseCanonical;
const _sha = sha256;
const _hmac = hmacSha256;
const _expand = hkdfExpand;
const _verify = verifySignature;
const _aesOpen = aesOpen;
const _u32 = u32;
const _checkList = verifyDeviceList;
Future<List<int>> _hpkeOpen(
  List<int> seed,
  List<int> enc,
  List<int> info,
  List<int> aad,
  List<int> ct,
) async => hpkeOpen(await HpkeRecipient.fromSeed(seed), enc, info, aad, ct);
Future<Object?> _openEnvelope(
  Map<String, dynamic> envelope,
  String recipient,
  String seed,
  Map<String, dynamic> list,
) async => openEnvelope(
  envelope,
  recipient,
  await HpkeRecipient.fromSeed(unhex(seed)),
  list,
);

class _Replay {
  _Replay(int epoch, Map<String, dynamic> ids)
    : state = ReplayState.fromJson({
        'epoch': epoch,
        'through': 0,
        'lastId': '',
        'lastHash': '',
        'ids': ids.values.toList(),
      });
  factory _Replay.load(Map<String, dynamic> saved) =>
      _Replay(saved['epoch'], {})..state = ReplayState.fromJson(saved);
  Map<String, dynamic> save() =>
      jsonDecode(jsonEncode(state.toJson())) as Map<String, dynamic>;
  ReplayState state;
  int get epoch => state.epoch;
  int get through => state.through;
  set through(int value) => state.through = value;
  String get lastId => state.lastId;
  set lastId(String value) => state.lastId = value;
  String get lastHash => state.lastHash;
  set lastHash(String value) => state.lastHash = value;
  Map<String, dynamic> get ids => {
    for (final r in state.toJson(compact: false)['ids']) r['id'] as String: r,
  };
  String accept(Map<String, dynamic> s) =>
      state.accept(s['epoch'], s['seq'], s['id'], s['hash']);
}

SecureProtocolStore _reviewStore() => SecureProtocolStore(
  identity: const LocalDataIdentity.guest(),
  binding: 'gw-vector',
  requireCurrent: () {},
);
Future<ProtocolClient> _reviewClient() async => ProtocolClient(
  store: _reviewStore(),
  endpoint: '00' * 16,
  recipientKey: await HpkeRecipient.fromSeed(List.filled(32, 1)),
  sign: (bytes) async => throw StateError('No signing in vector admission'),
  validatePayload: (payload, sender) {},
);
Map<String, dynamic> _reload(Map<String, dynamic> state) =>
    protocolMap(jsonDecode(jsonEncode(state)));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  final f = _map(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  final list = _map(f['list']);
  final keys = _map(f['keys']);
  test('Dart opens the RFC 9180 base-mode first encryption', () async {
    final vectors =
        jsonDecode(
              File(
                'test/fixtures/protocol/rfc9180-0020-0001-0002.json',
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
  for (final v in (f['review'] as List).map(_map)) {
    test('Dart ${v['name']}', () async {
      if (v['error'] != null) {
        // The second run uses fresh handles over the same protected records.
        for (var attempt = 0; attempt < 2; attempt++) {
          await expectLater(
            _contractCase(v, list),
            throwsA(
              isA<FormatException>().having(
                (e) => e.message,
                'code',
                v['error'],
              ),
            ),
          );
        }
      } else {
        expect(await _contractCase(v, list), v['expected']);
      }
    });
  }
}
