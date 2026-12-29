// SPDX-License-Identifier: MIT
import '../logging/app_logger.dart';
import '../logging/log_event.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'sync_log.dart';

/// Observable lifecycle of the revision-conflict circuit breaker.
enum SyncConflictBreakerState {
  /// Scheduled cycles are allowed normally.
  closed,

  /// Scheduled cycles are refused until the active cooldown expires.
  open,

  /// One post-cooldown scheduled cycle is allowed to test recovery.
  halfOpen,
}

/// Process-lifetime guard against repeated revision-conflict sync cycles.
class SyncConflictCircuitBreaker {
  SyncConflictCircuitBreaker({
    DateTime Function()? now,
    void Function(LogEvent event)? eventObserver,
  }) : _now = now ?? DateTime.now,
       _eventObserver = eventObserver;

  static const int conflictLimitPerCycle = 10;
  static const int consecutiveConflictCycleLimit = 3;
  static const Duration initialCooldown = Duration(minutes: 5);
  static const Duration maximumCooldown = Duration(minutes: 60);

  final DateTime Function() _now;
  final void Function(LogEvent event)? _eventObserver;

  SyncConflictBreakerState _state = SyncConflictBreakerState.closed;
  int _consecutiveConflictCycles = 0;
  Duration _nextCooldown = initialCooldown;
  Duration? _activeCooldown;
  DateTime? _cooldownUntil;

  /// Current breaker lifecycle state.
  SyncConflictBreakerState get state => _state;

  /// Number of adjacent completed cycles that observed a conflict.
  int get consecutiveConflictCycles => _consecutiveConflictCycles;

  /// Cooldown that the next open or re-open will apply.
  Duration get nextCooldown => _nextCooldown;

  /// Cooldown selected for the current open episode.
  Duration? get activeCooldown => _activeCooldown;

  /// Wall-clock deadline for the current open episode.
  DateTime? get cooldownUntil => _cooldownUntil;

  /// Whether an automatic scheduler trigger may begin a sync cycle.
  bool canStartAutomaticSync() {
    if (_state == SyncConflictBreakerState.closed) return true;
    if (_state == SyncConflictBreakerState.halfOpen) return true;

    final cooldownUntil = _cooldownUntil;
    if (cooldownUntil == null || _now().isBefore(cooldownUntil)) return false;

    _state = SyncConflictBreakerState.halfOpen;
    _emitTrace();
    return true;
  }

  /// Records the conflict summary returned by one completed sync attempt.
  void recordCycle({
    required bool success,
    required int conflictCount,
    String? runId,
  }) {
    if (conflictCount <= 0) {
      _consecutiveConflictCycles = 0;
      if (success && _state != SyncConflictBreakerState.closed) {
        _close(runId: runId);
      }
      return;
    }

    _consecutiveConflictCycles++;
    final shouldOpen =
        conflictCount >= conflictLimitPerCycle ||
        _consecutiveConflictCycles >= consecutiveConflictCycleLimit;
    if (_state == SyncConflictBreakerState.halfOpen ||
        (_state == SyncConflictBreakerState.closed && shouldOpen)) {
      _open(conflictCount: conflictCount, runId: runId);
    }
  }

  void _open({required int conflictCount, String? runId}) {
    final cooldown = _nextCooldown;
    _state = SyncConflictBreakerState.open;
    _activeCooldown = cooldown;
    _cooldownUntil = _now().add(cooldown);
    final doubledMinutes = cooldown.inMinutes * 2;
    _nextCooldown = Duration(
      minutes: doubledMinutes.clamp(
        initialCooldown.inMinutes,
        maximumCooldown.inMinutes,
      ),
    );

    AppLogger.instance.event(
      LogEvents.syncConflictBreakerDegraded,
      fields: {
        'conflictCount': LogValue.count(conflictCount),
        'consecutiveCycleCount': LogValue.count(_consecutiveConflictCycles),
        'cooldownSeconds': LogValue.count(cooldown.inSeconds),
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
      },
    );
    _eventObserver?.call(LogEvents.syncConflictBreakerDegraded);
    _emitTrace(runId: runId);
  }

  void _close({String? runId}) {
    _state = SyncConflictBreakerState.closed;
    _activeCooldown = null;
    _cooldownUntil = null;
    _nextCooldown = initialCooldown;
    _emitTrace(runId: runId);
  }

  void _emitTrace({String? runId}) {
    AppLogger.instance.event(
      LogEvents.syncConflictBreakerTrace,
      fields: {
        'state': LogValue.token(_state.name),
        if (runId != null) 'runRef': LogValue.ref(SyncLog.runRef(runId)),
      },
    );
    _eventObserver?.call(LogEvents.syncConflictBreakerTrace);
  }
}
