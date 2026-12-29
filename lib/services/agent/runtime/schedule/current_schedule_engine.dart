// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/log_events.dart';
import 'dart:async';

import '../../../logging/app_logger.dart';
import '../../../logging/log_fields.dart';
import '../contracts/turn_types.dart';
import '../../agent_run_lifecycle.dart';
import 'schedule_engine.dart';
import 'schedule_diagnostics.dart';

/// Keeps foreground scheduling and callers attached to the current cron graph.
final class CurrentScheduleEngine implements ScheduleEngine {
  CurrentScheduleEngine(this.resolve, {required this.admitOrigin});
  final Future<ScheduleEngine> Function() resolve;
  final void Function(RuntimeTurnScope) admitOrigin;
  final _changes = StreamController<void>.broadcast();
  ScheduleEngine? _current;
  Future<void> _pending = Future.value();
  // Foreground intent survives a refused start; only a completed start owns
  // the timer. A later graph or trigger may retry after the old owner drains.
  bool _started = false;
  bool _currentStarted = false;
  bool _disposed = false;
  int _intent = 0;
  Completer<void> _intentChanged = Completer<void>();

  Future<void> _serial(String phase, Future<void> Function() action) {
    final result = _pending.then((_) => action());
    _pending = result.then(
      (_) {},
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          scheduleTickErrorEvent(error),
          fields: {
            'trigger': LogValue.token('adapter'),
            'phase': LogValue.token(scheduleErrorPhase(error, fallback: phase)),
            'reason': LogValue.token(scheduleFailureReason(error)),
            'errorCode': LogValue.errorCode(scheduleErrorCode(error)),
          },
          error: scheduleUnderlyingError(error),
          stackTrace: stack,
        );
      },
    );
    return result;
  }

  Future<void> _sync() async {
    if (_disposed) return;
    final intent = _intent;
    final changed = _intentChanged.future;
    // Provider resolution is read-only. Superseded reads remain observed, but
    // cannot prevent Stop from reaching a graph which already owns effects.
    final graph = await Future.any<ScheduleEngine?>([
      resolve(),
      changed.then((_) => null),
    ]);
    if (graph == null || _disposed || intent != _intent) return;
    if (!identical(graph, _current)) {
      // Keep the old graph reachable if its drain fails. Its debt must block
      // every later replacement, rather than being lost after one failure.
      if (_started) await _current?.stop();
      if (_disposed || intent != _intent) return;
      _current = graph;
      _currentStarted = false;
    }
    if (_started && !_currentStarted) {
      try {
        await graph.start();
      } catch (error, stack) {
        try {
          await graph.stop();
        } catch (drainError, drainStack) {
          // The serial lane reports the drain debt. Keep the startup cause
          // visible too, since a failed drain would otherwise replace it.
          AppLogger.instance.event(
            scheduleTickErrorEvent(error),
            fields: {
              'trigger': LogValue.token('adapter'),
              'phase': LogValue.token(
                scheduleErrorPhase(error, fallback: 'start'),
              ),
              'reason': LogValue.token(scheduleFailureReason(error)),
              'errorCode': LogValue.errorCode(scheduleErrorCode(error)),
            },
            error: scheduleUnderlyingError(error),
            stackTrace: stack,
          );
          Error.throwWithStackTrace(drainError, drainStack);
        }
        rethrow;
      }
      _currentStarted = _started && !_disposed;
    }
    if (!_changes.isClosed) _changes.add(null);
  }

  /// Moves a started timer to its replacement without starting idle callers.
  Future<void> refresh() => _serial('graph_resolve', _sync);

  /// Requests provider-driven replacement. The serialized lane logs failures;
  /// its error handler is attached to the dropped future, so no unhandled
  /// error escapes.
  void requestRefresh() => unawaited(refresh());

  Future<ScheduleEngine> _graph() async {
    await refresh();
    final graph = _current;
    if (_disposed || graph == null) throw const AgentRunCancelledException();
    return graph;
  }

  @override
  Future<void> start() {
    final intent = _intent;
    return _serial('start', () async {
      if (_disposed || intent != _intent) return;
      _started = true;
      await _sync();
    });
  }

  @override
  Future<void> stop() {
    _intent++;
    _intentChanged.complete();
    _intentChanged = Completer<void>();
    _started = false;
    _currentStarted = false;
    final draining = _current?.stop();
    // Cancel synchronously, then join all dispatched start/replacement effects
    // in the serial lane. A native effect is never abandoned by a Future race.
    return _serial('stop', () async => await draining);
  }

  @override
  Future<void> runDue({required ScheduleRunTrigger trigger}) async =>
      (await _graph()).runDue(trigger: trigger);

  @override
  Future<Map<String, Object?>> manage(
    CronJobCommand command, {
    required RuntimeTurnScope origin,
  }) async {
    final graph = await _graph();
    admitOrigin(origin);
    return graph.manage(command, origin: origin);
  }

  @override
  Stream<List<CronJobView>> watchJobs() => Stream.multi((sink) {
    StreamSubscription<List<CronJobView>>? jobs;
    ScheduleEngine? bound;
    var closed = false;
    void bind() {
      final graph = _current;
      if (closed || graph == null || identical(graph, bound)) return;
      bound = graph;
      unawaited(jobs?.cancel());
      jobs = graph.watchJobs().listen((rows) {
        if (!closed && identical(graph, _current)) sink.add(rows);
      }, onError: sink.addError);
    }

    final changes = _changes.stream.listen(
      (_) => bind(),
      onDone: () {
        closed = true;
        unawaited(jobs?.cancel());
        sink.close();
      },
    );
    sink.onCancel = () async {
      closed = true;
      await changes.cancel();
      await jobs?.cancel();
    };
    bind();
    unawaited(
      refresh().then(
        (_) => bind(),
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentRuntimeObservationTimedOut
                : LogEvents.agentRuntimeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'current_schedule_engine',
              operation: 'watch_jobs',
              category: 'agent',
            ),
          );

          if (!closed) sink.addError(error, stack);
        },
      ),
    );
  });

  /// Stops the timer and closes UI streams when the owning container closes.
  void dispose() {
    _disposed = true;
    unawaited(stop());
    unawaited(_changes.close());
  }
}
