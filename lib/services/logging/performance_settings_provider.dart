// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'performance_models.dart';

/// Settings state for performance monitoring
class PerformanceSettings {
  /// Master toggle for performance monitoring
  final bool enabled;

  /// Threshold for severe jank (frames slower than this are logged immediately)
  final double severeJankThresholdMs;

  /// Whether to log periodic summaries
  final bool logSummaries;

  /// Whether to log severe jank immediately
  final bool logSevereJankImmediately;

  const PerformanceSettings({
    this.enabled = true, // Enabled by default for data capture
    this.severeJankThresholdMs = 50.0,
    this.logSummaries = true,
    this.logSevereJankImmediately = true,
  });

  PerformanceSettings copyWith({
    bool? enabled,
    double? severeJankThresholdMs,
    bool? logSummaries,
    bool? logSevereJankImmediately,
  }) {
    return PerformanceSettings(
      enabled: enabled ?? this.enabled,
      severeJankThresholdMs:
          severeJankThresholdMs ?? this.severeJankThresholdMs,
      logSummaries: logSummaries ?? this.logSummaries,
      logSevereJankImmediately:
          logSevereJankImmediately ?? this.logSevereJankImmediately,
    );
  }

  /// Convert to PerformanceConfig for the monitor service
  PerformanceConfig toConfig({double targetFrameTimeMs = 16.67}) {
    return PerformanceConfig(
      enabled: enabled,
      targetFrameTimeMs: targetFrameTimeMs,
      severeJankThresholdMs: severeJankThresholdMs,
      logSummaries: logSummaries,
      logSevereJankImmediately: logSevereJankImmediately,
    );
  }
}

/// Notifier for performance monitoring settings
class PerformanceSettingsNotifier extends Notifier<PerformanceSettings> {
  static const _enabledKey = 'perf_enabled';
  static const _severeJankThresholdKey = 'perf_severe_jank_threshold';
  static const _logSummariesKey = 'perf_log_summaries';
  static const _logSevereJankKey = 'perf_log_severe_jank';

  /// Initial preference restoration, joined by monitor startup.
  late Future<void> loaded;

  @override
  PerformanceSettings build() {
    loaded = _loadSettings();
    return const PerformanceSettings();
  }

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    if (!ref.mounted) return;

    final enabled = prefs.getBool(_enabledKey) ?? true;
    final severeJankThresholdMs =
        prefs.getDouble(_severeJankThresholdKey) ?? 50.0;
    final logSummaries = prefs.getBool(_logSummariesKey) ?? true;
    final logSevereJankImmediately = prefs.getBool(_logSevereJankKey) ?? true;

    state = PerformanceSettings(
      enabled: enabled,
      severeJankThresholdMs: severeJankThresholdMs,
      logSummaries: logSummaries,
      logSevereJankImmediately: logSevereJankImmediately,
    );
  }

  Future<void> setEnabled(bool enabled) async {
    state = state.copyWith(enabled: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_enabledKey, enabled);
  }

  Future<void> setSevereJankThreshold(double thresholdMs) async {
    state = state.copyWith(severeJankThresholdMs: thresholdMs);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_severeJankThresholdKey, thresholdMs);
  }

  Future<void> setLogSummaries(bool enabled) async {
    state = state.copyWith(logSummaries: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_logSummariesKey, enabled);
  }

  Future<void> setLogSevereJankImmediately(bool enabled) async {
    state = state.copyWith(logSevereJankImmediately: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_logSevereJankKey, enabled);
  }
}

/// Provider for performance monitoring settings
final performanceSettingsProvider =
    NotifierProvider<PerformanceSettingsNotifier, PerformanceSettings>(
      PerformanceSettingsNotifier.new,
    );
