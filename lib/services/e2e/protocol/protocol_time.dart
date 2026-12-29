// SPDX-License-Identifier: MIT
import '../../../core/errors/exceptions.dart';
import '../../logging/log_fields.dart';

/// Matches mailbox authentication: tolerate clock drift, never extend expiry.
const protocolClockSkewToleranceMs = 60000;

/// Carries only a fixed reason and a clock delta through reporting boundaries.
final class ProtocolClockSkewException extends FormatException
    with LoggableError {
  ProtocolClockSkewException(this.clockSkewMs) : super('clock_skew');

  final int clockSkewMs;

  @override
  String get errorCode => AppErrorCode.clockSkew;

  @override
  Map<String, LogValue> get fields => {
    'reason': LogValue.token('clock_skew'),
    'clockSkewMs': LogValue.number(clockSkewMs),
  };
}

/// Peer issue times may lead this clock by one minute. Lifetime and expiry keep
/// their original bounds; a clock ahead can conservatively expire a peer early.
void checkProtocolTime(
  int issued,
  int expires,
  int now, {
  int maxWindowMs = 600000,
  String expiredReason = 'pair_expired',
}) {
  if (expires <= issued || expires - issued > maxWindowMs || now >= expires) {
    throw FormatException(expiredReason);
  }
  if (issued - now > protocolClockSkewToleranceMs) {
    throw ProtocolClockSkewException(issued - now);
  }
}
