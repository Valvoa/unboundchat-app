// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../core/async/bounded.dart';
import '../../../core/errors/exceptions.dart';
import '../../deep_link/owned_auth_callbacks.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../sync_auth_browser.dart';
import '../sync_auth_failure.dart';
import 'sync_sign_in_operation.dart';

void reportOwnedCallbackFailure(
  String flow,
  Object error,
  SyncSignInOperation? operation,
) {
  final diagnostic = syncAuthenticationFailure(error);
  AppLogger.instance.event(
    diagnostic.authenticationEvent,
    fields: {
      'flow': LogValue.token(flow),
      if (operation != null) ...{
        'operationId': LogValue.count(identityHashCode(operation)),
        'elapsedMs': LogValue.elapsed(operation.clock.elapsed),
      },
      ...diagnostic.fields,
      'failureType': LogValue.errorType(error),
    },
  );
}

/// The link offer for a launch with no proof the page reached the person.
/// An `opened` launch failed nothing, so its line carries no error fields:
/// read `callback_not_seen` with the matching `observed endedBy` to tell a
/// slow sign-in from a browser that never showed the page.
void reportAuthBrowserFallback(
  AuthBrowserOutcome launch,
  int operationId,
  Duration elapsed,
  String? errorCode,
  LogValue? dispatchErrorType,
) {
  AppLogger.instance.event(
    LogEvents.authBrowserFallbackDegraded,
    fields: {
      'reason': LogValue.token(switch (launch) {
        AuthBrowserOutcome.opened => 'callback_not_seen',
        AuthBrowserOutcome.refused => 'launch_refused',
        AuthBrowserOutcome.dispatchError => 'dispatch_error',
        _ => 'acknowledgement_timeout',
      }),
      'launchOutcome': LogValue.name(launch),
      'fallbackOffered': LogValue.flag(true),
      'operationId': LogValue.count(operationId),
      'elapsedMs': LogValue.elapsed(elapsed),
      if (errorCode != null) ...{
        'errorCode': LogValue.errorCode(errorCode),
        'errorRuntimeType': LogValue.token(
          dispatchErrorType?.encoded ??
              LogValue.errorType(
                launch == AuthBrowserOutcome.refused
                    ? StateError('Browser launch refused')
                    : TimeoutException('No browser acknowledgement'),
              ).encoded,
        ),
      },
    },
  );
}

/// How a sign-in that offered the link ended. A refused callback (a provider
/// error or a rejected exchange) reads `refused`, as its dispatch line does.
void reportAuthBrowserFallbackEnd(
  int operationId,
  Duration elapsed,
  OwnedAuthCallbackDisposition disposition,
  bool expired,
) {
  AppLogger.instance.event(
    LogEvents.authBrowserFallbackObserved,
    fields: {
      'operationId': LogValue.count(operationId),
      'elapsedMs': LogValue.elapsed(elapsed),
      'endedBy': LogValue.token(
        expired
            ? 'expired'
            : switch (disposition) {
                OwnedAuthCallbackDisposition.completed => 'completed',
                OwnedAuthCallbackDisposition.cancelled => 'cancelled',
                OwnedAuthCallbackDisposition.refused => 'refused',
                _ => 'unavailable',
              },
      ),
    },
  );
}

Map<String, LogValue> browserDispatchFailureFields(
  bool cancelled,
  String errorCode,
) => {
  'reason': LogValue.token(
    cancelled ? 'operation_cancelled' : 'browser_launch_refused',
  ),
  'errorCode': LogValue.errorCode(errorCode),
  'errorRuntimeType': LogValue.errorType(
    cancelled
        ? const AsyncOperationCancelledException('browser_launch')
        : StateError('Browser launch refused'),
  ),
};

void reportOwnedCallbackTimeout(int operationId, Duration elapsed) {
  AppLogger.instance.event(
    LogEvents.syncAuthenticationTimedOut,
    fields: {
      ..._ownedCallbackDeadlineFields(operationId),
      'errorRuntimeType': LogValue.errorType(
        TimeoutException('Callback expired'),
      ),
      'elapsedMs': LogValue.elapsed(elapsed),
    },
  );
}

/// What happened to an exchange that finished after the screen already showed
/// the sign-in as expired. The account never changes in either case.
enum LateOwnedCallbackOutcome { successDiscarded, failureIgnored }

void reportLateOwnedCallbackResult(
  int operationId,
  Duration elapsed,
  LateOwnedCallbackOutcome outcome,
) {
  AppLogger.instance.event(
    LogEvents.syncAuthenticationBlocked,
    fields: {
      'stage': LogValue.token('callback_late_result'),
      'outcome': LogValue.name(outcome),
      'operationId': LogValue.count(operationId),
      'elapsedMs': LogValue.elapsed(elapsed),
    },
  );
}

/// The settlement signal only completes normally. Its deadline ends the wait
/// while the owner continues joining any exchange it already admitted.
Future<void> watchOwnedCallbackDeadline({
  required Future<void> settled,
  required Duration within,
  required int operationId,
  required void Function() expire,
}) async {
  final expired = await boundedOr(
    settled.then((_) => false),
    fallback: true,
    within: within,
    onFailure: LogEvents.syncAuthenticationTimedOut,
    fields: _ownedCallbackDeadlineFields(operationId),
  );
  if (expired) expire();
}

Map<String, LogValue> _ownedCallbackDeadlineFields(int operationId) => {
  'stage': LogValue.token('callback_wait'),
  'reason': LogValue.token('callback_deadline_exceeded'),
  'operationId': LogValue.count(operationId),
  'errorCode': LogValue.errorCode(AppErrorCode.syncAuthCallbackTimedOut),
};
