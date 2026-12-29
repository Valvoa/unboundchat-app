// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'boot_pairing_diagnostics.dart';

import '../../core/errors/exceptions.dart';
import '../e2e/device_key_store.dart';
import '../e2e/protocol/protocol.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Only the frozen relay codes may enter diagnostics or a pairing failure.
enum BootAdmissionFailure {
  disabled(AppErrorCode.guestAdmissionDisabled),
  invalid(AppErrorCode.bootProofInvalid),
  replayed(AppErrorCode.bootProofReplayed),
  networkQuota(AppErrorCode.guestQuotaNetwork),
  deviceQuota(AppErrorCode.guestQuotaDevice),
  globalQuota(AppErrorCode.guestQuotaGlobal);

  const BootAdmissionFailure(this.code);
  final String code;

  static BootAdmissionFailure? fromCode(Object? code) {
    for (final failure in values) {
      if (failure.code == code) return failure;
    }
    return null;
  }
}

enum BootAdmissionReason {
  keyLoad('key_load'),
  signing('signing'),
  invalidDestination('invalid_destination'),
  invalidNonce('invalid_nonce'),
  invalidHeader('invalid_header'),
  identityUnavailable('identity_unavailable'),
  relayRejected('relay_rejected');

  const BootAdmissionReason(this.token);
  final String token;
}

/// An allowlisted relay refusal with no response text or admission material.
final class BootAdmissionException with LoggableError implements Exception {
  const BootAdmissionException(
    this.failure, {
    this.reason = BootAdmissionReason.relayRejected,
  });
  final BootAdmissionReason reason;
  @override
  Map<String, LogValue> get fields => {'reason': LogValue.token(reason.token)};
  final BootAdmissionFailure failure;
  @override
  String get errorCode => failure.code;
  @override
  String toString() => errorCode;
}

/// Partition device authority, independent of every per-binding pairing key.
/// The caller pins the trusted mailbox origin; redirects never receive proofs.
final class BootAdmission {
  BootAdmission({
    required this.keys,
    required this.origin,
    int Function()? now,
    List<int> Function()? nonce,
    this.requireCurrent,
    this.relayNow,
  }) : _now = now ?? (() => DateTime.now().millisecondsSinceEpoch),
       _nonce = nonce ?? (() => randomBytes(16));

  final int? Function(String url)? relayNow;
  final DeviceKeyStore keys;
  final Uri origin;
  final int Function() _now;
  final List<int> Function() _nonce;
  final void Function()? requireCurrent;

  Future<String> proof(String url, List<int> body) =>
      BootPairingDiagnostics.run('admission', () => _proof(url, body));

  Future<String> _proof(String url, List<int> body) async {
    final diagnostics = BootPairingDiagnostics.current!;
    var reason = BootAdmissionReason.identityUnavailable;
    var clockSource = 'device';
    AppLogger.instance.event(
      LogEvents.apiBootAdmissionStarted,
      fields: diagnostics.fields,
    );
    try {
      requireCurrent?.call();
      reason = BootAdmissionReason.invalidDestination;
      final destination = Uri.parse(url);
      if (destination.scheme != 'https' ||
          destination.origin != origin.replace(scheme: 'https').origin ||
          destination.path != '/e2e/v1' ||
          destination.userInfo.isNotEmpty ||
          destination.hasFragment) {
        throw BootAdmissionException(
          BootAdmissionFailure.invalid,
          reason: reason,
        );
      }
      reason = BootAdmissionReason.keyLoad;
      final public = await keys.loadOrCreate();
      reason = BootAdmissionReason.invalidNonce;
      final random = _nonce();
      if (random.length != 16) {
        throw BootAdmissionException(
          BootAdmissionFailure.invalid,
          reason: reason,
        );
      }
      final trustedNow = relayNow?.call(url);
      clockSource = trustedNow == null ? 'device' : 'relay';
      final deviceNow = _now();
      diagnostics.clockSource = clockSource;
      diagnostics.clockSkewBucket = trustedNow == null
          ? 'unknown'
          : switch ((trustedNow - deviceNow).abs()) {
              <= 60000 => 'within_60s',
              <= 300000 => 'within_5m',
              _ => 'over_5m',
            };
      final unsigned = {
        'v': 1,
        'method': 'POST',
        'url': url,
        'body_sha256': hex(await sha256(body)),
        'admission_key': hex(public.signingKey.bytes),
        'time': trustedNow ?? deviceNow,
        'nonce': hex(random),
      };
      reason = BootAdmissionReason.signing;
      final signature = await keys.sign([
        ...domain('boot-admission'),
        ...canonical(unsigned),
      ]);
      reason = BootAdmissionReason.identityUnavailable;
      requireCurrent?.call();
      reason = BootAdmissionReason.invalidHeader;
      final header = base64UrlEncode(
        canonical({...unsigned, 'signature': hex(signature.bytes)}),
      ).replaceAll('=', '');
      if (header.length > 4096) {
        throw BootAdmissionException(
          BootAdmissionFailure.invalid,
          reason: reason,
        );
      }
      AppLogger.instance.event(
        LogEvents.apiBootAdmissionOk,
        fields: {
          ...diagnostics.fields,
          'clockSource': LogValue.token(clockSource),
        },
      );
      return header;
    } on Object catch (error) {
      diagnostics.retain(error, reason.token);
      // The enclosing mailbox/manual boundary owns the terminal failure.
      if (diagnostics.owner == 'admission') {
        AppLogger.instance.event(
          LogEvents.apiBootAdmissionFailed,
          fields: {
            ...diagnostics.fields,
            'reason': LogValue.token(reason.token),
            'clockSource': LogValue.token(clockSource),
            'causeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              error is LoggableError
                  ? error.errorCode
                  : AppErrorCode.bootProofInvalid,
            ),
          },
        );
      }
      rethrow;
    }
  }
}
