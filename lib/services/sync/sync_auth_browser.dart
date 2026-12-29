// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../storage/secure_supabase_auth_storage.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'sync_auth_service.dart' show SyncAuthResult;
import 'auth/sync_sign_in_operation.dart';
import 'auth/sync_owned_auth_diagnostics.dart';

enum AuthBrowserOutcome { opened, refused, dispatchError, timedOut, cancelled }

/// Browser acknowledgement under an existing account-replacement operation.
final class SyncAuthBrowser {
  SyncAuthBrowser({
    required SyncSignInOperation? Function() replacementOperation,
    required Future<bool> Function(Uri) launchAuthBrowser,
    required Duration desktopBrowserLaunchTimeout,
  }) : _readReplacementOperation = replacementOperation,
       _launchAuthBrowser = launchAuthBrowser,
       _desktopBrowserLaunchTimeout = desktopBrowserLaunchTimeout;

  final SyncSignInOperation? Function() _readReplacementOperation;
  final Future<bool> Function(Uri) _launchAuthBrowser;
  final Duration _desktopBrowserLaunchTimeout;
  SyncSignInOperation? get _replacementOperation => _readReplacementOperation();

  /// How long an "opened" acknowledgement may stand without a callback before
  /// the sign-in link is offered. It is the launch deadline's rule: after this
  /// long with no sign the page reached the person, offer the link.
  Duration get openedCallbackGrace => _desktopBrowserLaunchTimeout;

  SyncAuthResult missingCallbackOwner() {
    AppLogger.instance.event(
      LogEvents.syncAuthenticationFailed,
      fields: {
        'stage': LogValue.token('callback_owner'),
        'reason': LogValue.token('callback_owner_unavailable'),
        'errorRuntimeType': LogValue.errorType(
          const AuthCallbackStorageUnavailable(),
        ),
        'errorCode': LogValue.errorCode(AppErrorCode.syncAuthListenerFailed),
      },
    );
    return SyncAuthResult.failure(
      'Sign in callback unavailable',
      errorCode: AppErrorCode.syncAuthListenerFailed,
    );
  }

  /// OS acknowledgement does not mutate app identity. It may finish after the
  /// waiter retires; only the still-owned callback may exchange a credential.
  Future<AuthBrowserOutcome> openAuthBrowser(
    Uri uri, {
    int? callbackId,
    void Function(LogValue)? onDispatchError,
  }) async {
    final operation = _replacementOperation!;
    final stopwatch = Stopwatch()..start();
    final operationId = callbackId ?? identityHashCode(operation);
    AppLogger.instance.event(
      LogEvents.syncAuthenticationStarted,
      fields: {
        'stage': LogValue.token('browser_launch'),
        'operationId': LogValue.count(operationId),
      },
    );
    final launch = Future<bool>.sync(() => _launchAuthBrowser(uri)).then(
      (opened) =>
          opened ? AuthBrowserOutcome.opened : AuthBrowserOutcome.refused,
      onError: (Object error, StackTrace _) {
        AppLogger.instance.event(
          LogEvents.syncAuthenticationFailed,
          fields: {
            'stage': LogValue.token('browser_dispatch'),
            'reason': LogValue.token('browser_dispatch_failed'),
            'operationId': LogValue.count(operationId),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.syncAuthLaunchFailed),
            'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          },
        );
        onDispatchError?.call(LogValue.errorType(error));
        return AuthBrowserOutcome.dispatchError;
      },
    );
    try {
      final outcome = await bounded(
        Future.any([
          launch,
          operation.cancellation.then((_) => AuthBrowserOutcome.cancelled),
        ]),
        within: _desktopBrowserLaunchTimeout,
        onTimeout: LogEvents.syncAuthenticationTimedOut,
        fields: {
          'stage': LogValue.token('browser_launch'),
          'operationId': LogValue.count(operationId),
          'reason': LogValue.token('browser_launch_deadline'),
          'errorCode': LogValue.errorCode(AppErrorCode.syncAuthLaunchTimedOut),
        },
      );
      if (outcome == AuthBrowserOutcome.dispatchError) return outcome;
      AppLogger.instance.event(
        switch (outcome) {
          AuthBrowserOutcome.opened => LogEvents.syncAuthenticationOk,
          AuthBrowserOutcome.cancelled => LogEvents.syncAuthenticationCancelled,
          _ => LogEvents.syncAuthenticationFailed,
        },
        fields: {
          'stage': LogValue.token('browser_launch'),
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          if (outcome != AuthBrowserOutcome.opened)
            ...browserDispatchFailureFields(
              outcome == AuthBrowserOutcome.cancelled,
              browserFailure(outcome).errorCode!,
            ),
        },
      );
      return outcome;
      // log-hygiene: ignore bounded emits the timedOut event with code and duration.
    } on TimeoutException {
      return AuthBrowserOutcome.timedOut;
    }
  }

  SyncAuthResult browserFailure(AuthBrowserOutcome outcome) =>
      SyncAuthResult.failure(
        switch (outcome) {
          AuthBrowserOutcome.timedOut => 'Browser launch timed out',
          AuthBrowserOutcome.cancelled => 'Sign in cancelled',
          _ => 'Failed to open browser for Google sign in',
        },
        errorCode: switch (outcome) {
          AuthBrowserOutcome.timedOut => AppErrorCode.syncAuthLaunchTimedOut,
          AuthBrowserOutcome.cancelled => AppErrorCode.syncAuthCancelled,
          _ => AppErrorCode.syncAuthLaunchFailed,
        },
      );
}
