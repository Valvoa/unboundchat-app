// SPDX-License-Identifier: MIT
import 'dart:async';

import '../logging/app_logger.dart';
import '../logging/log_event.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'hermes_relay_client.dart';

/// Selects the diagnostic shared by session cleanup and failure observers.
LogEvent hermesSessionFailureEvent(Object error) =>
    asyncFailureIsTimeout(error) ||
        (error is HermesRelayTransportException &&
            error.failure == HermesRelayTransportFailure.timedOut)
    ? LogEvents.syncHermesSessionTimedOut
    : LogEvents.syncHermesSessionDegraded;

/// Builds the categorical fields for a failed relay session operation.
Map<String, LogValue> hermesSessionFailureFields(
  Object error,
  String operation,
) => asyncFailureFields(
  error,
  source: 'hermes_relay_session',
  operation: operation,
  category: 'sync',
);

/// Runs session work immediately and reports an asynchronous or synchronous failure.
Future<void> observeHermesSessionWork(FutureOr<void> Function() operation) {
  return Future<void>.sync(operation).then<void>(
    (_) {},
    onError: (Object error, StackTrace stackTrace) {
      AppLogger.instance.event(
        hermesSessionFailureEvent(error),
        fields: hermesSessionFailureFields(error, 'best_effort'),
      );
    },
  );
}

/// Joins session work already in progress and reports a failure.
Future<void> observeHermesSessionFuture(Future<void> operation) {
  return operation.then<void>(
    (_) {},
    onError: (Object error, StackTrace stackTrace) {
      AppLogger.instance.event(
        hermesSessionFailureEvent(error),
        fields: hermesSessionFailureFields(error, 'best_effort_future'),
      );
    },
  );
}
