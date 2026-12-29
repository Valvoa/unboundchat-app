// SPDX-License-Identifier: MIT
part of 'protocol.dart';

Future<List<int>> sha256(List<int> b) async => (await Sha256().hash(b)).bytes;
Future<List<int>> hmacSha256(List<int> key, List<int> data) async =>
    (await Hmac.sha256().calculateMac(
      data,
      secretKey: SecretKey(key.isEmpty ? List.filled(32, 0) : key),
    )).bytes;
Future<List<int>> hkdfExpand(List<int> key, List<int> info, int size) async {
  if (size < 0 || size > 8160) protocolFail('limit_exceeded');
  var last = <int>[];
  final out = <int>[];
  for (var i = 1; out.length < size; i++) {
    last = await hmacSha256(key, [...last, ...info, i]);
    out.addAll(last);
  }
  return out.sublist(0, size);
}

List<int> _suite(bool kem) => kem
    ? [...protocolText('KEM'), 0, 32]
    : [...protocolText('HPKE'), 0, 32, 0, 1, 0, 2];
Future<List<int>> _extractLabel(
  bool kem,
  List<int> salt,
  String label,
  List<int> ikm,
) => hmacSha256(salt, [
  ...protocolText('HPKE-v1'),
  ..._suite(kem),
  ...protocolText(label),
  ...ikm,
]);
Future<List<int>> _expandLabel(
  bool kem,
  List<int> key,
  String label,
  List<int> info,
  int size,
) => hkdfExpand(key, [
  size >> 8,
  size & 255,
  ...protocolText('HPKE-v1'),
  ..._suite(kem),
  ...protocolText(label),
  ...info,
], size);
Future<List<int>> aesOpen(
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
Future<bool> verifySignature(String pk, List<int> data, String sig) =>
    Ed25519().verify(
      data,
      signature: Signature(
        unhex(sig),
        publicKey: SimplePublicKey(unhex(pk), type: KeyPairType.ed25519),
      ),
    );

/// A protected recipient can agree without exposing its private seed.
final class HpkeRecipient {
  HpkeRecipient({required List<int> publicKey, required this.agree})
    : publicKey = List.unmodifiable(publicKey) {
    if (publicKey.length != 32) protocolFail('invalid_key');
  }
  final List<int> publicKey;
  final Future<List<int>> Function(List<int> remote) agree;

  /// Software-key adapter; native callers normally use their protected store.
  static Future<HpkeRecipient> fromSeed(List<int> seed) async {
    if (seed.length != 32) protocolFail('invalid_key');
    final pair = await X25519().newKeyPairFromSeed(seed);
    return fromKeyPair(pair);
  }

  static Future<HpkeRecipient> fromKeyPair(SimpleKeyPair pair) async =>
      HpkeRecipient(
        publicKey: (await pair.extractPublicKey()).bytes,
        agree: (remote) async => (await X25519().sharedSecretKey(
          keyPair: pair,
          remotePublicKey: SimplePublicKey(remote, type: KeyPairType.x25519),
        )).extractBytes(),
      );
}

/// RFC 9180 base-mode key schedule. Each production wrap uses sequence zero.
final class HpkeContext {
  HpkeContext(
    this.shared,
    this.context,
    this.secret,
    this.key,
    this.nonce,
    this.exporter,
  );
  final List<int> shared, context, secret, key, nonce, exporter;

  Future<List<int>> export(List<int> context, int length) =>
      _expandLabel(false, exporter, 'sec', context, length);
}

Future<HpkeContext> hpkeContext(
  HpkeRecipient local,
  List<int> remote,
  List<int> enc,
  List<int> recipient,
  List<int> info,
) async {
  if (remote.length != 32 || enc.length != 32 || recipient.length != 32) {
    protocolFail('invalid_key');
  }
  final dh = await local.agree(remote);
  if (dh.length != 32 || dh.every((b) => b == 0)) protocolFail('invalid_key');
  final eae = await _extractLabel(true, [], 'eae_prk', dh);
  final shared = await _expandLabel(true, eae, 'shared_secret', [
    ...enc,
    ...recipient,
  ], 32);
  final context = [
    0,
    ...await _extractLabel(false, [], 'psk_id_hash', []),
    ...await _extractLabel(false, [], 'info_hash', info),
  ];
  final secret = await _extractLabel(false, shared, 'secret', []);
  return HpkeContext(
    shared,
    context,
    secret,
    await _expandLabel(false, secret, 'key', context, 32),
    await _expandLabel(false, secret, 'base_nonce', context, 12),
    await _expandLabel(false, secret, 'exp', context, 32),
  );
}

/// RFC multi-record vectors only; production wraps never reuse a context.
List<int> hpkeNonce(List<int> base, BigInt sequence) {
  if (base.length != 12 ||
      sequence < BigInt.zero ||
      sequence >= (BigInt.one << 96)) {
    protocolFail('sequence_exhausted');
  }
  final result = [...base];
  for (var i = 11; i >= 0; i--) {
    result[i] ^= (sequence & BigInt.from(255)).toInt();
    sequence >>= 8;
  }
  return result;
}

Future<List<int>> hpkeOpen(
  HpkeRecipient local,
  List<int> enc,
  List<int> info,
  List<int> aad,
  List<int> ct,
) async {
  final c = await hpkeContext(local, enc, enc, local.publicKey, info);
  return aesOpen(c.key, c.nonce, aad, ct);
}

Future<({List<int> enc, List<int> ct})> hpkeSeal(
  List<int> recipient,
  List<int> info,
  List<int> aad,
  List<int> plain,
) async {
  final pair = await X25519().newKeyPair();
  try {
    final local = await HpkeRecipient.fromKeyPair(pair);
    final c = await hpkeContext(
      local,
      recipient,
      local.publicKey,
      recipient,
      info,
    );
    return (
      enc: local.publicKey,
      ct: await aesSeal(c.key, c.nonce, aad, plain),
    );
  } finally {
    pair.destroy();
  }
}

Future<List<int>> aesSeal(
  List<int> key,
  List<int> nonce,
  List<int> aad,
  List<int> plain,
) async {
  if (key.length != 32 || nonce.length != 12) protocolFail('invalid_key');
  final box = await AesGcm.with256bits().encrypt(
    plain,
    secretKey: SecretKey(key),
    nonce: nonce,
    aad: aad,
  );
  return [...box.cipherText, ...box.mac.bytes];
}

List<int> randomBytes(int length) {
  final random = Random.secure();
  return List.generate(length, (_) => random.nextInt(256));
}

/// Constant-work byte comparison, including MAC verification.
bool constantTimeEqual(List<int> a, List<int> b) {
  var diff = a.length ^ b.length;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ (i < b.length ? b[i] : 0);
  }
  return diff == 0;
}
