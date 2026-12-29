// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../core/async/bounded.dart';
import '../../../core/errors/exceptions.dart';
import '../../logging/app_logger.dart';
import '../../logging/failure_diagnosis.dart';
import '../../logging/failure_diagnostics.dart';
import '../../logging/log_event.dart' show LogOutcome;
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../bounded_postgrest.dart';
import '../sync_auth_service.dart' show SyncAuthService;

Future<T> boundedAuthOperation<T>(
  Future<T> Function() operation, {
  required bool write,
  required Duration within,
  required Map<String, LogValue> fields,
  required SyncAuthService auth,
}) async {
  final timeoutEvent = write
      ? LogEvents.syncPushTimedOut
      : LogEvents.syncPullTimedOut;
  try {
    return await bounded(
      Future<T>.sync(operation),
      within: within,
      onTimeout: timeoutEvent,
      reportError: (error, elapsed) {
        final lifecycle = FailureDiagnostic.lifecycle(
          error,
          signedOut: !auth.isAuthenticated,
        );
        AppLogger.instance.event(
          lifecycle?.outcome == LogOutcome.observed
              ? LogEvents.syncCloudAccountObserved
              : lifecycle?.outcome == LogOutcome.blocked
              ? LogEvents.syncCloudAccountBlocked
              : failureIsTimedOut(error)
              ? timeoutEvent
              : failureIsCancelled(error)
              ? LogEvents.performanceBoundedOperationCancelled
              : failureIsUnavailable(error)
              ? LogEvents.performanceBoundedOperationDegraded
              : LogEvents.performanceBoundedOperationFailed,
          fields: {
            ...failureReasonFields(
              error,
              fallbackCode: AppErrorCode.boundedOperationFailed,
            ),
            ...?lifecycle?.fields,
            ...fields,
            'elapsedMs': LogValue.elapsed(elapsed),
            'timedOut': LogValue.flag(failureIsTimedOut(error)),
            'boundedEvent': LogValue.token(
              timeoutEvent.id.replaceAll('.', '_'),
            ),
          },
        );
      },
    );
  } on TimeoutException catch (error) {
    // The reporter preserves boundedRemote's deadline ownership and type.
    throw BoundedRemoteTimeout(
      eventId: timeoutEvent.id,
      budget: within,
      cause: error,
    );
  }
}
