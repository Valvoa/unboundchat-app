// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:math' as math;

import 'protocol/protocol.dart';
import 'add_code_diagnostics.dart';

/// A restored operation without an in-process elapsed-time witness can only
/// reconcile. Wall time, reconnects and relay time cannot renew positive consent.
final class AddCodeDeadline {
  AddCodeDeadline._(
    this._expires,
    this._budget,
    this.wallNow,
    this._monotonicNow,
  ) : _wallStarted = wallNow(),
      _monotonicStarted = _monotonicNow(),
      _remainingCeiling = _budget,
      _elapsedLimit = _budget;

  int _expires;
  int get expires {
    checkWitness();
    return _expires;
  }

  final int _budget, _wallStarted, _monotonicStarted;
  final int Function() _monotonicNow;
  int _remainingCeiling;
  int _elapsedLimit;
  int _minimumClockOffset = 0;
  bool _uncertain = false;
  final int Function() wallNow;
  static final _live = <String, AddCodeDeadline>{};
  static final _losses = StreamController<AddCodeDeadline>.broadcast();

  /// Wake the existing single-reader reconciler; this is never consent evidence.
  static Stream<AddCodeDeadline> get losses => _losses.stream;

  static void checkAll() {
    for (final deadline in _live.values) {
      deadline.checkWitness();
    }
  }

  /// Detachment destroys the witness regardless of whether clocks diverged.
  static void invalidateAll() {
    for (final deadline in _live.values) {
      deadline._lose('detached');
    }
  }

  /// Retain the cached refusal to grant fresh consent for this operation, while
  /// stopping lifecycle diagnostics for an already verified final outcome.
  void complete() {
    _uncertain = true;
    _remainingCeiling = 0;
  }

  void _lose(String bucket) {
    if (_uncertain) return;
    _uncertain = true;
    if (_budget == 0 || _remainingCeiling <= 0) return;
    addCodeEvent(
      AddCodeOperation.reconcile,
      'consent_witness_lost',
      error: const FormatException('recovery_blocked'),
      count: 1,
      remaining: Duration.zero,
      outcome: bucket,
    );
    _losses.add(this);
  }

  static final _clock = Stopwatch()..start();

  static AddCodeDeadline create(
    String operation,
    int issued,
    int expires,
    int Function() now, {
    int Function()? monotonicNow,
  }) {
    checkProtocolTime(issued, expires, now());
    final deadline = _live.putIfAbsent(
      operation,
      () => AddCodeDeadline._(
        expires,
        (expires - now()).clamp(0, 600000),
        now,
        monotonicNow ?? (() => _clock.elapsedMilliseconds),
      ),
    );
    return deadline._cap(expires);
  }

  static AddCodeDeadline recover(
    String operation,
    int expires,
    int Function() now,
  ) =>
      (_live[operation] ??
              AddCodeDeadline._(
                expires,
                0,
                now,
                () => _clock.elapsedMilliseconds,
              ))
          ._cap(expires);

  AddCodeDeadline _cap(int expires) {
    if (expires < _expires) _expires = expires;
    checkWitness();
    return this;
  }

  /// A visibility change alone says nothing about process suspension. Read both
  /// clocks from their original anchors so repeated small losses accumulate.
  /// A backward jump resets only the drift baseline, never the consent budget,
  /// so it cannot conceal a subsequent suspension or forward wall jump.
  void checkWitness() {
    final elapsed = _monotonicNow() - _monotonicStarted;
    final wall = wallNow();
    final offset = wall - _wallStarted - elapsed;
    _minimumClockOffset = math.min(_minimumClockOffset, offset);
    final drift = offset - _minimumClockOffset;
    if (drift > 5000) {
      _lose(drift <= 30000 ? 'drift_5_30s' : 'drift_over_30s');
    }
    // Charge every tighter wall/offer bound to the original monotonic clock.
    // A rollback cannot freeze or refund time already charged to consent.
    final previous = _remainingCeiling;
    _elapsedLimit = math.min(
      _elapsedLimit,
      math.min(_expires - _wallStarted, elapsed + _expires - wall),
    );
    _remainingCeiling = (_elapsedLimit - elapsed).clamp(0, 600000);
    if (!_uncertain && previous > 0 && _remainingCeiling == 0) {
      addCodeEvent(
        AddCodeOperation.reconcile,
        'consent_deadline_elapsed',
        error: TimeoutException('add_code_consent_expired'),
        remaining: Duration.zero,
      );
      _losses.add(this);
    }
  }

  bool get witnessLost {
    checkWitness();
    return _uncertain || _budget == 0;
  }

  /// Losing consent evidence forbids approval but does not itself expire the
  /// remote offer. Only observed wall expiry or a known elapsed budget does.
  bool get expired {
    checkWitness();
    return wallNow() >= _expires ||
        _budget > 0 && _monotonicNow() - _monotonicStarted >= _elapsedLimit;
  }

  Duration get remaining {
    checkWitness();
    return Duration(milliseconds: _uncertain ? 0 : _remainingCeiling);
  }

  void requireLive() {
    if (remaining <= Duration.zero) protocolFail('pair_expired');
  }
}
