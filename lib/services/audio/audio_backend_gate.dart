// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/async/bounded.dart';
import '../logging/app_logger.dart';
import '../logging/failure_diagnosis.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Asks the native runner whether GStreamer can build `playbin` here.
///
/// Returns `false` when GStreamer works but `playbin` cannot be built, and
/// throws when the probe itself cannot answer.
typedef AudioBackendProbe = Future<bool> Function();

/// Why audio is off for this session.
enum AudioBackendUnavailableReason {
  /// GStreamer answered, but cannot build `playbin`.
  playbinMissing,

  /// The probe could not answer: no channel, no library, or no reply in time.
  probeFailed,
}

/// Decides, once per session, whether an `audioplayers` player may be built.
///
/// On Linux the `audioplayers` plugin throws a C++ exception through a GLib
/// callback when GStreamer cannot build `playbin`, which aborts the whole app
/// and never reaches Dart. Every Linux player construction must therefore ask
/// this gate first. Other platforms are always available.
///
/// The answer fails closed: a probe that cannot answer means no players. It
/// holds for this session only and is never persisted, so a fixed host is
/// picked up on the next start. The single `ui.audio_backend.degraded` event
/// per session is owned here.
class AudioBackendGate {
  AudioBackendGate({AudioBackendProbe? probe, bool? isLinux})
    : _probe = probe ?? _probeDesktopRunner,
      _isLinux = isLinux ?? Platform.isLinux;

  static const _desktop = MethodChannel('com.marko.unboundchat/desktop');

  // The first probe may wait for GStreamer's registry scan on the runner's
  // main thread. A missed deadline is unknown, so it fails closed.
  static const _probeBudget = Duration(seconds: 10);

  final AudioBackendProbe _probe;
  final bool _isLinux;
  Future<bool>? _answer;

  /// Whether this session may build an `audioplayers` player.
  Future<bool> isAvailable() => _answer ??= _resolve();

  Future<bool> _resolve() async {
    if (!_isLinux) return true;
    final stopwatch = Stopwatch()..start();
    try {
      final playbin = await bounded(
        _probe(),
        within: _probeBudget,
        onTimeout: LogEvents.uiAudioBackendUnavailable,
        reportError: (error, elapsed) => _reportUnavailable(
          AudioBackendUnavailableReason.probeFailed,
          elapsed,
          error: error,
        ),
      );
      if (playbin) return true;
      _reportUnavailable(
        AudioBackendUnavailableReason.playbinMissing,
        stopwatch.elapsed,
      );
      return false;
      // log-hygiene: ignore bounded's reportError above logs this probe failure
    } catch (_) {
      return false;
    }
  }

  static Future<bool> _probeDesktopRunner() async =>
      await _desktop.invokeMethod<bool>('audioBackendAvailable') ??
      (throw StateError('audioBackendAvailable returned no answer'));

  void _reportUnavailable(
    AudioBackendUnavailableReason reason,
    Duration elapsed, {
    Object? error,
  }) {
    AppLogger.instance.event(
      LogEvents.uiAudioBackendUnavailable,
      fields: {
        'reason': LogValue.token(switch (reason) {
          AudioBackendUnavailableReason.playbinMissing => 'playbin_missing',
          AudioBackendUnavailableReason.probeFailed => 'probe_failed',
        }),
        if (error != null) 'errorRuntimeType': LogValue.errorType(error),
        if (error != null)
          'stage': LogValue.token(switch (error) {
            PlatformException(message: 'library_missing') => 'library_missing',
            PlatformException(message: 'symbol_missing') => 'symbol_missing',
            PlatformException(message: 'init_failed') => 'init_failed',
            MissingPluginException() => 'channel_missing',
            _ when failureIsTimedOut(error) => 'timed_out',
            _ => 'unknown',
          }),
        'elapsedMs': LogValue.elapsed(elapsed),
      },
    );
  }
}

/// The session's single audio-backend gate.
final audioBackendGateProvider = Provider<AudioBackendGate>(
  (ref) => AudioBackendGate(),
);
