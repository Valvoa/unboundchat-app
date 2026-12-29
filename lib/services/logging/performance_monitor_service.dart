// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' show Display, FramePhase;

import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/performance/ui_work_context.dart';

import 'app_logger.dart';
import 'log_events.dart';
import 'log_fields.dart';
import 'performance_models.dart';
import 'performance_settings_provider.dart';

/// Service for monitoring UI performance and detecting jank
///
/// Uses Flutter's SchedulerBinding to capture frame timing data,
/// detects stutters, and logs performance metrics.
class PerformanceMonitorService {
  PerformanceMonitorService({Future<PerformanceConfig> Function()? loadConfig})
    : _loadConfig = loadConfig;

  final Future<PerformanceConfig> Function()? _loadConfig;
  Future<void>? _initialization;
  bool _disposed = false;

  bool _initialized = false;
  bool _collecting = false;
  bool _reportedMissingViewDisplay = false;
  PerformanceConfig _config = const PerformanceConfig();

  // Frame metrics buffer for aggregation
  final List<FrameMetric> _frameBuffer = [];
  static const int _maxBufferSize = 1000;

  // Session statistics
  DateTime? _sessionStart;
  int _totalSessionFrames = 0;
  int _totalSessionJank = 0;
  int _totalSessionSevereJank = 0;
  double _sessionMaxFrameTime = 0;
  double _sessionTotalFrameTimeMs = 0;

  // Timing inputs are capped at 10s per phase. One-ms upper-bound bins
  // retain the entire session distribution with fixed memory and <1ms error.
  final List<int> _sessionFrameHistogram = List<int>.filled(20001, 0);

  // Summary timer
  Timer? _summaryTimer;

  // Resume profiling state
  DateTime? _resumeStartTime;
  final List<FrameMetric> _resumeFrameBuffer = [];
  bool _isResumeProfileActive = false;
  Timer? _resumeProfileTimer;

  /// Initialize the performance monitor
  ///
  /// Should be called after WidgetsFlutterBinding.ensureInitialized()
  Future<void> initialize() => _initialization ??= _initialize();

  Future<void> _initialize() async {
    final loadConfig = _loadConfig;
    if (loadConfig != null) {
      // Failure propagates to the application's independent-services startup
      // reporting owner; never start with defaults after a failed restore.
      final config = await loadConfig();
      if (_disposed) return;
      _config = config;
    }
    if (_disposed) return;

    _sessionStart = DateTime.now();
    _initialized = true;

    _logMonitoringConfig();

    // Detect display refresh rate and adjust target frame time
    _detectRefreshRate();

    // Start listening to frame timings if enabled
    if (_config.enabled) {
      _startMonitoring();
    }

    AppLogger.instance.event(
      LogEvents.performanceMonitorInitializationObserved,
      fields: {
        'targetMs': LogValue.elapsed(_duration(_config.targetFrameTimeMs)),
        'refreshHz': LogValue.number(
          (1000 / _config.targetFrameTimeMs).round(),
        ),
      },
    );
  }

  /// Detect display refresh rate and adjust target frame time
  void _detectRefreshRate() {
    // Use the app view's display, rather than an unrelated first monitor.
    // Read again for each timings batch: adaptive displays can change rate.
    final dispatcher = SchedulerBinding.instance.platformDispatcher;
    final view = dispatcher.views.firstOrNull;
    Display? viewDisplay;
    try {
      viewDisplay = view?.display;
    } on Error catch (error) {
      // A stale display ID can trip the SDK assertion or its null check.
      if (error is! AssertionError && error is! TypeError) rethrow;
      if (!_reportedMissingViewDisplay) {
        _reportedMissingViewDisplay = true;
        AppLogger.instance.event(
          LogEvents.performanceMonitoringObserved,
          fields: {'state': LogValue.token('view_display_missing')},
          localOnly: true,
        );
      }
    }
    final display = viewDisplay ?? dispatcher.displays.firstOrNull;
    final refreshRate = display?.refreshRate;
    if (refreshRate == null || !refreshRate.isFinite || refreshRate <= 0) {
      return;
    }
    final targetMs = 1000 / refreshRate;
    if (_config.targetFrameTimeMs == targetMs) return;
    _config = _config.copyWith(targetFrameTimeMs: targetMs);
    AppLogger.instance.event(
      LogEvents.performanceDisplayRefreshTrace,
      fields: {
        'refreshHz': LogValue.number(refreshRate.round()),
        'targetMs': LogValue.elapsed(_duration(targetMs)),
      },
    );
  }

  /// Start monitoring frame timings
  void _startMonitoring() {
    if (_collecting) return;
    _collecting = true;
    SchedulerBinding.instance.addTimingsCallback(_onFrameTimings);

    // Start periodic summary logging
    if (_config.logSummaries) {
      _summaryTimer?.cancel();
      _summaryTimer = Timer.periodic(
        Duration(minutes: _config.summaryIntervalMinutes),
        (_) => _logPeriodicSummary(),
      );
    }
  }

  /// Stop monitoring frame timings
  void _stopMonitoring() {
    if (_collecting) {
      SchedulerBinding.instance.removeTimingsCallback(_onFrameTimings);
      _collecting = false;
    }
    _summaryTimer?.cancel();
    _summaryTimer = null;
  }

  /// Handle frame timing data from Flutter
  void _onFrameTimings(List<FrameTiming> timings) {
    if (!_config.enabled) return;
    _detectRefreshRate();

    for (final timing in timings) {
      final buildDuration = Duration(
        microseconds: timing.buildDuration.inMicroseconds.clamp(
          0,
          10000000,
        ), // Cap at 10s
      );
      final rasterDuration = Duration(
        microseconds: timing.rasterDuration.inMicroseconds.clamp(0, 10000000),
      );

      final metric = FrameMetric(
        buildTime: buildDuration,
        rasterTime: rasterDuration,
        timestamp: DateTime.now(),
        targetFrameTimeMs: _config.targetFrameTimeMs,
      );

      _processFrame(
        metric,
        timing.timestampInMicroseconds(FramePhase.buildStart),
        timing.timestampInMicroseconds(FramePhase.rasterFinish),
      );
    }
  }

  /// Process a single frame metric
  void _processFrame(FrameMetric metric, int start, int end) {
    _totalSessionFrames++;
    _sessionTotalFrameTimeMs += metric.totalTimeMs;
    _sessionFrameHistogram[metric.totalTimeMs.ceil()]++;

    // Capture frame for resume profiling if active
    if (_isResumeProfileActive) {
      _resumeFrameBuffer.add(metric);
    }

    // Add to buffer (circular)
    if (_frameBuffer.length >= _maxBufferSize) {
      _frameBuffer.removeAt(0);
    }
    _frameBuffer.add(metric);

    // Track max
    if (metric.totalTimeMs > _sessionMaxFrameTime) {
      _sessionMaxFrameTime = metric.totalTimeMs;
    }

    // Count build + raster totals over one budget, including 120 Hz displays.
    final isJank = metric.totalTimeMs > metric.targetFrameTimeMs;
    final isSevereJank = metric.totalTimeMs > _config.severeJankThresholdMs;

    if (isJank) {
      _totalSessionJank++;
    }

    if (isSevereJank) {
      _totalSessionSevereJank++;

      // Log severe jank immediately
      if (_config.logSevereJankImmediately) {
        final budgetMultiplier = metric.totalTimeMs / metric.targetFrameTimeMs;
        AppLogger.instance.event(
          LogEvents.performanceFrameJankDegraded,
          fields: {
            ...UiWorkContext.fields(start: start, end: end),
            'totalMs': LogValue.elapsed(_duration(metric.totalTimeMs)),
            'buildMs': LogValue.elapsed(_duration(metric.buildTimeMs)),
            'rasterMs': LogValue.elapsed(_duration(metric.rasterTimeMs)),
            'budgetRatio': LogValue.ratio(budgetMultiplier),
            'refreshHz': LogValue.number(
              (1000 / metric.targetFrameTimeMs).round(),
            ),
          },
        );
      }
    }
  }

  /// Log periodic performance summary
  void _logPeriodicSummary() {
    if (_frameBuffer.isEmpty) return;

    final stats = calculateStats();

    AppLogger.instance.event(
      LogEvents.performanceFrameSummaryObserved,
      fields: {
        'refreshHz': LogValue.number(
          (1000 / _config.targetFrameTimeMs).round(),
        ),
        'avgMs': LogValue.elapsed(_duration(stats.avgFrameTimeMs)),
        'p95Ms': LogValue.elapsed(_duration(stats.p95FrameTimeMs)),
        'p99Ms': LogValue.elapsed(_duration(stats.p99FrameTimeMs)),
        'maxMs': LogValue.elapsed(_duration(stats.maxFrameTimeMs)),
        'jankCount': LogValue.count(stats.jankCount),
        'frameCount': LogValue.count(stats.totalFrames),
        'jankRatio': LogValue.ratio(stats.jankRate / 100),
        'severeCount': LogValue.count(stats.severeJankCount),
      },
    );

    // Clear buffer after summary
    _frameBuffer.clear();
  }

  /// Calculate statistics from the current buffer
  PerformanceStats calculateStats() {
    if (_frameBuffer.isEmpty) {
      return PerformanceStats.empty;
    }

    final frameTimes = _frameBuffer.map((m) => m.totalTimeMs).toList()..sort();
    final count = frameTimes.length;

    // Calculate percentiles
    final p95Index = (count * 0.95).floor().clamp(0, count - 1);
    final p99Index = (count * 0.99).floor().clamp(0, count - 1);

    // Calculate average
    final avg = frameTimes.reduce((a, b) => a + b) / count;

    // Count jank
    int jankCount = 0;
    int severeJankCount = 0;
    for (final frame in _frameBuffer) {
      if (frame.totalTimeMs > frame.targetFrameTimeMs) jankCount++;
      if (frame.totalTimeMs > _config.severeJankThresholdMs) severeJankCount++;
    }

    // Calculate window duration
    final windowDuration = _frameBuffer.isNotEmpty
        ? _frameBuffer.last.timestamp.difference(_frameBuffer.first.timestamp)
        : Duration.zero;

    return PerformanceStats(
      avgFrameTimeMs: avg,
      p95FrameTimeMs: frameTimes[p95Index],
      p99FrameTimeMs: frameTimes[p99Index],
      maxFrameTimeMs: frameTimes.last, // Already sorted, last is max
      totalFrames: count,
      jankCount: jankCount,
      severeJankCount: severeJankCount,
      windowDuration: windowDuration,
    );
  }

  /// Lifetime counts and exact average, with session percentile estimates
  /// rounded up by less than one millisecond. Independent of summary windows.
  PerformanceStats getSessionStats() {
    final sessionDuration = _sessionStart != null
        ? DateTime.now().difference(_sessionStart!)
        : Duration.zero;

    return PerformanceStats(
      avgFrameTimeMs: _totalSessionFrames == 0
          ? 0
          : _sessionTotalFrameTimeMs / _totalSessionFrames,
      p95FrameTimeMs: _sessionPercentile(0.95),
      p99FrameTimeMs: _sessionPercentile(0.99),
      maxFrameTimeMs: _sessionMaxFrameTime,
      totalFrames: _totalSessionFrames,
      jankCount: _totalSessionJank,
      severeJankCount: _totalSessionSevereJank,
      windowDuration: sessionDuration,
    );
  }

  /// Session percentile estimate, rounded up by less than one millisecond.
  double _sessionPercentile(double percentile) {
    if (_totalSessionFrames == 0) return 0;
    final rank = (_totalSessionFrames * percentile).floor();
    var count = 0;
    for (var ms = 0; ms < _sessionFrameHistogram.length; ms++) {
      count += _sessionFrameHistogram[ms];
      if (count > rank) {
        return ms > _sessionMaxFrameTime ? _sessionMaxFrameTime : ms.toDouble();
      }
    }
    return _sessionMaxFrameTime;
  }

  /// Update configuration
  void updateConfig(PerformanceConfig config) {
    final wasEnabled = _config.enabled;
    // Settings own monitoring options; the display owns the frame budget.
    _config = _initialized
        ? config.copyWith(targetFrameTimeMs: _config.targetFrameTimeMs)
        : config;
    if (!_initialized) return;
    _detectRefreshRate();
    _logMonitoringConfig();

    if (config.enabled && !wasEnabled) {
      _startMonitoring();
    } else if (!config.enabled && wasEnabled) {
      _stopMonitoring();
    }

    // Update summary timer interval if needed
    if (config.enabled && config.logSummaries) {
      _summaryTimer?.cancel();
      _summaryTimer = Timer.periodic(
        Duration(minutes: config.summaryIntervalMinutes),
        (_) => _logPeriodicSummary(),
      );
    } else if (!config.logSummaries) {
      _summaryTimer?.cancel();
      _summaryTimer = null;
    }
  }

  void _logMonitoringConfig() {
    AppLogger.instance.event(
      LogEvents.performanceMonitoringObserved,
      fields: {
        'enabled': LogValue.flag(_config.enabled),
        'thresholdMs': LogValue.elapsed(
          _duration(_config.severeJankThresholdMs),
        ),
        'logSummaries': LogValue.flag(_config.logSummaries),
        'logSevereJankImmediately': LogValue.flag(
          _config.logSevereJankImmediately,
        ),
      },
    );
  }

  /// Get current configuration
  PerformanceConfig get config => _config;

  /// Whether monitoring is currently active
  bool get isMonitoring => _config.enabled && _initialized;

  /// Log session summary (call before app closes)
  void logSessionSummary() {
    if (!_initialized || _sessionStart == null) return;

    final duration = DateTime.now().difference(_sessionStart!);
    AppLogger.instance.event(
      LogEvents.performanceSessionPerformanceObserved,
      fields: {
        'refreshHz': LogValue.number(
          (1000 / _config.targetFrameTimeMs).round(),
        ),
        'durationMs': LogValue.elapsed(duration),
        'avgMs': LogValue.elapsed(_duration(getSessionStats().avgFrameTimeMs)),
        'jankCount': LogValue.count(_totalSessionJank),
        'severeCount': LogValue.count(_totalSessionSevereJank),
      },
    );
  }

  /// Begin profiling frames after app resume
  ///
  /// Captures all frames for 5 seconds, then logs a detailed summary
  /// with worst-frame breakdown to help diagnose resume jank.
  void beginResumeProfile() {
    if (!_initialized || !_config.enabled) return;

    // Cancel any existing resume profile
    _resumeProfileTimer?.cancel();
    _resumeFrameBuffer.clear();
    _resumeStartTime = DateTime.now();
    _isResumeProfileActive = true;

    // Auto-end after 5 seconds
    _resumeProfileTimer = Timer(const Duration(seconds: 5), endResumeProfile);

    AppLogger.instance.event(
      LogEvents.performanceResumeProfileTrace,
      fields: {'state': LogValue.token('started')},
    );
  }

  /// End resume profiling and log results
  void endResumeProfile() {
    if (!_isResumeProfileActive) return;

    _isResumeProfileActive = false;
    _resumeProfileTimer?.cancel();
    _resumeProfileTimer = null;

    if (_resumeFrameBuffer.isEmpty || _resumeStartTime == null) {
      AppLogger.instance.event(
        LogEvents.performanceResumeProfileTrace,
        fields: {'state': LogValue.token('no_frames')},
      );
      _resumeFrameBuffer.clear();
      _resumeStartTime = null;
      return;
    }

    // Calculate stats from resume buffer
    final frameTimes = _resumeFrameBuffer.map((m) => m.totalTimeMs).toList()
      ..sort();
    final count = frameTimes.length;
    final avg = frameTimes.reduce((a, b) => a + b) / count;
    final max = frameTimes.last;
    final windowMs = _resumeFrameBuffer.last.timestamp
        .difference(_resumeStartTime!)
        .inMilliseconds;

    int jankCount = 0;
    int severeCount = 0;
    for (final frame in _resumeFrameBuffer) {
      if (frame.totalTimeMs > frame.targetFrameTimeMs) jankCount++;
      if (frame.totalTimeMs > _config.severeJankThresholdMs) severeCount++;
    }

    AppLogger.instance.event(
      LogEvents.performanceResumeProfileObserved,
      fields: {
        'refreshHz': LogValue.number(
          (1000 / _config.targetFrameTimeMs).round(),
        ),
        'windowMs': LogValue.elapsed(Duration(milliseconds: windowMs)),
        'frameCount': LogValue.count(count),
        'avgMs': LogValue.elapsed(_duration(avg)),
        'maxMs': LogValue.elapsed(_duration(max)),
        'jankCount': LogValue.count(jankCount),
        'severeCount': LogValue.count(severeCount),
      },
    );

    // Log top 3 worst frames with build/raster breakdown
    final sorted = List<FrameMetric>.from(_resumeFrameBuffer)
      ..sort((a, b) => b.totalTimeMs.compareTo(a.totalTimeMs));

    final worstCount = sorted.length < 3 ? sorted.length : 3;
    for (int i = 0; i < worstCount; i++) {
      final frame = sorted[i];
      // Only log frames that are actually janky
      if (frame.totalTimeMs <= frame.targetFrameTimeMs) continue;

      final offsetMs = frame.timestamp
          .difference(_resumeStartTime!)
          .inMilliseconds;
      AppLogger.instance.event(
        LogEvents.performanceResumeWorstFrameObserved,
        fields: {
          'rank': LogValue.count(i + 1),
          'refreshHz': LogValue.number(
            (1000 / frame.targetFrameTimeMs).round(),
          ),
          'totalMs': LogValue.elapsed(_duration(frame.totalTimeMs)),
          'buildMs': LogValue.elapsed(_duration(frame.buildTimeMs)),
          'rasterMs': LogValue.elapsed(_duration(frame.rasterTimeMs)),
          'offsetMs': LogValue.elapsed(Duration(milliseconds: offsetMs)),
        },
      );
    }

    _resumeFrameBuffer.clear();
    _resumeStartTime = null;
  }

  static Duration _duration(double milliseconds) => Duration(
    microseconds: (milliseconds * Duration.microsecondsPerMillisecond).round(),
  );

  /// Dispose the service
  void dispose() {
    _disposed = true;
    _resumeProfileTimer?.cancel();
    _resumeProfileTimer = null;
    if (_initialized) {
      logSessionSummary();
      _stopMonitoring();
    }
    _frameBuffer.clear();
    _resumeFrameBuffer.clear();
    _initialized = false;
  }
}

/// Provider for [PerformanceMonitorService]. Single instance per
/// container; tears down via the service's own dispose() registered
/// here so frame-timing callbacks unwind cleanly.
final performanceMonitorServiceProvider = Provider<PerformanceMonitorService>((
  ref,
) {
  final settings = ref.read(performanceSettingsProvider.notifier);
  final service = PerformanceMonitorService(
    loadConfig: () async {
      await settings.loaded;
      if (!ref.mounted) return const PerformanceConfig(enabled: false);
      return ref.read(performanceSettingsProvider).toConfig();
    },
  );
  ref.listen(performanceSettingsProvider, (_, next) {
    service.updateConfig(next.toConfig());
  });
  ref.onDispose(service.dispose);
  return service;
});
