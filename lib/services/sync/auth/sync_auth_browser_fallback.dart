// SPDX-License-Identifier: MIT
part of 'sync_sign_in_service.dart';

enum AuthBrowserCopyResult { copied, failed, notLive }

typedef AuthBrowserFallbackAction = ({
  bool unconfirmed,
  Future<AuthBrowserCopyResult> Function() copyPendingSignInLink,
});

SyncAuthResult _ownedCallbackTimeoutResult() => SyncAuthResult.failure(
  'Sign in timed out. Please try again.',
  errorCode: AppErrorCode.syncAuthCallbackTimedOut,
);

/// Carries the route's actions through the existing Google sign-in entry point.
/// Each invocation has its own scope and only the service can attach its owner.
final class AuthBrowserFallbackRequest {
  AuthBrowserFallbackRequest({
    required this.onFallback,
    required this.onBrowserOpened,
    this.onCallbackSelected,
    this.onCallbackDeadline,
    required Future<bool> Function(ClipboardData, int) writeClipboard,
  }) : _writeClipboard = writeClipboard;

  static final _zoneKey = Object();
  static AuthBrowserFallbackRequest? get current =>
      Zone.current[_zoneKey] as AuthBrowserFallbackRequest?;

  final void Function(AuthBrowserFallbackAction) onFallback;
  final void Function() onBrowserOpened;
  final void Function()? onCallbackSelected;
  final void Function()? onCallbackDeadline;
  final Future<bool> Function(ClipboardData, int) _writeClipboard;
  void Function()? _cancel;
  bool _closed = false;
  bool _offered = false;
  final _settled = Completer<void>();

  Future<T> run<T>(Future<T> Function() signIn) async {
    try {
      return await runZoned(signIn, zoneValues: {_zoneKey: this});
    } finally {
      if (!_settled.isCompleted) _settled.complete();
    }
  }

  void _selectCallback() {
    // A selected exchange may retire its own route during partition cutover.
    _cancel = null;
    onCallbackSelected?.call();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _cancel?.call();
  }
}

/// Settles one owned browser launch while its callback stays armed.
///
/// A failed or unacknowledged launch offers the link at once. "Opened" is only
/// the OS acknowledgement, so when no callback is selected within the grace,
/// the same link is offered as unconfirmed. One shared offer keeps the panel,
/// its log line and its copy handle to at most one per request.
Future<OwnedAuthCallbackDisposition> _settleOwnedBrowserLaunch(
  AuthBrowserOutcome? launch,
  Future<OwnedAuthCallbackDisposition> disposition, {
  required SyncAuthBrowser browser,
  required AuthBrowserFallbackRequest? request,
  required int operationId,
  required Stopwatch clock,
  required LogValue? dispatchErrorType,
  required bool Function() live,
  required Uri? Function() copyLink,
  required void Function(AuthBrowserOutcome) onLaunchFailure,
}) async {
  void offer(AuthBrowserFallbackRequest request, AuthBrowserOutcome launch) {
    final opened = launch == AuthBrowserOutcome.opened;
    request._offered = true;
    reportAuthBrowserFallback(
      launch,
      operationId,
      clock.elapsed,
      opened ? null : browser.browserFailure(launch).errorCode,
      dispatchErrorType,
    );
    request.onFallback((
      unconfirmed: opened || launch == AuthBrowserOutcome.timedOut,
      copyPendingSignInLink: () async {
        // The URL reaches only the clipboard; logs carry the operation id.
        final link = live() ? copyLink() : null;
        if (link == null) return AuthBrowserCopyResult.notLive;
        final copied = await request._writeClipboard(
          ClipboardData(text: link.toString()),
          operationId,
        );
        return copied
            ? AuthBrowserCopyResult.copied
            : AuthBrowserCopyResult.failed;
      },
    ));
  }

  Timer? grace;
  if (launch == AuthBrowserOutcome.opened) {
    if (request != null && !request._closed) {
      request.onBrowserOpened();
      grace = Timer(browser.openedCallbackGrace, () {
        if (live() && !request._closed && !request._offered) {
          offer(request, AuthBrowserOutcome.opened);
        }
      });
    }
  } else if (launch != null && live()) {
    if (request == null ||
        request._closed ||
        launch == AuthBrowserOutcome.cancelled) {
      onLaunchFailure(launch);
    } else {
      offer(request, launch);
    }
  }
  try {
    return await disposition;
  } finally {
    // Whatever settled the sign-in (callback, cancel or expiry) ends the grace.
    grace?.cancel();
  }
}

final class _OwnedGoogleCallbackDeadline {
  final _stopped = Completer<void>();

  /// True once the deadline passed while an already selected exchange ran on.
  bool expiredWhileSelected = false;

  void start({
    required Duration within,
    required int operationId,
    required AuthBrowserFallbackRequest? request,
    required bool Function() hasSelectedCallback,
    required void Function() expireUnselected,
  }) {
    unawaited(
      watchOwnedCallbackDeadline(
        settled: Future.any([
          _stopped.future,
          if (request != null) request._settled.future,
        ]),
        within: within,
        operationId: operationId,
        expire: () {
          if (hasSelectedCallback()) {
            expiredWhileSelected = true;
            request?.onCallbackDeadline?.call();
          } else {
            expireUnselected();
          }
        },
      ),
    );
  }

  void stop() {
    if (!_stopped.isCompleted) _stopped.complete();
  }
}
