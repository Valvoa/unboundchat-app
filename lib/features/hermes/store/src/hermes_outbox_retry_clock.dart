// SPDX-License-Identifier: MIT
import '../../../../core/database/database.dart';

/// Process-local elapsed evidence, initialized from persisted ages on restart.
///
/// The database owner is process-local. Replacing a repository around that
/// same live owner must not discard elapsed evidence. A reopened owner starts
/// fresh and is seeded from persisted wall timestamps, preserving startup
/// retry decisions.
final class HermesOutboxRetryClock {
  HermesOutboxRetryClock._({Duration Function()? elapsed}) {
    if (elapsed != null) {
      _elapsed = elapsed;
    } else {
      final watch = Stopwatch()..start();
      _elapsed = () => watch.elapsed;
    }
  }

  static final _clocks = Expando<HermesOutboxRetryClock>();

  /// The clock shared by every repository on the live database [owner].
  static HermesOutboxRetryClock of(AppDatabase owner) =>
      _clocks[owner] ??= HermesOutboxRetryClock._();

  /// Replaces the elapsed source of [owner] before any attempt is remembered.
  static void installForTesting(
    AppDatabase owner,
    Duration Function() elapsed,
  ) {
    if (_clocks[owner]?._attempts.isNotEmpty ?? false) {
      throw StateError('outbox_clock_already_started');
    }
    _clocks[owner] = HermesOutboxRetryClock._(elapsed: elapsed);
  }

  late final Duration Function() _elapsed;
  final _attempts = <int, _AttemptTime>{};
  final _delays = <int, ({int wallSeconds, Duration due})>{};

  Duration get elapsed => _elapsed();

  int get attemptCount => _attempts.length;

  bool hasAttempt(int id) => _attempts.containsKey(id);

  Duration? remaining(
    int id,
    int bindingId,
    DateTime? first,
    DateTime? last,
    Duration window,
  ) {
    final witness = _attempts[id];
    if (witness == null ||
        witness.bindingId != bindingId ||
        witness.first != _seconds(first) ||
        witness.last != _seconds(last)) {
      return null;
    }
    final started = witness.started;
    if (started == null) return null;
    final age = elapsed - started;
    return elapsed < witness.claimed ? null : window - age;
  }

  void claimed({
    required int id,
    required int bindingId,
    required DateTime first,
    required DateTime last,
    required bool previouslyAttempted,
    required Duration at,
  }) {
    final previous = _attempts[id];
    _attempts[id] = _AttemptTime(
      bindingId,
      _seconds(first)!,
      _seconds(last)!,
      previouslyAttempted ? previous!.started : at,
      last,
      at,
    );
  }

  /// Records an attempt restored from persisted wall timestamps.
  ///
  /// A null [started] records contradictory evidence that never authorizes an
  /// automatic retry.
  void restored({
    required int id,
    required int bindingId,
    required DateTime? first,
    required DateTime? last,
    required Duration? started,
    required DateTime wallAnchor,
    required Duration at,
  }) {
    _attempts[id] = _AttemptTime(
      bindingId,
      _seconds(first),
      _seconds(last),
      started,
      wallAnchor,
      at,
    );
  }

  /// The wall time of [id]'s anchor advanced by elapsed time since its claim.
  DateTime? anchoredWallNow(int id) {
    final witness = _attempts[id];
    if (witness == null) return null;
    return witness.wallAnchor.add(elapsed - witness.claimed);
  }

  void forget(int id) => _attempts.remove(id);

  ({int wallSeconds, Duration due})? backoff(int id) => _delays[id];

  void rememberBackoff(
    int id, {
    required int wallSeconds,
    required Duration due,
  }) {
    _delays[id] = (wallSeconds: wallSeconds, due: due);
  }

  void clearBackoff(int id) => _delays.remove(id);

  /// Drops attempt and backoff evidence for rows outside [live].
  void retainOnly(Set<int> live) {
    _attempts.removeWhere((id, _) => !live.contains(id));
    _delays.removeWhere((id, _) => !live.contains(id));
  }

  static int? _seconds(DateTime? value) =>
      value == null ? null : value.millisecondsSinceEpoch ~/ 1000;
}

final class _AttemptTime {
  _AttemptTime(
    this.bindingId,
    this.first,
    this.last,
    this.started,
    this.wallAnchor,
    this.claimed,
  );

  final int bindingId;
  final int? first;
  final int? last;
  final Duration? started;
  final Duration claimed;
  final DateTime wallAnchor;
}
