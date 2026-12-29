// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:cryptography/cryptography.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'cloud_grant_failure.dart';

/// Cloud rights are independent of Pro's local features and of content keys.
enum CloudPlan { free, personal, family, legacyPro }

enum CloudPhase { active, grace, download, free }

enum _GrantCheck { encoding, key, signature, claims, device, revoked }

/// A signature-checked grant. Constructed only by [CloudGrantVerifier].
final class ServiceGrant {
  ServiceGrant._(this._claims, this.plan, this.phase);
  final Map<String, dynamic> _claims;
  final CloudPlan plan;
  final CloudPhase phase;

  String get familyId => _claims['family_id'] as String;
  String get memberId => _claims['member_id'] as String;
  String get deviceKey => _claims['device_key'] as String;
  int get version => _claims['grant_version'] as int;
  DateTime get expiresAt => DateTime.fromMillisecondsSinceEpoch(
    (_claims['exp'] as int) * 1000,
    isUtc: true,
  );
  Map<String, dynamic> get limits =>
      Map.unmodifiable(_claims['limits'] as Map<String, dynamic>);
}

/// Device revocation and family version come from current service authority.
/// A locally cached version is useful for display, never relay enforcement.
final class CloudGrantAuthority {
  const CloudGrantAuthority({
    required this.version,
    required this.memberActive,
    required this.deviceActive,
  });
  final int version;
  final bool memberActive;
  final bool deviceActive;
}

String cloudBase64(List<int> bytes) =>
    base64UrlEncode(bytes).replaceAll('=', '');

List<int> cloudDecode64(String value) {
  if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(value)) {
    throw const FormatException('Invalid Cloud encoding');
  }
  final bytes = base64Url.decode(base64Url.normalize(value));
  if (cloudBase64(bytes) != value) {
    throw const FormatException('Invalid Cloud encoding');
  }
  return bytes;
}

/// Mirrors relay/src/grants/service-grant.ts; shared vectors pin both readers.
final class CloudGrantVerifier {
  CloudGrantVerifier({required Map<String, String> keys})
    : _keys = Map.unmodifiable(keys);
  final Map<String, String> _keys;

  Future<ServiceGrant> verify(
    String token, {
    required String deviceKey,
    required DateTime now,
    required Future<CloudGrantAuthority> Function(ServiceGrant) authority,
  }) => _verify(token, deviceKey: deviceKey, now: now, authority: authority);

  /// Display/cache validation only. Relay admission still requires live
  /// revocation authority through [verify]; cached claims cannot supply it.
  Future<ServiceGrant> verifyForDisplay(
    String token, {
    required String deviceKey,
    required DateTime now,
  }) => _verify(token, deviceKey: deviceKey, now: now);

  Future<ServiceGrant> _verify(
    String token, {
    required String deviceKey,
    required DateTime now,
    Future<CloudGrantAuthority> Function(ServiceGrant)? authority,
  }) async {
    final watch = Stopwatch()..start();
    var check = _GrantCheck.encoding;
    AppLogger.instance.event(LogEvents.subscriptionCloudVerifyStarted);
    try {
      if (token.length > 4096) throw const FormatException();
      final parts = token.split('.');
      if (parts.length != 3) throw const FormatException();
      final header =
          jsonDecode(utf8.decode(cloudDecode64(parts[0])))
              as Map<String, dynamic>;
      check = _GrantCheck.key;
      final names = header.keys.toList()..sort();
      if (names.join(',') != 'alg,kid,typ' ||
          header['alg'] != 'EdDSA' ||
          header['typ'] != 'UBC-GRANT' ||
          !_keys.containsKey(header['kid'])) {
        throw const FormatException();
      }
      final key = cloudDecode64(_keys[header['kid']]!);
      final signature = cloudDecode64(parts[2]);
      if (key.length != 32 || signature.length != 64) {
        throw const FormatException();
      }
      check = _GrantCheck.signature;
      if (!await Ed25519().verify(
        utf8.encode('${parts[0]}.${parts[1]}'),
        signature: Signature(
          signature,
          publicKey: SimplePublicKey(key, type: KeyPairType.ed25519),
        ),
      )) {
        throw const FormatException();
      }
      check = _GrantCheck.claims;
      final claims =
          jsonDecode(utf8.decode(cloudDecode64(parts[1])))
              as Map<String, dynamic>;
      final grant = _validate(claims, now.millisecondsSinceEpoch ~/ 1000);
      check = _GrantCheck.device;
      if (grant.deviceKey != deviceKey) throw const FormatException();
      check = _GrantCheck.revoked;
      if (authority != null) {
        final current = await authority(grant);
        if (current.version != grant.version ||
            !current.memberActive ||
            !current.deviceActive) {
          throw const FormatException();
        }
      }
      AppLogger.instance.event(
        LogEvents.subscriptionCloudVerifyOk,
        fields: {
          'plan': LogValue.name(grant.plan),
          'state': LogValue.name(grant.phase),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      return grant;
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.subscriptionCloudVerifyFailed,
        fields: {
          ...asyncFailureFields(
            error,
            source: 'cloud',
            operation: 'verify',
            category: 'subscription',
          ),
          'check': LogValue.name(check),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      // Decoder/platform exceptions may echo the grant or key. Drop the cause.
      throw const CloudGrantVerificationFailure();
    }
  }

  ServiceGrant _validate(Map<String, dynamic> g, int now) {
    final plan = switch (g['plan']) {
      'free' => CloudPlan.free,
      'personal' => CloudPlan.personal,
      'family' => CloudPlan.family,
      'legacy_pro' => CloudPlan.legacyPro,
      _ => throw const FormatException(),
    };
    final phase = CloudPhase.values.firstWhere((p) => p.name == g['phase']);
    final uuid = RegExp(r'^[0-9a-f-]{36}$');
    if (g['v'] != 1 ||
        g['iss'] != 'unboundchat' ||
        g['aud'] != 'unbound-cloud' ||
        ![
          g['family_id'],
          g['member_id'],
        ].every((id) => id is String && uuid.hasMatch(id)) ||
        cloudDecode64(g['device_key'] as String).length != 32 ||
        !['iat', 'exp', 'grant_version', 'paid_until', 'download_until'].every(
          (k) => g[k] is int && (g[k] as int).abs() <= 9007199254740991,
        ) ||
        (g['grant_version'] as int) < 1 ||
        (g['iat'] as int) > now ||
        (g['exp'] as int) <= now ||
        (g['exp'] as int) <= (g['iat'] as int) ||
        (g['exp'] as int) - (g['iat'] as int) > 900 ||
        (g['paid_until'] as int) < 0 ||
        (g['download_until'] as int) < 0) {
      throw const FormatException();
    }
    final paid = phase == CloudPhase.active || phase == CloudPhase.grace;
    final archived = paid || phase == CloudPhase.download;
    final expected = {
      'storage_bytes': archived ? 50000000000 : 268435456,
      'history_days': archived ? 365 : 7,
      'devices': paid ? 10 : 2,
      'servers': paid ? 5 : 1,
      'members': plan == CloudPlan.family || plan == CloudPlan.legacyPro
          ? 6
          : 1,
      'full_history': archived,
      'offline_alerts': paid,
      'paid_writes': paid,
    };
    final limits = g['limits'] as Map<String, dynamic>;
    if ((plan == CloudPlan.free && phase != CloudPhase.free) ||
        expected.entries.any((e) => limits[e.key] != e.value)) {
      throw const FormatException();
    }
    return ServiceGrant._(g, plan, phase);
  }
}
