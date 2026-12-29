// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The bounded set of one-shot triggers that survive a failed transport.
const agentFunnelMilestones = {
  'onboarding_choice',
  'hermes_pair_started',
  'hermes_paired',
  'hermes_first_message',
};

/// Serializes installation-local milestone persistence and retries.
/// Only fixed milestone names and their bounded dimensions are persisted.
final class AgentFunnelPending {
  AgentFunnelPending({
    required this.enabled,
    required this.send,
    required this.report,
  });

  static const dimensionKey = 'analytics_agent_funnel_dimensions';
  final Map<String, String> _dimensions = {};

  Map<String, dynamic>? extraFor(String name) {
    final value = _dimensions[name];
    return value == null
        ? null
        : {name == 'onboarding_choice' ? 'choice' : 'mechanism': value};
  }

  static const pendingKey = 'analytics_agent_funnel_pending';
  static const reachedKey = 'analytics_agent_funnel_reached';
  final bool Function() enabled;
  final Future<bool> Function(String) send;
  final void Function(Object) report;
  final Set<String> reached = {};
  final Set<String> _pending = {};
  Future<void> _tail = Future.value();
  int _revision = 0;
  bool flushing = false;

  Future<void> _serialize(Future<void> Function() action) {
    final work = _tail.then((_) => action()).catchError((Object error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.analyticsAsyncOperationTimedOut
            : LogEvents.analyticsAsyncOperationDegraded,
        fields: asyncFailureFields(
          error,
          source: 'agent_funnel_pending',
          operation: 'serialize',
          category: 'analytics',
        ),
      );

      report(error);
    });
    _tail = work;
    return work;
  }

  /// Loads only known values; consent denial drops old triggers.
  Future<void> initialize() => _serialize(() async {
    final prefs = await SharedPreferences.getInstance();
    for (final entry in prefs.getStringList(dimensionKey) ?? <String>[]) {
      final parts = entry.split(':');
      if (parts.length == 2 && validAgentDimension(parts[0], parts[1])) {
        _dimensions[parts[0]] = parts[1];
      }
    }
    reached.addAll(
      (prefs.getStringList(reachedKey) ?? []).where(
        agentFunnelMilestones.contains,
      ),
    );
    if (!enabled()) {
      _pending.clear();
      _dimensions.clear();
      await prefs.remove(dimensionKey);
      await prefs.remove(pendingKey);
      await prefs.remove('analytics_hermes_pair_baseline');
      return;
    }
    _pending.addAll(
      (prefs.getStringList(pendingKey) ?? []).where(
        agentFunnelMilestones.contains,
      ),
    );
    await _flush(prefs);
  });

  /// Persists before attempting transport; repeated triggers keep one entry.
  Future<void> record(String name, {String? dimension}) {
    if (!enabled() || !agentFunnelMilestones.contains(name)) {
      return Future.value();
    }
    final revision = _revision;
    return _serialize(() async {
      if (!enabled() || revision != _revision || reached.contains(name)) return;
      if (dimension != null && validAgentDimension(name, dimension)) {
        _dimensions.putIfAbsent(name, () => dimension);
      }
      _pending.add(name);
      final prefs = await SharedPreferences.getInstance();
      if (!enabled() || revision != _revision) return;
      if (!await prefs.setStringList(dimensionKey, [
        for (final entry in _dimensions.entries) '${entry.key}:${entry.value}',
      ])) {
        throw StateError('Milestone dimension persistence unavailable');
      }
      if (!await prefs.setStringList(pendingKey, _pending.toList())) {
        throw StateError('Agent milestone persistence unavailable');
      }
      await _flush(prefs);
    });
  }

  /// Retries after another RPC has shown that transport is available.
  Future<void> retry() => _serialize(() async {
    if (enabled() && _pending.isNotEmpty) {
      await _flush(await SharedPreferences.getInstance());
    }
  });

  Future<void> _flush(SharedPreferences prefs) async {
    flushing = true;
    final revision = _revision;
    try {
      for (final name in List.of(_pending)) {
        if (!enabled() || revision != _revision) return;
        if (name == 'hermes_paired' &&
            !reached.contains('hermes_pair_started')) {
          continue;
        }
        if (!reached.contains(name)) {
          if (!await send(name)) {
            continue;
          }
          if (!enabled() || revision != _revision) return;
          reached.add(name);
          if (!await prefs.setStringList(reachedKey, reached.toList())) {
            throw StateError('Agent milestone acknowledgement unavailable');
          }
        }
        _pending.remove(name);
        if (!await prefs.setStringList(pendingKey, _pending.toList())) {
          throw StateError('Agent milestone settlement unavailable');
        }
      }
    } finally {
      flushing = false;
    }
  }

  /// Invalidates in-flight writes before joining their persisted removal.
  Future<void> withdraw() {
    _revision++;
    _pending.clear();
    _dimensions.clear();
    return _serialize(() async {
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.remove(pendingKey)) {
        throw StateError('Agent milestone withdrawal unavailable');
      }
      await prefs.remove(dimensionKey);
      await prefs.remove('analytics_hermes_pair_baseline');
    });
  }
}

/// Only these small dimensions can be persisted or transported.
bool validAgentDimension(String name, String value) => switch (name) {
  'onboarding_choice' => {
    'chat',
    'connect',
    'cloud',
    'api_key',
    'skip',
  }.contains(value),
  'hermes_pair_started' || 'hermes_paired' => {
    'manual_hosted',
    'invite',
    'byoc',
    'simple',
    'add_code',
  }.contains(value),
  _ => false,
};
