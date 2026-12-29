// SPDX-License-Identifier: MIT
import '../../../core/errors/exceptions.dart';
import 'protocol_time.dart';

/// Wire errors are untrusted text. Only these fixed reasons reach logs.
String mailboxAuthReason(Object? value) => switch (value) {
  'unauthenticated' => 'unauthenticated',
  'forbidden' => 'forbidden',
  'invalid_shape' => 'invalid_shape',
  'invalid_encoding' => 'invalid_encoding',
  'invalid_signature' => 'invalid_signature',
  'unsupported_version' => 'unsupported_version',
  'stale_epoch' => 'stale_epoch',
  'downgrade_refused' => 'downgrade_refused',
  'limit_exceeded' => 'limit_exceeded',
  'invalid_envelope' => 'invalid_envelope',
  'quota_exceeded' => 'quota_exceeded',
  'temporarily_unavailable' => 'temporarily_unavailable',
  'registry_unavailable' => 'registry_unavailable',
  'device_not_member' => 'device_not_member',
  'provisioning_expired' => 'provisioning_expired',
  'provisional_connector_required' => 'provisional_connector_required',
  'binding_mismatch' => 'binding_mismatch',
  'provider_invalid' => 'provider_invalid',
  'challenge_expired' => 'challenge_expired',
  'challenge_mismatch' => 'challenge_mismatch',
  'challenge_replayed' => 'challenge_replayed',
  'signature_invalid' => 'signature_invalid',
  'membership_changed' => 'membership_changed',
  'account_proof_required' => 'account_proof_required',
  'account_rejected' => 'account_rejected',
  'origin_mismatch' => 'origin_mismatch',
  'endpoint_mismatch' => 'endpoint_mismatch',
  'challenge_clock_skew' => 'challenge_clock_skew',
  'challenge_lifetime_invalid' => 'challenge_lifetime_invalid',
  'session_lifetime_invalid' => 'session_lifetime_invalid',
  _ => 'mailbox_auth_rejected',
};

/// Carries a stable category plus sanitized relay/close detail through runtime.
final class MailboxAuthException extends FormatException with LoggableError {
  /// Sanitizes peer text before retaining any diagnostic detail.
  MailboxAuthException(
    Object? reason, {
    Object? relayCode,
    this.closeCode,
    this.clockSkewMs,
  }) : reason = mailboxAuthReason(reason),
       relayCode = relayCode == null ? null : mailboxAuthReason(relayCode),
       super(mailboxAuthReason(reason));

  /// A fixed check name that may safely enter support exports.
  final String reason;

  /// The peer error code after the same fixed allowlist.
  final String? relayCode;

  /// The peer close status when admission ended without a reply.
  final int? closeCode;

  /// Server issue time minus the local sample, for a rejected clock gap.
  final int? clockSkewMs;

  @override
  String get errorCode => AppErrorCode.hermesMailboxAuthRejected;
}

/// TLS authenticates the time source, while the relay owns nonce expiry.
/// Bound clock skew without requiring two machines to agree to a millisecond.
void checkMailboxChallengeTime(int issued, int expires, int now) {
  if (expires <= issued || expires - issued > 60000) {
    throw MailboxAuthException('challenge_lifetime_invalid');
  }
  if ((issued - now).abs() > protocolClockSkewToleranceMs) {
    throw MailboxAuthException(
      'challenge_clock_skew',
      clockSkewMs: issued - now,
    );
  }
  if (expires <= now) {
    throw MailboxAuthException('challenge_expired');
  }
}

/// Expiry for a blob proof created at [now] (relay time domain).
///
/// The relay refuses proofs more than 60 s ahead of its own clock. Integer
/// relay time and the local monotonic clock tick in different phases, so a
/// full `now + 60000` can land 1 ms beyond that cap; keep 1 ms of headroom.
int blobProofDeadline(int now, int sessionExpires) {
  final deadline = now + 60000 - 1;
  return deadline < sessionExpires ? deadline : sessionExpires;
}

/// Connection-local relay time. Wall-clock changes cannot extend this session.
/// This also keeps blob proofs in the relay's time domain after authentication.
final class MailboxAuthClock {
  /// Anchors elapsed time to an already validated TLS challenge.
  MailboxAuthClock(this.issued, this.challengeExpires)
    : _elapsed = Stopwatch()..start();

  /// The server-time floor used throughout this connection.
  final int issued;

  /// The original nonce window also bounds session admission.
  final int challengeExpires;
  final Stopwatch _elapsed;

  /// A monotonic server-time estimate that belongs only to this socket.
  int get now => issued + _elapsed.elapsedMilliseconds;

  /// Caps local use even if the peer claims a later deadline.
  int sessionDeadline(int expires) {
    // Authentication must finish within the original challenge window. Its
    // server session can start later than issued, but lasts at most ten minutes.
    if (now >= challengeExpires ||
        expires <= now ||
        expires > challengeExpires + 600000) {
      throw MailboxAuthException('session_lifetime_invalid');
    }
    // Retire locally by ten minutes from challenge issuance, conservatively.
    return expires < issued + 600000 ? expires : issued + 600000;
  }
}
