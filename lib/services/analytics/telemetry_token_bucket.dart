// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Device-scoped admission control for remote telemetry.
///
/// State is stored directly in raw [SharedPreferences], deliberately outside
/// account-partitioned preferences, so switching accounts cannot refill it.
final class TelemetryTokenBucket {
  TelemetryTokenBucket({
    required SharedPreferences preferences,
    DateTime Function()? clock,
    void Function(String message)? localDebugSink,
    int capacity = 60,
    double refillTokensPerHour = 15,
  }) : _preferences = preferences,
       _clock = clock ?? DateTime.now,
       _localDebugSink = localDebugSink,
       _capacity = capacity,
       _refillTokensPerMillisecond =
           refillTokensPerHour / Duration.millisecondsPerHour;

  static const String statePreferenceKey = 'telemetry_bucket_state';
  static const int _consumptionsPerWrite = 10;
  static const Duration _maximumDirtyAge = Duration(seconds: 60);

  final SharedPreferences _preferences;
  final DateTime Function() _clock;
  final void Function(String message)? _localDebugSink;
  final int _capacity;
  final double _refillTokensPerMillisecond;

  double _tokens = 0;
  int _lastRefillEpochMs = 0;
  int _lastWriteEpochMs = 0;
  int _consumedSinceWrite = 0;
  bool _initialized = false;
  bool _emptyEpisodeLogged = false;

  Future<void> initialize() async {
    if (_initialized) return;

    final nowEpochMs = _clock().millisecondsSinceEpoch;
    final stored = _decodeState(_preferences.getString(statePreferenceKey));
    if (stored == null) {
      _tokens = _capacity.toDouble();
      _lastRefillEpochMs = nowEpochMs;
      _lastWriteEpochMs = nowEpochMs;
      await _writeState();
    } else {
      _tokens = stored.tokens.clamp(0, _capacity).toDouble();
      _lastRefillEpochMs = stored.lastRefillEpochMs;
      _lastWriteEpochMs = nowEpochMs;
      if (_lastRefillEpochMs > nowEpochMs) {
        _lastRefillEpochMs = nowEpochMs;
        await _writeState();
      }
    }
    _initialized = true;
  }

  /// Consume one token, lazily refilling from elapsed wall-clock time.
  /// Ordinary events set [preserveFailureReserve] to leave the last sixth of
  /// capacity available for errors; errors still obey the same total limit.
  ///
  /// A false result means the caller must drop the telemetry record rather
  /// than buffer it. The local notice is emitted once until a later refill
  /// admits another record.
  Future<bool> tryConsume({bool preserveFailureReserve = false}) async {
    if (!_initialized) {
      await initialize();
    }

    final nowEpochMs = _clock().millisecondsSinceEpoch;
    _refill(nowEpochMs);
    // Ordinary warnings cannot spend the last sixth of the existing budget.
    // Failures use that reserve under the same capacity and refill ceiling.
    final reserve = preserveFailureReserve ? _capacity ~/ 6 : 0;
    if (_tokens + 1e-9 < 1 + reserve) {
      if (!_emptyEpisodeLogged) {
        _emptyEpisodeLogged = true;
        _localDebugSink?.call(
          'TelemetryTokenBucket: empty; dropping remote telemetry '
          '(logged once per empty-bucket episode)',
        );
      }
      await _writeIfDue(nowEpochMs);
      return false;
    }

    _tokens = (_tokens - 1).clamp(0, _capacity).toDouble();
    _consumedSinceWrite += 1;
    _emptyEpisodeLogged = false;
    await _writeIfDue(nowEpochMs);
    return true;
  }

  void _refill(int nowEpochMs) {
    if (_lastRefillEpochMs > nowEpochMs) {
      _lastRefillEpochMs = nowEpochMs;
      return;
    }
    final elapsedMs = nowEpochMs - _lastRefillEpochMs;
    if (elapsedMs <= 0) return;
    _tokens = (_tokens + elapsedMs * _refillTokensPerMillisecond)
        .clamp(0, _capacity)
        .toDouble();
    _lastRefillEpochMs = nowEpochMs;
  }

  Future<void> _writeIfDue(int nowEpochMs) async {
    if (_consumedSinceWrite < _consumptionsPerWrite &&
        nowEpochMs - _lastWriteEpochMs < _maximumDirtyAge.inMilliseconds) {
      return;
    }
    await _writeState();
    _lastWriteEpochMs = nowEpochMs;
    _consumedSinceWrite = 0;
  }

  Future<void> _writeState() async {
    await _preferences.setString(
      statePreferenceKey,
      jsonEncode({'tokens': _tokens, 'lastRefillEpochMs': _lastRefillEpochMs}),
    );
  }

  static ({double tokens, int lastRefillEpochMs})? _decodeState(
    String? encoded,
  ) {
    if (encoded == null) return null;
    final match = RegExp(
      r'^\{"tokens":(-?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?),'
      r'"lastRefillEpochMs":([0-9]+)\}$',
    ).firstMatch(encoded);
    if (match == null) return null;
    final tokens = double.tryParse(match.group(1)!);
    final lastRefillEpochMs = int.tryParse(match.group(2)!);
    if (tokens == null ||
        !tokens.isFinite ||
        lastRefillEpochMs == null ||
        lastRefillEpochMs < 0) {
      return null;
    }
    return (tokens: tokens, lastRefillEpochMs: lastRefillEpochMs);
  }

  double get tokensForTesting => _tokens;
  int get lastRefillEpochMsForTesting => _lastRefillEpochMs;
}
