// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import '../../../services/e2e/protocol/protocol.dart';

/// Clipboard capability encoding from manual_pairing_v1. Never log the result.
Future<String> encodeManualPairingCode({
  required String origin,
  required String operationId,
  required String setupHash,
  required String secret,
  required String candidateToken,
  required int expires,
  required int now,
}) async {
  final uri = Uri.tryParse(origin);
  if (uri == null ||
      uri.scheme != 'https' ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.host != uri.host.toLowerCase() ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.path.isNotEmpty ||
      uri.origin != origin ||
      origin.length > 255 ||
      !RegExp(r'^[\x21-\x7e]+$').hasMatch(origin)) {
    protocolFail('invalid_shape');
  }
  requireHex(operationId, 16);
  for (final value in [setupHash, secret, candidateToken]) {
    requireHex(value, 32);
  }
  requireInteger(expires);
  if (expires <= now || expires > now + 600000) {
    protocolFail('pair_expired');
  }
  final expiry = ByteData(8)..setUint64(0, expires);
  final payload = Uint8List.fromList([
    origin.length,
    ...ascii.encode(origin),
    ...expiry.buffer.asUint8List(),
    ...unhex(operationId),
    ...unhex(setupHash),
    ...unhex(secret),
    ...unhex(candidateToken),
  ]);
  try {
    final checksum = hex(
      (await sha256([...domain('manual-code-v1'), ...payload])).sublist(0, 4),
    );
    return 'ubp1.${base64Url.encode(payload).replaceAll('=', '')}.$checksum';
  } finally {
    payload.fillRange(0, payload.length, 0);
  }
}
