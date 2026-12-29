// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/errors/exceptions.dart';
import '../logging/log_event.dart';
import '../logging/log_fields.dart';

/// Deadlines for remote sync-adjacent operations.
///
/// The policy is injectable so tests and callers with a narrower interaction
/// budget can choose finite deadlines without changing the bounding primitive.
class SyncTimeouts {
  const SyncTimeouts({
    this.read = InteractionBudgets.network,
    this.write = InteractionBudgets.network,
    this.cycle = InteractionBudgets.longOperation,
  });

  final Duration read;
  final Duration write;
  final Duration cycle;
}

/// A remote operation exceeded its client-side deadline.
///
/// This identifies an UNKNOWN remote outcome. In particular, [cause] does not
/// prove that a write failed to land server-side.
final class BoundedRemoteTimeout with LoggableError implements Exception {
  const BoundedRemoteTimeout({
    required this.eventId,
    required this.budget,
    required this.cause,
  });

  final String eventId;
  final Duration budget;
  final TimeoutException cause;

  @override
  String get errorCode => switch (eventId) {
    'sync.push.timed_out' => AppErrorCode.syncPushOutcomeUnknown,
    'sync.pull.timed_out' => AppErrorCode.syncPullOutcomeUnknown,
    'subscription.device_registration_check.timed_out' =>
      AppErrorCode.subscriptionDeviceRegistrationCheckOutcomeUnknown,
    'subscription.device_registration.timed_out' =>
      AppErrorCode.subscriptionDeviceRegistrationOutcomeUnknown,
    'subscription.device_list.timed_out' =>
      AppErrorCode.subscriptionDeviceListOutcomeUnknown,
    'subscription.device_deactivation.timed_out' =>
      AppErrorCode.subscriptionDeviceDeactivationOutcomeUnknown,
    'subscription.device_touch.timed_out' =>
      AppErrorCode.subscriptionDeviceTouchOutcomeUnknown,
    _ => AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
  };

  @override
  Map<String, LogValue> get fields => {
    'eventId': LogValue.token(eventId.replaceAll('.', '_')),
    'budget': LogValue.elapsed(budget),
  };

  @override
  String toString() {
    return 'BoundedRemoteTimeout(event: $eventId, '
        'budget: ${budget.inMilliseconds}ms)';
  }
}

/// Adds a finite deadline and a structured failure identity to one Supabase
/// operation.
///
/// Dio sets connect/receive timeouts in all 14 of its factories, but
/// postgrest/storage/functions builders carry no client-side deadline at all,
/// so a stalled socket has no ceiling.
///
/// A timeout means the outcome is UNKNOWN, never "did not happen": the write
/// may have landed server-side. Callers must not treat a timeout as a
/// definite failure and must not advance a cursor or acknowledge an operation
/// on the strength of it.
Future<T> boundedRemote<T>(
  Future<T> operation, {
  required LogEvent event,
  Duration within = InteractionBudgets.network,
  Map<String, LogValue> fields = const {},
}) {
  return bounded(
    operation,
    within: within,
    onTimeout: event,
    fields: fields,
  ).then<T>(
    (value) => value,
    onError: (Object error, StackTrace stackTrace) {
      if (error is TimeoutException) {
        Error.throwWithStackTrace(
          BoundedRemoteTimeout(eventId: event.id, budget: within, cause: error),
          stackTrace,
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    },
  );
}

/// Lazy form, for a chain that is not already a `Future`.
Future<T> boundedRemoteCall<T>(
  Future<T> Function() operation, {
  required LogEvent event,
  Duration within = InteractionBudgets.network,
  Map<String, LogValue> fields = const {},
}) {
  return boundedRemote(
    Future<T>.sync(operation),
    event: event,
    within: within,
    fields: fields,
  );
}
