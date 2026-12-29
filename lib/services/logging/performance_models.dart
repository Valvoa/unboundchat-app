// SPDX-License-Identifier: MIT
// Data models for performance monitoring.
// These models capture frame timing metrics and configuration
// for detecting UI stutters and jank.

/// Represents timing data for a single rendered frame
class FrameMetric {
  /// Time spent building the widget tree (CPU)
  final Duration buildTime;

  /// Time spent rasterizing the frame (GPU)
  final Duration rasterTime;

  /// Display budget when this frame was captured, including rate changes.
  final double targetFrameTimeMs;

  /// When this frame was captured
  final DateTime timestamp;

  const FrameMetric({
    required this.buildTime,
    required this.rasterTime,
    required this.timestamp,
    this.targetFrameTimeMs = 1000 / 60,
  });

  /// Total frame time (build + raster)
  Duration get totalTime => buildTime + rasterTime;

  /// Total frame time in milliseconds
  double get totalTimeMs =>
      buildTime.inMicroseconds / 1000 + rasterTime.inMicroseconds / 1000;

  /// Build time in milliseconds
  double get buildTimeMs => buildTime.inMicroseconds / 1000;

  /// Raster time in milliseconds
  double get rasterTimeMs => rasterTime.inMicroseconds / 1000;
}

/// Aggregated performance statistics over a time window
class PerformanceStats {
  /// Average frame time in milliseconds
  final double avgFrameTimeMs;

  /// 95th percentile frame time (95% of frames are faster than this)
  final double p95FrameTimeMs;

  /// 99th percentile frame time (99% of frames are faster than this)
  final double p99FrameTimeMs;

  /// Maximum frame time observed
  final double maxFrameTimeMs;

  /// Total number of frames measured
  final int totalFrames;

  /// Frames whose build + raster sum exceeds their display budget
  final int jankCount;

  /// Number of frames exceeding severe threshold (severe jank)
  final int severeJankCount;

  /// Duration of the measurement window
  final Duration windowDuration;

  const PerformanceStats({
    required this.avgFrameTimeMs,
    required this.p95FrameTimeMs,
    required this.p99FrameTimeMs,
    required this.maxFrameTimeMs,
    required this.totalFrames,
    required this.jankCount,
    required this.severeJankCount,
    required this.windowDuration,
  });

  /// Percentage of frames that were janky
  double get jankRate =>
      totalFrames > 0 ? (jankCount / totalFrames) * 100 : 0.0;

  /// Percentage of frames with severe jank
  double get severeJankRate =>
      totalFrames > 0 ? (severeJankCount / totalFrames) * 100 : 0.0;

  /// Returns true if performance is considered good
  /// (less than 5% jank rate and no severe jank)
  bool get isHealthy => jankRate < 5.0 && severeJankCount == 0;

  /// Empty stats for initialization
  static const PerformanceStats empty = PerformanceStats(
    avgFrameTimeMs: 0,
    p95FrameTimeMs: 0,
    p99FrameTimeMs: 0,
    maxFrameTimeMs: 0,
    totalFrames: 0,
    jankCount: 0,
    severeJankCount: 0,
    windowDuration: Duration.zero,
  );
}

/// Configuration for performance monitoring behavior
class PerformanceConfig {
  /// Whether performance monitoring is enabled
  final bool enabled;

  /// Target frame time in milliseconds
  /// 16.67ms for 60fps, 8.33ms for 120fps
  final double targetFrameTimeMs;

  /// Threshold for severe jank (frames slower than this are logged immediately)
  final double severeJankThresholdMs;

  /// How often to log summary statistics (in minutes)
  final int summaryIntervalMinutes;

  /// Whether to log periodic summaries
  final bool logSummaries;

  /// Whether to log severe jank immediately
  final bool logSevereJankImmediately;

  const PerformanceConfig({
    this.enabled = true,
    this.targetFrameTimeMs = 16.67,
    this.severeJankThresholdMs = 50.0,
    this.summaryIntervalMinutes = 5,
    this.logSummaries = true,
    this.logSevereJankImmediately = true,
  });

  /// One display budget for the existing build + raster diagnostic.
  double get jankThresholdMs => targetFrameTimeMs;

  /// Create a copy with modified values
  PerformanceConfig copyWith({
    bool? enabled,
    double? targetFrameTimeMs,
    double? severeJankThresholdMs,
    int? summaryIntervalMinutes,
    bool? logSummaries,
    bool? logSevereJankImmediately,
  }) {
    return PerformanceConfig(
      enabled: enabled ?? this.enabled,
      targetFrameTimeMs: targetFrameTimeMs ?? this.targetFrameTimeMs,
      severeJankThresholdMs:
          severeJankThresholdMs ?? this.severeJankThresholdMs,
      summaryIntervalMinutes:
          summaryIntervalMinutes ?? this.summaryIntervalMinutes,
      logSummaries: logSummaries ?? this.logSummaries,
      logSevereJankImmediately:
          logSevereJankImmediately ?? this.logSevereJankImmediately,
    );
  }
}
