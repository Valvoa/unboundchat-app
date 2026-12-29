// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../agent/trace/agent_tool_fault.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'analytics_providers.dart';
import 'analytics_service.dart';
import 'sentry_service.dart';

/// Queues content-free reports without making a tool await I/O.
final class AnalyticsAgentToolFaultSink implements AgentToolFaultSink {
  /// Uses the same consent and admission path as ordinary diagnostics.
  AnalyticsAgentToolFaultSink({
    required AnalyticsService analytics,
    required SentryService sentry,
    Future<SharedPreferences> Function()? preferences,
    DateTime Function()? clock,
  }) : _analytics = analytics,
       _sentry = sentry,
       _preferences = preferences ?? SharedPreferences.getInstance,
       _clock = clock ?? DateTime.now {
    _removeListener = analytics.addConsentListener((enabled, _) {
      if (!enabled) _generation++;
    });
  }

  /// Device-only sampling state; never holds chat or call identifiers.
  static const sentPreferenceKey = 'agent_tool_fault_sentry_day_v1';
  final AnalyticsService _analytics;
  final SentryService _sentry;
  final Future<SharedPreferences> Function() _preferences;
  final DateTime Function() _clock;
  late final void Function() _removeListener;
  Future<void> _pending = Future<void>.value();
  Future<void> _captures = Future<void>.value();
  int _generation = 0;
  bool _disposed = false;

  @override
  void report(AgentToolFault fault) {
    try {
      if (_disposed || !_analytics.isEnabled) return;
      final generation = _generation;
      final occurredAt = _clock().toUtc();
      _pending = _pending.then((_) async {
        try {
          await _analytics.initialize();
          if (!_current(generation)) return;
          await _analytics.recordAgentToolFault(fault, occurredAt: occurredAt);
          if (!_current(generation) || !_sentry.isActive) return;
          final prefs = await _preferences();
          if (!_current(generation)) return;
          final day = _clock().toUtc().toIso8601String().substring(0, 10);
          const version = '2';
          final key =
              '$version|$day|${_analytics.appVersion}|'
              '${fault.toolLabel.value}|${AgentFaultCode.wireValue(fault.faultCode)}';
          final stored = prefs.getStringList(sentPreferenceKey) ?? [];
          final sent = <String>{};
          for (final entry in stored) {
            final parts = entry.split('|');
            final legacy = parts.length == 4;
            if (!legacy && (parts.length != 5 || parts[0] != version)) {
              continue;
            }
            final offset = legacy ? 0 : 1;
            if (parts[offset] != day) continue;
            final tool = AgentToolLabel.wireValue(
              parts[offset + 2],
              legacy: legacy,
            );
            final code = AgentFaultCode.wireValue(parts[offset + 3]);
            sent.add('$version|$day|${parts[offset + 1]}|$tool|$code');
          }
          final sample = sent.add(key);
          if (!sample &&
              stored.length == sent.length &&
              stored.every(sent.contains)) {
            return;
          }
          // Persist before capture: restarting cannot spend the daily sample twice.
          if (!await prefs.setStringList(sentPreferenceKey, sent.toList())) {
            throw StateError('Tool fault sampling state unavailable');
          }
          if (sample && _current(generation)) {
            // A stalled crash transport must not hold the counted telemetry lane.
            final capture = _sentry
                .captureAgentToolFault(fault)
                .then<void>(
                  (_) {},
                  onError: (Object error, StackTrace stack) {
                    AppLogger.instance.event(
                      LogEvents.analyticsSentryCaptureDegraded,
                      fields: {'phase': LogValue.token('tool_fault')},
                      error: error,
                    );
                  },
                );
            _captures = Future.wait([_captures, capture]).then<void>((_) {});
          }
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.analyticsSentryCaptureDegraded,
            fields: {'phase': LogValue.token('tool_fault')},
            error: error,
          );
        }
      });
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.analyticsSentryCaptureDegraded,
        fields: {'phase': LogValue.token('tool_fault_queue')},
        error: error,
      );
    }
  }

  bool _current(int generation) =>
      !_disposed && generation == _generation && _analytics.isEnabled;

  /// Waits for queued local work in tests and during orderly shutdown.
  Future<void> flush() async {
    await _pending;
    await _captures;
  }

  /// Detaches the consent listener when its provider is retired.
  void dispose() {
    _disposed = true;
    _generation++;
    _removeListener();
  }
}

/// Production wiring kept beside the implementation.
final analyticsAgentToolFaultSinkProvider = Provider<AgentToolFaultSink>((ref) {
  final sink = AnalyticsAgentToolFaultSink(
    analytics: ref.watch(analyticsServiceProvider),
    sentry: ref.watch(sentryServiceProvider),
  );
  ref.onDispose(sink.dispose);
  return sink;
});
