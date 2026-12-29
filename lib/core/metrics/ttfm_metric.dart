// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';

/// Local time-to-first-message metric (P111).
///
/// Measures the fresh-install journey — first launch → first message sent →
/// first visible token — entirely on-device. Durations only; no message
/// content, no upload. Every mark is a one-shot: once a value is persisted
/// it never changes, so the numbers always describe the true first run.
///
/// Upgraders are excluded: [markFirstLaunch] refuses to start the clock when
/// onboarding is already completed, and the send/token marks are no-ops
/// without a recorded launch.
class TtfmMetric {
  TtfmMetric._();

  static const String firstLaunchKey = 'ttfm_first_launch_ms';
  static const String firstSendKey = 'ttfm_first_send_ms';
  static const String firstTokenKey = 'ttfm_first_token_ms';
  static const String _onboardingCompletedKey = 'onboarding_completed';

  // In-memory latches so the hot paths (per-chunk, per-send) don't hit
  // SharedPreferences after the first call of a session.
  static bool _sendMarked = false;
  static bool _tokenMarked = false;

  /// Start the clock at process entry of a fresh install. [launchedAt]
  /// should be captured synchronously at the top of `main()` so later
  /// initialization work doesn't skew the baseline.
  static Future<void> markFirstLaunch(DateTime launchedAt) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.containsKey(firstLaunchKey)) return;
      // Existing install upgrading into a TTFM-aware build: never start
      // the clock — a later "first" message would produce a bogus number.
      if (prefs.getBool(_onboardingCompletedKey) ?? false) return;
      await prefs.setInt(firstLaunchKey, launchedAt.millisecondsSinceEpoch);
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.performanceTtfmMarkTrace,
        fields: {
          'mark': LogValue.token('first_launch'),
          'state': LogValue.token('failed'),
        },
        error: e,
      );
    }
  }

  /// Record the first user message ever persisted. Call after the message
  /// row is written (pre-network), fire-and-forget.
  static Future<void> markFirstMessageSent() async {
    if (_sendMarked) return;
    _sendMarked = true;
    await _markOnce(firstSendKey, 'first message sent');
  }

  /// Record the first visible streamed content. Call on the first
  /// non-empty content chunk, fire-and-forget.
  static Future<void> markFirstToken() async {
    if (_tokenMarked) return;
    _tokenMarked = true;
    await _markOnce(firstTokenKey, 'first token received');
  }

  static Future<void> _markOnce(String key, String label) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.containsKey(key)) return;
      final launchMs = prefs.getInt(firstLaunchKey);
      if (launchMs == null) return; // upgrader or launch mark failed
      final elapsed = DateTime.now().millisecondsSinceEpoch - launchMs;
      if (elapsed < 0) return;
      await prefs.setInt(key, elapsed);
      AppLogger.instance.event(
        LogEvents.performanceTtfmMarkOk,
        fields: {
          'mark': LogValue.token(label),
          'elapsedMs': LogValue.elapsed(Duration(milliseconds: elapsed)),
        },
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.performanceTtfmMarkTrace,
        fields: {
          'mark': LogValue.token(label),
          'state': LogValue.token('failed'),
        },
        error: e,
      );
    }
  }

  /// Read the recorded durations (for diagnostics/tests).
  static Future<({int? sendMs, int? tokenMs})> read() async {
    final prefs = await SharedPreferences.getInstance();
    return (
      sendMs: prefs.getInt(firstSendKey),
      tokenMs: prefs.getInt(firstTokenKey),
    );
  }
}
