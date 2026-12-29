// SPDX-License-Identifier: MIT
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Installation-wide UTC limits, persisted across process restarts. Only fixed
/// counter names and integer counts enter these preferences.
class AgentCounterBudget {
  AgentCounterBudget(this.clock);
  final DateTime Function() clock;
  Future<void> _tail = Future.value();

  Future<bool> claim(String name, {int limit = 1, DateTime? claimedAt}) =>
      _serialize('claim', () async {
        final prefs = await SharedPreferences.getInstance();
        final day = (claimedAt ?? clock()).toUtc().toIso8601String().substring(
          0,
          10,
        );
        final key = 'analytics_agent_counter_$name';
        final saved = prefs.getString(key)?.split(':');
        final count = saved != null && saved.length == 2 && saved[0] == day
            ? int.tryParse(saved[1]) ?? 0
            : 0;
        if (count >= limit) return false;
        if (!await prefs.setString(key, '$day:${count + 1}')) {
          throw StateError('Counter budget persistence unavailable');
        }
        return true;
      });

  /// Undo only this UTC day's claim; a late failure cannot erase tomorrow's.
  Future<void> release(String name, {required DateTime claimedAt}) =>
      _serialize('release', () async {
        final prefs = await SharedPreferences.getInstance();
        final day = claimedAt.toUtc().toIso8601String().substring(0, 10);
        final key = 'analytics_agent_counter_$name';
        final saved = prefs.getString(key)?.split(':');
        if (saved == null || saved.length != 2 || saved[0] != day) return;
        final count = int.tryParse(saved[1]) ?? 0;
        if (count < 1) return;
        final persisted = count == 1
            ? await prefs.remove(key)
            : await prefs.setString(key, '$day:${count - 1}');
        if (!persisted) {
          throw StateError('Counter budget persistence unavailable');
        }
      });

  Future<T> _serialize<T>(String operation, Future<T> Function() action) {
    final result = _tail.then((_) => action());
    // The caller owns diagnostics; a rejected claim must not poison the queue.
    _tail = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          LogEvents.analyticsEngagementRpcDegraded,
          fields: asyncFailureFields(
            error,
            source: 'agent_counter_budget',
            operation: operation,
            category: 'analytics',
          ),
        );
      },
    );
    return result;
  }
}
