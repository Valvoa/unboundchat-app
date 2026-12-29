// SPDX-License-Identifier: MIT
/// A wall-time epoch advanced only by elapsed time during one live operation.
/// Protocol timestamps stay in epoch milliseconds; local checks cannot expire
/// a capability because the system clock jumps. Restart reanchors to wall time
/// and checks the original signed expiry, without granting another window.
final class ManualPairingClock {
  ManualPairingClock({int Function()? wallNow, Duration Function()? elapsed})
    : _anchor = (wallNow ?? (() => DateTime.now().millisecondsSinceEpoch))(),
      _elapsed = elapsed ?? _stopwatch() {
    _elapsedAtAnchor = _elapsed();
  }

  final int _anchor;
  final Duration Function() _elapsed;
  late final Duration _elapsedAtAnchor;

  static Duration Function() _stopwatch() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  int now() => _anchor + (_elapsed() - _elapsedAtAnchor).inMilliseconds;
}
