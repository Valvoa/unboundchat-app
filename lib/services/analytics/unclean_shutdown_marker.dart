// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/async/bounded.dart';
import '../logging/app_logger.dart';
import '../logging/log_event.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'process_exit_reasons.dart';

/// The narrow logging surface the marker needs, injectable for tests.
abstract interface class UncleanShutdownMarkerLogger {
  void event(
    LogEvent event, {
    required Map<String, LogValue> fields,
    Object? error,
    StackTrace? stackTrace,
  });
}

/// The production [UncleanShutdownMarkerLogger], writing through [AppLogger].
///
/// The marker takes its logger as a dependency rather than reaching for the
/// singleton so a test can assert what it emitted without a real log file.
final class AppUncleanShutdownMarkerLogger
    implements UncleanShutdownMarkerLogger {
  const AppUncleanShutdownMarkerLogger();

  @override
  void event(
    LogEvent event, {
    required Map<String, LogValue> fields,
    Object? error,
    StackTrace? stackTrace,
  }) {
    AppLogger.instance.event(
      event,
      fields: fields,
      error: error,
      stackTrace: stackTrace,
    );
  }
}

/// Whether a mobile process was last seen in front of the user.
enum UncleanShutdownLifecycle { foreground, background }

/// The deliberately small payload persisted between app launches.
final class UncleanShutdownMarkerState {
  const UncleanShutdownMarkerState({
    required this.cleanlyExited,
    required this.appVersion,
    required this.buildNumber,
    this.lifecycle,
    this.backgroundedAtMs,
    this.lastExitTimestampMs,
    this.processFingerprint,
  });

  final bool cleanlyExited;
  final String appVersion;
  final String buildNumber;

  /// Mobile only; null on desktop and in markers written before tracking.
  final UncleanShutdownLifecycle? lifecycle;

  /// Epoch milliseconds of the last move to the background, mobile only.
  final int? backgroundedAtMs;

  /// Newest Android exit record already logged, so each is logged once.
  final int? lastExitTimestampMs;

  /// Android only; distinguishes another engine from another process.
  final ProcessFingerprint? processFingerprint;
}

/// Persistence boundary for the marker, injectable for deterministic tests.
abstract interface class UncleanShutdownMarkerStorage {
  Future<UncleanShutdownMarkerState?> read();

  Future<void> write(UncleanShutdownMarkerState state);

  Future<void> clear();
}

/// Persists the marker through the preferences instance loaded during startup.
final class SharedPreferencesUncleanShutdownMarkerStorage
    implements UncleanShutdownMarkerStorage {
  SharedPreferencesUncleanShutdownMarkerStorage(SharedPreferences preferences)
    : _preferences = Future.value(preferences);

  SharedPreferencesUncleanShutdownMarkerStorage.load()
    : _preferences = SharedPreferences.getInstance();

  static const _key = 'unclean_shutdown_marker_v1';

  final Future<SharedPreferences> _preferences;

  @override
  Future<void> clear() async {
    final removed = await (await _preferences).remove(_key);
    if (!removed) {
      throw StateError('Unclean shutdown marker removal failed');
    }
  }

  @override
  Future<UncleanShutdownMarkerState?> read() async {
    final encoded = (await _preferences).getString(_key);
    if (encoded == null) return null;

    final decoded = jsonDecode(encoded);
    if (decoded is! Map<String, dynamic> ||
        decoded['cleanlyExited'] is! bool ||
        decoded['appVersion'] is! String ||
        decoded['buildNumber'] is! String) {
      throw const FormatException('Invalid unclean shutdown marker');
    }
    final lifecycle = decoded['lifecycle'];
    final backgroundedAtMs = decoded['backgroundedAtMs'];
    final lastExitTimestampMs = decoded['lastExitTimestampMs'];
    return UncleanShutdownMarkerState(
      cleanlyExited: decoded['cleanlyExited'] as bool,
      appVersion: decoded['appVersion'] as String,
      buildNumber: decoded['buildNumber'] as String,
      lifecycle: UncleanShutdownLifecycle.values
          .where((value) => value.name == lifecycle)
          .firstOrNull,
      backgroundedAtMs: backgroundedAtMs is int ? backgroundedAtMs : null,
      lastExitTimestampMs: lastExitTimestampMs is int
          ? lastExitTimestampMs
          : null,
      processFingerprint: ProcessFingerprint.fromMap(
        decoded['processFingerprint'],
      ),
    );
  }

  @override
  Future<void> write(UncleanShutdownMarkerState state) async {
    final persisted = await (await _preferences).setString(
      _key,
      jsonEncode({
        'cleanlyExited': state.cleanlyExited,
        'appVersion': state.appVersion,
        'buildNumber': state.buildNumber,
        // Absent keys keep the desktop payload byte-identical to v1.
        'lifecycle': ?state.lifecycle?.name,
        'backgroundedAtMs': ?state.backgroundedAtMs,
        'lastExitTimestampMs': ?state.lastExitTimestampMs,
        'processFingerprint': ?state.processFingerprint?.toMap(),
      }),
    );
    if (!persisted) {
      throw StateError('Unclean shutdown marker write failed');
    }
  }
}

/// Records whether the previous process reached an intentional exit path.
///
/// Desktop processes have explicit exit paths, so a marker still set at the
/// next launch means a crash. Android and iOS processes are routinely killed
/// by the OS or the user without any exit callback, so on mobile the marker
/// also records whether the app was in front of the user: only a death in the
/// foreground is reported as degraded, and a background death, an update or a
/// stop the OS records as requested (such as a force stop) is an observation.
final class UncleanShutdownMarker {
  UncleanShutdownMarker({
    required UncleanShutdownMarkerStorage storage,
    UncleanShutdownMarkerLogger logger = const AppUncleanShutdownMarkerLogger(),
    ProcessExitReasonSource? exitReasons,
    DateTime Function() clock = DateTime.now,
    Duration exitReasonTimeout = const Duration(seconds: 2),
  }) : _storage = storage,
       _logger = logger,
       _exitReasons = exitReasons,
       _clock = clock,
       _exitReasonTimeout = exitReasonTimeout;

  static const _mobilePlatforms = {'android', 'ios'};

  final UncleanShutdownMarkerStorage _storage;
  final UncleanShutdownMarkerLogger _logger;
  final ProcessExitReasonSource? _exitReasons;
  final DateTime Function() _clock;
  final Duration _exitReasonTimeout;

  bool _launchRecorded = false;
  bool _launchWritten = false;
  bool _tracksLifecycle = false;
  bool _cleared = false;
  String _appVersion = '';
  String _buildNumber = '';
  UncleanShutdownLifecycle _lifecycle = UncleanShutdownLifecycle.foreground;
  int? _backgroundedAtMs;
  int? _lastExitTimestampMs;
  ProcessFingerprint? _processFingerprint;
  AppLifecycleListener? _lifecycleListener;

  // Every write goes through this chain so a lifecycle transition can never
  // land before the launch read, nor an older state after a newer one.
  Future<void> _writes = Future.value();

  /// Reports the previous marker once, then durably marks this run unclean.
  Future<void> recordLaunch({
    required String appVersion,
    required String buildNumber,
    required String platform,
  }) async {
    if (_launchRecorded) return;
    _launchRecorded = true;
    _tracksLifecycle = _mobilePlatforms.contains(platform);

    UncleanShutdownMarkerState? previous;
    try {
      previous = await _storage.read();
    } catch (error, stackTrace) {
      _logger.event(
        LogEvents.performanceStartupStepFailed,
        fields: {'step': LogValue.token('unclean_shutdown_marker_read')},
        error: error,
        stackTrace: stackTrace,
      );
    }

    _lastExitTimestampMs = previous?.lastExitTimestampMs;
    if (_exitReasons case final ProcessFingerprintSource source
        when platform == 'android') {
      _processFingerprint = await boundedOr<ProcessFingerprint?>(
        source.currentProcessFingerprint(),
        fallback: null,
        within: _exitReasonTimeout,
        onFailure: LogEvents.performanceProcessFingerprintTimedOut,
      );
    }
    final latestExit = await _reportProcessExits();

    if (previous != null && !previous.cleanlyExited) {
      _reportPreviousDeath(
        previous,
        appVersion: appVersion,
        buildNumber: buildNumber,
        platform: platform,
        latestExit: latestExit,
      );
    }

    _appVersion = appVersion;
    _buildNumber = buildNumber;
    _launchWritten = true;
    await _persist('unclean_shutdown_marker_write');
  }

  /// Follows app lifecycle for the rest of the process; mobile callers only.
  void startLifecycleTracking() {
    if (_lifecycleListener != null) return;
    final binding = WidgetsBinding.instance;
    _lifecycleListener = AppLifecycleListener(
      binding: binding,
      onStateChange: (state) => unawaited(recordLifecycleState(state)),
    );
    if (binding.lifecycleState case final initial?) {
      unawaited(recordLifecycleState(initial));
    }
  }

  void dispose() {
    _lifecycleListener?.dispose();
    _lifecycleListener = null;
  }

  /// Records a foreground/background transition; one write per real change.
  ///
  /// `inactive` is deliberately not a transition: it also covers transient
  /// overlays (permission prompts, the notification shade) while the app is
  /// still in front of the user. `detached` means the engine has no host view
  /// (including Android Back), so a later engine launch is not a foreground
  /// death. A crash without that transition leaves the foreground marker.
  Future<void> recordLifecycleState(AppLifecycleState state) async {
    final next = switch (state) {
      AppLifecycleState.resumed => UncleanShutdownLifecycle.foreground,
      AppLifecycleState.paused ||
      AppLifecycleState.hidden ||
      AppLifecycleState.detached => UncleanShutdownLifecycle.background,
      AppLifecycleState.inactive => null,
    };
    if (next == null || next == _lifecycle) return;
    _lifecycle = next;
    _backgroundedAtMs = next == UncleanShutdownLifecycle.background
        ? _clock().millisecondsSinceEpoch
        : null;
    // Before the launch write the new state is folded into that write, so the
    // previous run's marker is never overwritten before it has been read.
    if (!_tracksLifecycle || !_launchWritten) return;
    await _persist('unclean_shutdown_marker_lifecycle_write');
  }

  /// Clears the marker without allowing diagnostics failure to block exit.
  Future<void> clearForCleanExit() {
    _cleared = true;
    return _writes = _writes.then((_) async {
      try {
        await _storage.clear();
      } catch (error, stackTrace) {
        _logger.event(
          LogEvents.performanceStartupStepFailed,
          fields: {'step': LogValue.token('unclean_shutdown_marker_clear')},
          error: error,
          stackTrace: stackTrace,
        );
      }
    });
  }

  /// Enforces marker clearing before a caller-provided telemetry flush.
  Future<void> clearThenFlush(Future<void> Function() flush) async {
    await clearForCleanExit();
    await flush();
  }

  Future<void> _persist(String step) {
    return _writes = _writes.then((_) async {
      if (_cleared) return;
      final background =
          _tracksLifecycle && _lifecycle == UncleanShutdownLifecycle.background;
      try {
        await _storage.write(
          UncleanShutdownMarkerState(
            cleanlyExited: false,
            appVersion: _appVersion,
            buildNumber: _buildNumber,
            lifecycle: _tracksLifecycle ? _lifecycle : null,
            backgroundedAtMs: background ? _backgroundedAtMs : null,
            lastExitTimestampMs: _lastExitTimestampMs,
            processFingerprint: _processFingerprint,
          ),
        );
      } catch (error, stackTrace) {
        _logger.event(
          LogEvents.performanceStartupStepFailed,
          fields: {'step': LogValue.token(step)},
          error: error,
          stackTrace: stackTrace,
        );
      }
    });
  }

  void _reportPreviousDeath(
    UncleanShutdownMarkerState previous, {
    required String appVersion,
    required String buildNumber,
    required String platform,
    required ProcessExitRecord? latestExit,
  }) {
    if (!_tracksLifecycle) {
      _logger.event(
        LogEvents.performanceUncleanShutdownDegraded,
        fields: {
          'previousVersion': LogValue.token(previous.appVersion),
          'previousBuild': LogValue.token(previous.buildNumber),
          'platform': LogValue.token(platform),
        },
      );
      return;
    }

    final versionChanged =
        previous.appVersion != appVersion ||
        previous.buildNumber != buildNumber;
    final state = previous.lifecycle?.name ?? 'unknown';
    final backgrounded =
        previous.lifecycle == UncleanShutdownLifecycle.background;
    // A native crash during Activity teardown can follow `detached`. The OS
    // crash record outranks the lifecycle hint, so Back cannot hide that crash.
    final crashed = isProcessExitCrash(latestExit?.reason);
    // A force stop or swipe from Recents gives no lifecycle callback, so the
    // marker still says foreground; the OS record shows the stop was asked for.
    final stopRequested = isRequestedProcessStop(latestExit?.reason);
    // Back may send only `inactive`, leaving the saved state foreground.
    // Native process identity survives that lost final lifecycle callback.
    // Keep OS crash evidence above this hint, just as for `detached`.
    if (_processFingerprint != null &&
        _processFingerprint == previous.processFingerprint &&
        !crashed) {
      _logger.event(
        LogEvents.performanceEngineRecreatedObserved,
        fields: {
          'state': LogValue.token(state),
          'platform': LogValue.token(platform),
        },
      );
      return;
    }
    // An update always kills the running process; that is not a failure.
    if ((backgrounded && !crashed) || versionChanged || stopRequested) {
      final backgroundedFor = backgrounded
          ? _backgroundedBucket(previous.backgroundedAtMs)
          : null;
      _logger.event(
        LogEvents.performanceProcessDeathObserved,
        fields: {
          'state': LogValue.token(state),
          if (backgroundedFor != null)
            'backgroundedMs': LogValue.elapsed(backgroundedFor),
          'versionChanged': LogValue.flag(versionChanged),
          'previousVersion': LogValue.token(previous.appVersion),
          'previousBuild': LogValue.token(previous.buildNumber),
          'platform': LogValue.token(platform),
          if (latestExit != null)
            'exitReason': LogValue.token(latestExit.reason),
          if (latestExit != null)
            'exitImportance': LogValue.token(latestExit.importance),
        },
      );
      return;
    }

    _logger.event(
      LogEvents.performanceUncleanShutdownDegraded,
      fields: {
        'previousVersion': LogValue.token(previous.appVersion),
        'previousBuild': LogValue.token(previous.buildNumber),
        'platform': LogValue.token(platform),
        'state': LogValue.token(state),
        if (latestExit != null) 'exitReason': LogValue.token(latestExit.reason),
        if (latestExit != null)
          'exitImportance': LogValue.token(latestExit.importance),
      },
    );
  }

  /// Logs each OS-recorded death not yet seen and returns the newest.
  Future<ProcessExitRecord?> _reportProcessExits() async {
    final source = _exitReasons;
    if (source == null) return null;
    List<ProcessExitRecord>? records;
    try {
      records = await source
          .recentSince(_lastExitTimestampMs)
          .timeout(_exitReasonTimeout);
    } catch (error, stackTrace) {
      // A timeout is an unknown outcome: no reason is attached either way.
      _logger.event(
        LogEvents.performanceProcessExitDegraded,
        fields: {'timedOut': LogValue.flag(error is TimeoutException)},
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
    if (records == null || records.isEmpty) return null;

    final nowMs = _clock().millisecondsSinceEpoch;
    for (final record in records.reversed) {
      _logger.event(
        LogEvents.performanceProcessExitObserved,
        fields: {
          'reason': LogValue.token(record.reason),
          'importance': LogValue.token(record.importance),
          'status': LogValue.number(record.status),
          if (record.reason == 'crash_native' || record.reason == 'signaled')
            'signal': LogValue.number(record.status),
          // The native query filters to our main process before projection.
          'process': LogValue.token('main'),
          if (record.pid != null) 'pid': LogValue.number(record.pid!),
          'timestampMs': LogValue.number(record.timestampMs),
          'ageMs': LogValue.elapsed(
            Duration(milliseconds: math.max(0, nowMs - record.timestampMs)),
          ),
          'pssBucket': LogValue.token(processPssBucket(record.pssKb)),
        },
      );
    }
    final newest = records.first;
    _lastExitTimestampMs = math.max(
      newest.timestampMs,
      _lastExitTimestampMs ?? newest.timestampMs,
    );
    return newest;
  }

  /// Floors the time spent in the background to a coarse bucket boundary.
  Duration? _backgroundedBucket(int? backgroundedAtMs) {
    if (backgroundedAtMs == null) return null;
    final elapsedMs = _clock().millisecondsSinceEpoch - backgroundedAtMs;
    if (elapsedMs < 0) return null;
    const bounds = [
      Duration(hours: 24),
      Duration(hours: 6),
      Duration(hours: 1),
      Duration(minutes: 10),
      Duration(minutes: 1),
    ];
    for (final bound in bounds) {
      if (elapsedMs >= bound.inMilliseconds) return bound;
    }
    return Duration.zero;
  }
}
