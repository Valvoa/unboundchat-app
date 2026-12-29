// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show mapEquals;

import '../../../core/database/database.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/performance/ui_work_context.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_event.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';

/// Reads current state, retaining one dirty bit while paused or reading.
/// A burst is drained at the next event-loop turn, never as queued snapshots.
/// [onInvalidate] runs when a table update arrives, before coalescing.
Stream<T> watchConversationStore<T>(
  AppDatabase db,
  TableUpdateQuery updates,
  Future<T> Function() read, {
  bool coalesce = true,
  bool Function(T previous, T next)? equivalent,
  LogEvent failureEvent = LogEvents.chatConversationListLoadFailed,
  String failureCode = AppErrorCode.conversationListLoadFailed,
  UiWorkKind? workKind,
  void Function(Set<TableUpdate>)? onRead,
  void Function()? onInvalidate,
}) {
  if (coalesce || equivalent != null || onInvalidate != null) {
    return _watchCoalesced(
      db,
      updates,
      read,
      equivalent,
      failureEvent,
      failureCode,
      workKind,
      onRead,
      onInvalidate,
    );
  }
  return Stream<void>.multi((sink) {
    final subscription = db
        .tableUpdates(updates)
        .listen(
          (_) => sink.add(null),
          onError: sink.addError,
          onDone: sink.close,
        );
    sink.onCancel = subscription.cancel;
    sink.add(null);
  }).asyncMap((_) => read());
}

Stream<T> _watchCoalesced<T>(
  AppDatabase db,
  TableUpdateQuery updates,
  Future<T> Function() read,
  bool Function(T previous, T next)? equivalent,
  LogEvent failureEvent,
  String failureCode,
  UiWorkKind? workKind,
  void Function(Set<TableUpdate>)? onRead,
  void Function()? onInvalidate,
) {
  late StreamController<T> controller;
  StreamSubscription<Set<TableUpdate>>? subscription;
  Timer? scheduled;
  var dirty = true;
  var reading = false;
  var cancelled = false;
  var updatesDone = false;
  var hasValue = false;
  T? previous;
  final pendingUpdates = <TableUpdate>{};

  Future<void> refresh() async {
    if (reading || cancelled || controller.isPaused) return;
    reading = true;
    try {
      while (dirty && !cancelled && !controller.isPaused) {
        dirty = false;
        final timer = Stopwatch()..start();
        try {
          onRead?.call(Set.unmodifiable(pendingUpdates));
          pendingUpdates.clear();
          final value = workKind == null
              ? await read()
              : await UiWorkContext.measureAsync(workKind, read);
          if (cancelled) break;
          if (controller.isPaused) {
            dirty = true;
          } else if (!hasValue ||
              equivalent == null ||
              !equivalent(previous as T, value)) {
            previous = value;
            hasValue = true;
            controller.add(value);
          }
        } catch (error, stack) {
          // Recovery must emit even when it returns the last good rows, so
          // an equal snapshot can clear a consumer's visible error state.
          hasValue = false;
          previous = null;
          AppLogger.instance.event(
            failureEvent,
            fields: {
              'errorCode': LogValue.errorCode(failureCode),
              'errorRuntimeType': LogValue.errorType(error),
              'phase': LogValue.token('query'),
              'elapsedMs': LogValue.elapsed(timer.elapsed),
            },
            error: error,
          );
          if (!cancelled) controller.addError(error, stack);
        }
      }
    } finally {
      reading = false;
      if (updatesDone && !dirty && !cancelled) {
        scheduled?.cancel();
        unawaited(controller.close());
      }
    }
  }

  controller = StreamController<T>(
    onListen: () {
      subscription = db
          .tableUpdates(updates)
          .listen(
            (changes) {
              onInvalidate?.call();
              pendingUpdates.addAll(changes);
              dirty = true;
              if (reading ||
                  cancelled ||
                  controller.isPaused ||
                  scheduled != null) {
                return;
              }
              scheduled = Timer(Duration.zero, () {
                scheduled = null;
                unawaited(refresh());
              });
            },
            onError: (Object error, StackTrace stack) {
              hasValue = false;
              previous = null;
              AppLogger.instance.event(
                failureEvent,
                fields: {
                  'errorCode': LogValue.errorCode(failureCode),
                  'errorRuntimeType': LogValue.errorType(error),
                  'phase': LogValue.token('invalidation'),
                },
                error: error,
              );
              controller.addError(error, stack);
            },
            onDone: () {
              updatesDone = true;
              if (!reading && !dirty && !cancelled) {
                scheduled?.cancel();
                unawaited(controller.close());
              }
            },
          );
      unawaited(refresh());
    },
    onResume: () => unawaited(refresh()),
    onCancel: () {
      cancelled = true;
      scheduled?.cancel();
      previous = null;
      // Detaching a table-update listener is synchronous. Drift's enclosing
      // stream finishes its cleanup later; awaiting that would hold `.first`
      // hostage to another event-loop turn after its snapshot is delivered.
      final cleanup = subscription?.cancel();
      if (cleanup != null) {
        unawaited(
          cleanup.then<void>(
            (_) {},
            onError: (Object error, StackTrace stack) {
              AppLogger.instance.event(
                failureEvent,
                fields: {
                  'errorCode': LogValue.errorCode(failureCode),
                  'errorRuntimeType': LogValue.errorType(error),
                  'phase': LogValue.token('invalidation_cancel'),
                },
                error: error,
              );
            },
          ),
        );
      }
    },
  );
  return controller.stream;
}

/// Compare before expensive domain mapping; SQL results contain scalar values.
bool sameQueryRows(List<QueryRow> previous, List<QueryRow> next) {
  if (previous.length != next.length) return false;
  for (var i = 0; i < previous.length; i++) {
    if (!mapEquals(previous[i].data, next[i].data)) return false;
  }
  return true;
}

/// A join's domain objects have identity equality; compare their SQL inputs.
bool sameJoinedRows(List<TypedResult> previous, List<TypedResult> next) {
  if (previous.length != next.length) return false;
  for (var i = 0; i < previous.length; i++) {
    if (!mapEquals(previous[i].rawData.data, next[i].rawData.data)) {
      return false;
    }
  }
  return true;
}
