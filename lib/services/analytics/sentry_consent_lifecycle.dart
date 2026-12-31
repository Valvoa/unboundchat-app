// SPDX-License-Identifier: MIT
part of 'sentry_service.dart';

extension _SentryConsentLifecycle on SentryService {
  bool _consentIsCurrent(int revision) =>
      !_disposed && _consentRevision == revision && isEnabled;

  Future<void> _serializeSdk(
    Future<void> Function() action, {
    String phase = 'sdk_lifetime',
  }) {
    final predecessor = SentryService._sdkOperations;
    final release = Completer<void>();
    SentryService._sdkOperations = release.future;
    Future<void> run() async {
      try {
        if (predecessor != null) await predecessor;
        await action();
      } finally {
        release.complete();
        // A completed tail must not retain a retired widget/event zone. A
        // newer admitted owner still keeps its own release as the queue tail.
        if (identical(SentryService._sdkOperations, release.future)) {
          SentryService._sdkOperations = null;
        }
      }
    }

    final pending = run();
    // Callers retain the failed operation. The observer reports its sanitized
    // category, and a later explicit operation may retry retained cleanup debt.
    unawaited(
      pending.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            LogEvents.analyticsSentryInitializationDegraded,
            fields: {
              'phase': LogValue.token(phase),
              'errorRuntimeType': LogValue.errorType(error),
            },
          );
        },
      ),
    );
    return pending;
  }

  void _observeConsentCleanup(Future<void> pending) {
    unawaited(
      pending.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.analyticsAsyncOperationTimedOut
                : LogEvents.analyticsAsyncOperationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'sentry_consent_lifecycle',
              operation: 'observe_consent_cleanup',
              category: 'analytics',
            ),
          );

          // _serializeSdk reports this failed operation. Runtime consent remains
          // withdrawn and the original failed Future is retained for settings.
        },
      ),
    );
  }

  Future<void> _closeOtherSdkOwner() async {
    final owner = SentryService._liveSdkOwner;
    if (owner != null && (!identical(owner, this) || !_initialized)) {
      await owner._closeOwnedSdk();
    }
  }

  Future<void> _closeOwnedSdk() async {
    if (!identical(SentryService._liveSdkOwner, this)) return;
    _initialized = false;
    _rejectPendingCaptures('consent withdrawn');
    // Close retires the scope. A separate identity update can delay shutdown.
    await closeSdk();
    // Retain the owner on failure so the next initialization retries close.
    if (identical(SentryService._liveSdkOwner, this)) {
      SentryService._liveSdkOwner = null;
    }
  }

  bool get _ownsCrashQueue =>
      _diagnostics.supported && _analytics.hasAndroidCrashCache;

  Future<void> _discardCrashQueue({required bool prepareForOptIn}) =>
      _serializeSdk(() async {
        // Retry any failed close before touching a live database.
        await SentryService._liveSdkOwner?._closeOwnedSdk();
        final cache = await _analytics.androidCrashCache!;
        await discardAndroidCrashQueue(cache, prepareForOptIn: prepareForOptIn);
      }, phase: 'crash_queue_cleanup');

  Future<void> _withdrawConsent({bool shared = false}) {
    _consentRevision++;
    if (shared || identical(SentryService._liveSdkOwner, this)) {
      _diagnostics.withdrawConsent();
    }
    _enabled = false;
    _initialized = false;
    _rejectPendingCaptures('consent withdrawn');
    final existing = _withdrawal;
    if (existing != null) return existing;
    final pending = _serializeSdk(() async {
      if (shared) {
        await SentryService._liveSdkOwner?._closeOwnedSdk();
      } else {
        await _closeOwnedSdk();
      }
    });
    _withdrawal = pending;
    unawaited(
      pending.then<void>(
        (_) {
          if (identical(_withdrawal, pending)) _withdrawal = null;
        },
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.analyticsAsyncOperationTimedOut
                : LogEvents.analyticsAsyncOperationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'sentry_consent_lifecycle',
              operation: 'withdraw_consent',
              category: 'analytics',
            ),
          );

          if (identical(_withdrawal, pending)) _withdrawal = null;
        },
      ),
    );
    return pending;
  }

  Future<void> _setSdkConsent(bool enabled) {
    if (!enabled) return _withdrawConsent();
    if (_disposed || !_analytics.isEnabled) {
      return Future<void>.error(
        StateError('Shared telemetry consent unavailable'),
      );
    }
    _consentRevision++;
    _enabled = true;
    _initializationRejected = false;
    return _initializeSdkPath(() {});
  }
}
