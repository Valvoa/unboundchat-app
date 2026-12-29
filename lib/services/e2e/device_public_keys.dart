// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:cryptography/cryptography.dart';

/// The key's role is part of its fingerprint, preventing cross-role confusion.
enum DeviceKeyRole { signing, encryption, owner }

/// Public-only device identity; safe to display or pass to an enrollment flow.
final class DevicePublicKeys {
  const DevicePublicKeys({
    required this.signingKey,
    required this.encryptionKey,
    this.ownerKey,
  });

  final SimplePublicKey signingKey;
  final SimplePublicKey encryptionKey;
  final SimplePublicKey? ownerKey;

  /// Versioned, public-only payload for a future QR renderer.
  /// This is an identity hint, not proof of enrollment or device ownership.
  String get qrPayload =>
      'unboundchat-device-v1:${base64UrlEncode(utf8.encode(jsonEncode({'v': 1, 'signing': base64UrlEncode(signingKey.bytes), 'encryption': base64UrlEncode(encryptionKey.bytes), if (ownerKey case final key?) 'owner': base64UrlEncode(key.bytes)})))}';

  Future<String> get signingFingerprint =>
      deviceKeyFingerprint(signingKey, DeviceKeyRole.signing);
}

/// SHA-256 of UTF-8("unboundchat.device-key.v1\0ROLE\0ALGORITHM\0")
/// followed by the raw 32-byte public key. ROLE is signing/encryption/owner;
/// ALGORITHM is Ed25519/X25519. Interpret the digest as an unsigned big-endian
/// integer, reduce modulo 10^60, pad to 60 ASCII digits and group by five.
/// The decimal display carries about 199 bits; QR retains the full public key.
/// This provisional v1 encoding must be agreed with the protocol spec lane.
Future<String> deviceKeyFingerprint(
  SimplePublicKey key,
  DeviceKeyRole role,
) async {
  final expected = role == DeviceKeyRole.encryption
      ? KeyPairType.x25519
      : KeyPairType.ed25519;
  if (key.type != expected || key.bytes.length != 32) {
    throw ArgumentError('Invalid public key for fingerprint role');
  }
  final algorithm = expected == KeyPairType.x25519 ? 'X25519' : 'Ed25519';
  final hash = await Sha256().hash([
    ...utf8.encode(
      'unboundchat.device-key.v1\u0000${role.name}\u0000$algorithm\u0000',
    ),
    ...key.bytes,
  ]);
  var value = BigInt.zero;
  for (final byte in hash.bytes) {
    value = (value << 8) | BigInt.from(byte);
  }
  final digits = (value % BigInt.from(10).pow(60)).toString().padLeft(60, '0');
  return [for (var i = 0; i < 60; i += 5) digits.substring(i, i + 5)].join(' ');
}
