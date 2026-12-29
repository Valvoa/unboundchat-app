// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Service for managing debug/testing Pro access.
///
/// This provides a way to enable Pro features locally for testing purposes
/// without needing a real subscription or Supabase promo access.
///
/// Activated by tapping the app version 5 times in Settings in debug builds.
/// Grants 7-day Pro access stored in SharedPreferences.
///
/// This service fails closed outside debug builds. The optional [enabled]
/// constructor argument is only a test seam for asserting both build modes.
class DebugProService {
  DebugProService({bool? enabled}) : _enabled = kDebugMode && (enabled ?? true);

  static const String _expiresAtKey = 'debug_pro_expires_at';
  static const String _tapCountKey = 'debug_pro_tap_count';
  static const String _lastTapKey = 'debug_pro_last_tap';

  static const int _requiredTaps = 5;
  static const int _tapTimeoutSeconds = 2;
  static const int _proAccessDays = 7;

  final bool _enabled;

  SharedPreferences? _prefs;

  Future<SharedPreferences> get _preferences async {
    _prefs ??= await SharedPreferences.getInstance();
    return _prefs!;
  }

  /// Check if debug Pro access is currently active.
  Future<bool> hasDebugPro() async {
    if (!_enabled) return false;
    final expiresAt = await getDebugProExpiration();
    if (expiresAt == null) return false;
    return DateTime.now().isBefore(expiresAt);
  }

  /// Get the expiration date of debug Pro access.
  /// Returns null if no debug Pro is set.
  Future<DateTime?> getDebugProExpiration() async {
    if (!_enabled) return null;
    final prefs = await _preferences;
    final expiresAtMs = prefs.getInt(_expiresAtKey);
    if (expiresAtMs == null) return null;
    return DateTime.fromMillisecondsSinceEpoch(expiresAtMs);
  }

  /// Grant 7-day Pro access.
  Future<void> grantDebugPro() async {
    _ensureEnabled();
    final prefs = await _preferences;
    final expiresAt = DateTime.now().add(const Duration(days: _proAccessDays));
    await prefs.setInt(_expiresAtKey, expiresAt.millisecondsSinceEpoch);
    // Reset tap counter
    await prefs.remove(_tapCountKey);
    await prefs.remove(_lastTapKey);
  }

  /// Clear debug Pro access.
  Future<void> clearDebugPro() async {
    final prefs = await _preferences;
    await prefs.remove(_expiresAtKey);
    await prefs.remove(_tapCountKey);
    await prefs.remove(_lastTapKey);
  }

  /// Handle a tap on the version tile.
  ///
  /// Returns a [VersionTapResult] indicating:
  /// - [VersionTapResult.proGranted] if Pro was just activated
  /// - [VersionTapResult.tapsRemaining] with count if more taps needed
  /// - [VersionTapResult.alreadyActive] if debug Pro is already active
  Future<VersionTapResult> handleVersionTap() async {
    _ensureEnabled();
    // Check if already active
    if (await hasDebugPro()) {
      return VersionTapResult.alreadyActive();
    }

    final prefs = await _preferences;
    final now = DateTime.now();

    // Get current tap count and last tap time
    final tapCount = prefs.getInt(_tapCountKey) ?? 0;
    final lastTapMs = prefs.getInt(_lastTapKey);

    int newTapCount;

    if (lastTapMs != null) {
      final lastTap = DateTime.fromMillisecondsSinceEpoch(lastTapMs);
      final secondsSinceLastTap = now.difference(lastTap).inSeconds;

      // Reset if too much time passed
      if (secondsSinceLastTap > _tapTimeoutSeconds) {
        newTapCount = 1;
      } else {
        newTapCount = tapCount + 1;
      }
    } else {
      newTapCount = 1;
    }

    // Save the new state
    await prefs.setInt(_tapCountKey, newTapCount);
    await prefs.setInt(_lastTapKey, now.millisecondsSinceEpoch);

    // Check if we've reached the required taps
    if (newTapCount >= _requiredTaps) {
      await grantDebugPro();
      return VersionTapResult.proGranted();
    }

    return VersionTapResult.tapsRemaining(_requiredTaps - newTapCount);
  }

  /// Get remaining days of debug Pro access.
  /// Returns null if no active debug Pro.
  Future<int?> getRemainingDays() async {
    if (!_enabled) return null;
    final expiresAt = await getDebugProExpiration();
    if (expiresAt == null) return null;
    if (DateTime.now().isAfter(expiresAt)) return null;
    return expiresAt.difference(DateTime.now()).inDays;
  }

  void _ensureEnabled() {
    if (!_enabled) {
      throw StateError('Debug Pro is unavailable outside debug builds');
    }
  }
}

/// Result of tapping the version tile.
sealed class VersionTapResult {
  const VersionTapResult();

  factory VersionTapResult.proGranted() = ProGrantedResult;
  factory VersionTapResult.tapsRemaining(int count) = TapsRemainingResult;
  factory VersionTapResult.alreadyActive() = AlreadyActiveResult;
}

/// Pro access was just granted.
class ProGrantedResult extends VersionTapResult {
  const ProGrantedResult();
}

/// More taps are needed to activate Pro.
class TapsRemainingResult extends VersionTapResult {
  final int remaining;
  const TapsRemainingResult(this.remaining);
}

/// Debug Pro is already active.
class AlreadyActiveResult extends VersionTapResult {
  const AlreadyActiveResult();
}
