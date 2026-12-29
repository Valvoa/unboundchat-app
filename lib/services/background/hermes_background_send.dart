// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/errors/exceptions.dart';
import '../logging/failure_diagnosis.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Owns the pre-commit OS wake reservation and joins duplicate wake requests.
/// The transport and its SQLite attempt fences remain the sole send owner.
final class HermesBackgroundSend {
  HermesBackgroundSend({required this.schedule, AppLogger? logger})
    : _logger = logger ?? AppLogger.instance;

  final AppLogger _logger;

  final Future<void> Function() schedule;
  int _admissions = 0;
  Future<bool>? _running;

  Future<T> accept<T>(Future<T> Function() commit) async {
    final release = await reserve();
    try {
      return await commit();
    } finally {
      release();
    }
  }

  /// A reservation spans the OUTERMOST transaction, including first messages,
  /// attachments and replies. A live worker must not finish before it commits.
  Future<void Function()> reserve() async {
    _admissions++;
    final watch = Stopwatch()..start();
    try {
      await bounded(
        schedule(),
        within: InteractionBudgets.storage,
        onTimeout: LogEvents.syncHermesBackgroundSendTimedOut,
        reportError: (error, elapsed) => _report(error, 'schedule', elapsed),
      );
      _logger.event(
        LogEvents.syncHermesBackgroundSendScheduled,
        fields: {'durationMs': LogValue.elapsed(watch.elapsed)},
      );
    } on Object {
      _admissions--;
      // bounded owns the schedule failure event.
      rethrow;
    }
    var released = false;
    return () {
      if (released) return;
      released = true;
      _admissions--;
    };
  }

  Future<bool> run(Future<bool> Function() drain) {
    final active = _running;
    if (active != null) return active;
    late final Future<bool> work;
    work = _drain(drain).whenComplete(() {
      if (identical(_running, work)) _running = null;
    });
    return _running = work;
  }

  Future<bool> _drain(Future<bool> Function() drain) async {
    final watch = Stopwatch()..start();
    _logger.event(LogEvents.syncHermesBackgroundSendStarted);
    try {
      final settled = await drain();
      if (!settled) {
        _report(TimeoutException('outbox_pending'), 'drain', watch.elapsed);
        return false;
      }
      _logger.event(
        LogEvents.syncHermesBackgroundSendOk,
        fields: {'durationMs': LogValue.elapsed(watch.elapsed)},
      );
      return true;
      // log-hygiene: ignore _report emits the terminal background drain event
    } on Object catch (error) {
      _report(error, 'drain', watch.elapsed);
      return false;
    }
  }

  void _report(Object error, String phase, Duration elapsed) {
    final cancelled = phase == 'drain' && failureIsCancelled(error);
    final timedOut = failureIsTimedOut(error);
    _logger.event(
      cancelled
          ? LogEvents.performanceBoundedOperationCancelled
          : timedOut
          ? LogEvents.syncHermesBackgroundSendTimedOut
          : LogEvents.syncHermesBackgroundSendFailed,
      fields: {
        'phase': LogValue.token(phase),
        'durationMs': LogValue.elapsed(elapsed),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          cancelled
              ? AppErrorCode.asyncOperationCancelled
              : timedOut
              ? AppErrorCode.hermesBackgroundSendPending
              : AppErrorCode.hermesBackgroundSendFailed,
        ),
        if (cancelled) ...{
          'boundedEvent': LogValue.token(
            'sync_hermes_background_send_timed_out',
          ),
          if (error is AsyncOperationCancelledException) ...error.fields,
        },
      },
    );
  }

  bool get admitting => _admissions > 0;
}
