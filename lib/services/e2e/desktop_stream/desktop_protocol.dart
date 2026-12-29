// SPDX-License-Identifier: MIT
/// Volatile desktop_stream_v1 primitives, separate from durable chat envelopes.
library;

import '../protocol/protocol.dart';

export '../protocol/protocol.dart' show HpkeRecipient;

part 'desktop_cipher.dart';

const desktopChunkLimit = 65536;
const desktopQueueLimit = 1048576;
const _safeInteger = 9007199254740991;

List<int> desktopDomain(String label) =>
    protocolText('UnboundChat/desktop_stream_v1/$label\u0000');

/// Trusted current membership plus the locally reserved pending generation.
final class DesktopContext {
  const DesktopContext({
    required this.binding,
    required this.membershipEpoch,
    required this.listHash,
    required this.connector,
    required this.connectorSigningKey,
    required this.phone,
    required this.phoneKeyId,
    required this.sessionEpoch,
    required this.now,
  });

  final String binding,
      listHash,
      connector,
      connectorSigningKey,
      phone,
      phoneKeyId;
  final int membershipEpoch, sessionEpoch, now;

  factory DesktopContext.fromJson(Map<String, dynamic> c) => DesktopContext(
    binding: c['binding'] as String,
    membershipEpoch: c['membership_epoch'] as int,
    listHash: c['list_hash'] as String,
    connector: c['connector']['id'] as String,
    connectorSigningKey: c['connector']['sign_key'] as String,
    phone: c['phone']['id'] as String,
    phoneKeyId: c['phone']['key_id'] as String,
    sessionEpoch: c['session_epoch'] as int,
    now: c['now'] as int,
  );
}

/// Immutable, exact-field setup. Only authenticated admission creates a cipher.
final class DesktopSetup {
  DesktopSetup._(this.body, this.wrap, this.signature);
  final Map<String, dynamic> body, wrap;
  final String signature;
  String get streamId => body['stream_id'] as String;
  bool get control => body['mode'] == 'control';
  int get sessionEpoch => body['session_epoch'] as int;
  int get expires => body['expires'] as int;
  Map<String, dynamic> get json => {
    'body': body,
    'wrap': wrap,
    'signature': signature,
  };

  static DesktopSetup decode(List<int> bytes, DesktopContext context) {
    final s = protocolMap(parseCanonical(bytes, maxBytes: 8192));
    exact(s, ['body', 'wrap', 'signature']);
    final b = protocolMap(s['body']), w = protocolMap(s['wrap']);
    exact(b, [
      'v',
      'extension',
      'binding',
      'connector',
      'phone',
      'key_id',
      'membership_epoch',
      'list_hash',
      'session_epoch',
      'stream_id',
      'issued',
      'expires',
      'mode',
      'clipboard',
    ]);
    exact(w, ['enc', 'ct']);
    requireHex(w['enc'], 32);
    requireHex(w['ct'], 48);
    requireHex(s['signature'], 64);
    for (final key in ['connector', 'phone', 'key_id', 'stream_id']) {
      requireHex(b[key], 16);
    }
    requireHex(b['list_hash'], 32);
    requireInteger(b['membership_epoch'], 1);
    requireInteger(b['session_epoch'], 1);
    requireInteger(b['issued']);
    requireInteger(b['expires']);
    if (b['v'] != 1 || b['extension'] != 'desktop_stream_v1') {
      protocolFail('unsupported_version');
    }
    if (b['binding'] is! String ||
        !RegExp(r'^gw-[A-Za-z0-9_-]{1,80}$').hasMatch(b['binding'] as String) ||
        b['binding'] != context.binding ||
        b['connector'] != context.connector) {
      protocolFail('scope_mismatch');
    }
    final setup = DesktopSetup._(
      Map.unmodifiable(b),
      Map.unmodifiable(w),
      s['signature'] as String,
    );
    setup.check(context);
    if (!['watch', 'control'].contains(b['mode']) || b['clipboard'] != false) {
      protocolFail('invalid_shape');
    }
    return setup;
  }

  void check(DesktopContext c) {
    if (body['phone'] != c.phone ||
        body['key_id'] != c.phoneKeyId ||
        body['binding'] != c.binding ||
        body['connector'] != c.connector) {
      protocolFail('wrong_phone');
    }
    if (body['membership_epoch'] != c.membershipEpoch ||
        body['list_hash'] != c.listHash ||
        sessionEpoch != c.sessionEpoch) {
      protocolFail('stale_epoch');
    }
    final issued = body['issued'] as int;
    checkProtocolTime(issued, expires, c.now, expiredReason: 'stream_expired');
  }

  Future<List<int>> unwrap(DesktopContext c, HpkeRecipient phone) async {
    check(c);
    if (!await verifySignature(c.connectorSigningKey, [
      ...desktopDomain('setup'),
      ...canonical({'body': body, 'wrap': wrap}),
    ], signature)) {
      protocolFail('invalid_signature');
    }
    try {
      return await hpkeOpen(
        phone,
        unhex(wrap['enc'] as String),
        [...desktopDomain('wrap'), ...await sha256(canonical(body))],
        canonical(body),
        unhex(wrap['ct'] as String),
      );
    } catch (error) {
      // The caller logs this stable code; crypto exceptions must not expose bytes.
      throw const FormatException('invalid_wrap');
    }
  }

  Future<Map<String, dynamic>> ack(
    Future<List<int>> Function(List<int>) sign,
  ) async {
    final hash = hex(await sha256(canonical(json)));
    return {
      'setup_hash': hash,
      'signature': hex(
        await sign([
          ...desktopDomain('ack'),
          ...canonical({'setup_hash': hash}),
        ]),
      ),
    };
  }
}

/// Per-direction material. Call destroy when a stream is retired.
final class DesktopKeys {
  DesktopKeys(this.key, this.nonce);
  final List<int> key, nonce;
  static Future<DesktopKeys> derive(
    List<int> streamKey,
    Map<String, dynamic> body,
    String direction,
  ) async {
    if (streamKey.length != 32 ||
        !['connector_to_phone', 'phone_to_connector'].contains(direction)) {
      protocolFail('invalid_key');
    }
    final prk = await hmacSha256(await sha256(canonical(body)), streamKey);
    try {
      return DesktopKeys(
        await hkdfExpand(prk, desktopDomain('key/$direction'), 32),
        await hkdfExpand(prk, desktopDomain('nonce/$direction'), 12),
      );
    } finally {
      prk.fillRange(0, prk.length, 0);
    }
  }

  void destroy() {
    key.fillRange(0, key.length, 0);
    nonce.fillRange(0, nonce.length, 0);
  }
}
