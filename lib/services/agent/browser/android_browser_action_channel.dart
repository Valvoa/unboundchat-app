import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../../../core/async/bounded.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/utils/log_ref.dart';
import '../../../features/agent/domain/agent_browser_session.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import 'agent_browser_session_service.dart';
import 'browser_startup_diagnostics.dart';

/// Keeps native refusal codes through obfuscated diagnostics and capability errors.
/// Messages and arbitrary details are deliberately discarded at this boundary.
class BrowserNativeException extends PlatformException with LoggableError {
  BrowserNativeException(PlatformException cause)
    : nativeReason = switch (cause.details) {
        {'nativeReason': final String reason}
            when const {
              'promise_rejected',
              'execution_callback',
              'execution_throw',
              'platform_unclassified',
            }.contains(reason) =>
          reason,
        _ => 'platform_unclassified',
      },
      nativeStage = switch (cause.details) {
        {'stage': final String stage}
            when const {
              'arguments',
              'bind_feature',
              'bind_view',
              'bind_world',
              'bind_install',
              'call',
              'probe',
              'cancel',
              'close',
            }.contains(stage) =>
          stage,
        _ => 'native_call',
      },
      nativeCause = switch (cause.details) {
        {'nativeType': 'IllegalStateException'} => 'illegal_state',
        {'nativeType': 'IllegalArgumentException'} => 'invalid_argument',
        {'nativeType': 'RuntimeException'} => 'runtime_exception',
        _ => 'native_exception',
      },
      super(code: cause.code);

  final String nativeReason;
  final String nativeStage;
  final String nativeCause;

  @override
  String get errorCode => switch (code) {
    AppErrorCode.browserNativeBoundaryUnavailable ||
    AppErrorCode.browserNativeSessionMissing ||
    AppErrorCode.browserNativeInvalidRequest ||
    AppErrorCode.browserNativeQueueFull ||
    AppErrorCode.browserNativeDocumentNotReady ||
    AppErrorCode.browserNativeDocumentChanged ||
    AppErrorCode.browserNativeActionUnknown ||
    AppErrorCode.browserNativeReplyInvalid ||
    AppErrorCode.browserNativeCancelled => code,
    _ => AppErrorCode.browserNativeFailure,
  };

  String get recoveryHint => switch (errorCode) {
    AppErrorCode.browserNativeSessionMissing =>
      'The native browser session has closed. Close this session and open the URL again.',
    AppErrorCode.browserNativeDocumentNotReady =>
      'The browser document is not ready. Wait, then take a fresh snapshot.',
    AppErrorCode.browserNativeDocumentChanged =>
      'The document changed. Take a fresh snapshot before acting; do not replay the previous action.',
    AppErrorCode.browserNativeQueueFull =>
      'The browser queue is full. Resolve any pending page dialog, then retry the read.',
    AppErrorCode.browserNativeInvalidRequest =>
      'The native browser rejected the request. Check the tool arguments.',
    AppErrorCode.browserNativeCancelled =>
      'The browser session was cancelled. Open a new session if browsing is still needed.',
    AppErrorCode.browserNativeActionUnknown =>
      'The native browser could not confirm the result. Take a fresh snapshot; do not replay an action.',
    AppErrorCode.browserNativeReplyInvalid =>
      'The native browser reply was invalid. Take a fresh snapshot; do not replay an action.',
    _ =>
      'The native browser boundary is unavailable. Close this session and open the URL again. If it persists, export the app logs.',
  };

  @override
  Map<String, LogValue> get fields => {
    'platformCode': LogValue.errorCode(code),
    'stage': LogValue.token(nativeStage),
    'nativeCause': LogValue.token(nativeCause),
    'nativeReason': LogValue.token(nativeReason),
  };

  @override
  String toString() => 'BrowserNativeException($errorCode)';
}

class _BrowserNativeTimeout extends TimeoutException with LoggableError {
  _BrowserNativeTimeout() : super('browser_native_action_timeout');

  @override
  String get errorCode => AppErrorCode.browserNativeActionTimeout;

  @override
  Map<String, LogValue> get fields => {
    'platformCode': LogValue.errorCode(AppErrorCode.browserNativeActionTimeout),
  };
}

/// Owns the native world on the plugin's existing headless WebView.
/// Closing retires replies before the engine releases its WebView/cookie lease.
class AndroidBrowserActionChannel {
  AndroidBrowserActionChannel(
    this.sessionId, {
    MethodChannel channel = const MethodChannel(
      'unboundchat/android_browser_actions',
    ),
    this.deadline = const Duration(seconds: 25),
    this.probeDeadline = const Duration(seconds: 2),
  }) : _channel = channel;

  final String sessionId;
  final MethodChannel _channel;
  final Duration deadline;
  final Duration probeDeadline;
  final _retired = Completer<void>();
  Future<void>? _closing;
  Future<void>? _nativeClosing;
  Object? _closeFailure;
  StackTrace? _closeStack;
  bool actionsAvailable = false;

  String? unavailableReason;
  bool _bound = false;

  Future<void> bind(String viewId, String script, String key) async {
    try {
      final supported = await _invokeMethod<bool>('bind', {
        'session': sessionId,
        'view': viewId,
        'script': script,
        'key': key,
      });
      actionsAvailable = supported == true;
      _bound = actionsAvailable;
      unavailableReason = actionsAvailable
          ? null
          : supported == false
          ? 'browser_actions_require_webview_update'
          : 'browser_page_bridge_unavailable';
    } on Object catch (error) {
      // A missing channel or changed plugin must not take away page reads.
      actionsAvailable = false;
      unavailableReason = 'browser_page_bridge_unavailable';
      logBrowserStartupIssue(
        stage: 'isolated_world_bind',
        error: error,
        reason: 'read_only_fallback',
      );
    }
    if (_retired.isCompleted) await close();
  }

  Future<Object?> call(String method, Map<String, Object?> args) async {
    if (_retired.isCompleted) throw const BrowserSessionException.cancelled();
    if (!actionsAvailable) {
      throw BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: unavailableReason ?? 'browser_page_bridge_unavailable',
      );
    }
    final operation = const Uuid().v4();
    final clock = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.agentBrowserNativeCallStarted,
      fields: {
        'operation': LogValue.token(method),
        'sessionRef': LogValue.ref(LogRef.opaque(sessionId)),
        'operationRef': LogValue.ref(LogRef.opaque(operation)),
      },
    );
    try {
      final raw = await bounded(
        Future.any<Object?>([
          _invoke({
            'session': sessionId,
            'operation': operation,
            'method': method,
            'args': args,
            'deadlineMs': deadline.inMilliseconds,
          }),
          _retired.future.then<Object?>(
            (_) => throw const BrowserSessionException.cancelled(),
          ),
        ]),
        within: deadline,
        onTimeout: LogEvents.performanceBoundedOperationFailed,
        reportError: (error, elapsed) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentBrowserNativeCallTimedOut
                : error is BrowserNativeException &&
                          error.errorCode ==
                              AppErrorCode.browserNativeCancelled ||
                      error is BrowserSessionException &&
                          error.status == BrowserNavigationStatus.cancelled
                ? LogEvents.agentBrowserNativeCallCancelled
                : LogEvents.agentBrowserNativeCallFailed,
            fields: {
              // This channel owns native call failure reporting; engine and
              // capability layers propagate the same failure without logging.
              'nativeReason': LogValue.token('platform_unclassified'),
              ...failureReasonFields(
                error,
                fallbackCode: AppErrorCode.browserNativeFailure,
              ),
              'operation': LogValue.token(method),
              'sessionRef': LogValue.ref(LogRef.opaque(sessionId)),
              'operationRef': LogValue.ref(LogRef.opaque(operation)),
              'elapsedMs': LogValue.elapsed(elapsed),
            },
          );
        },
      );
      if (_retired.isCompleted) throw const BrowserSessionException.cancelled();
      AppLogger.instance.event(
        LogEvents.agentBrowserNativeCallOk,
        fields: {
          'operation': LogValue.token(method),
          'sessionRef': LogValue.ref(LogRef.opaque(sessionId)),
          'operationRef': LogValue.ref(LogRef.opaque(operation)),
          'elapsedMs': LogValue.elapsed(clock.elapsed),
        },
      );
      return raw;
    } on TimeoutException catch (timeout) {
      if (method == 'act') {
        // Cancel only this owner. A dialog may still be held by the user.
        await _invokeMethod<void>('cancel', {
          'session': sessionId,
          'operation': operation,
        });
        rethrow;
      }
      var alive = false;
      try {
        await bounded(
          _invokeMethod<void>('cancel', {
            'session': sessionId,
            'operation': operation,
          }),
          within: probeDeadline,
          onTimeout: LogEvents.performanceBoundedOperationFailed,
        );
        // This bypasses the native queue and runs no page handlers.
        alive =
            await bounded(
              _invokeMethod<bool>('probe', {'session': sessionId}),
              within: probeDeadline,
              onTimeout: LogEvents.performanceBoundedOperationFailed,
            ) ==
            true;
      } on Object catch (error) {
        logBrowserStartupIssue(
          stage: 'isolated_world_probe',
          error: error,
          reason: 'renderer_unresponsive',
        );
        retire();
        throw timeout;
      }
      if (alive && !_retired.isCompleted) {
        // Preserve the unknown result without invoking dead-renderer cleanup
        // in the engine's TimeoutException handler.
        throw const BrowserSessionException.timedOut();
      }
      retire();
      rethrow;
    }
  }

  /// A reply that is not one JSON text is a bridge failure, not page data.
  /// It stays a typed error: an untyped FormatException made an action close
  /// its session although the renderer had just answered.
  Object? _decode(String raw) {
    try {
      return jsonDecode(raw);
    } on FormatException catch (error) {
      AppLogger.instance.event(
        LogEvents.agentBrowserNativeBindingDegraded,
        fields: {
          'stage': LogValue.token('native_reply_decode'),
          'failureType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            AppErrorCode.browserNativeReplyInvalid,
          ),
        },
      );
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.failed,
        errorType: 'browser_native_reply_invalid',
      );
    }
  }

  Future<Object?> _invoke(Map<String, Object?> payload) async {
    final raw = await _invokeMethod<Object?>('call', payload);
    return raw is String ? _decode(raw) : raw;
  }

  Future<T?> _invokeMethod<T>(
    String method,
    Map<String, Object?> payload,
  ) async {
    try {
      return await _channel.invokeMethod<T>(method, payload);
    } on PlatformException catch (error) {
      if (error.code == 'browser_native_action_timeout') {
        throw _BrowserNativeTimeout();
      }
      throw BrowserNativeException(error);
    }
  }

  /// Revoke Dart replies and ask native to settle before any async cleanup wait.
  void retire() {
    if (!_retired.isCompleted) _retired.complete();
    if (!_bound) return;
    _nativeClosing ??= _invokeMethod<void>('close', {'session': sessionId})
        .then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.agentBrowserObservationTimedOut
                  : LogEvents.agentBrowserObservationDegraded,
              fields: asyncFailureFields(
                error,
                source: 'android_browser_action_channel',
                operation: 'retire',
                category: 'agent',
              ),
            );

            // The engine joins this exact cleanup and reports any retained debt.
            _closeFailure = error;
            _closeStack = stack;
          },
        );
  }

  Future<void> close() {
    final joining = _closing;
    if (joining != null) return joining;
    late final Future<void> owned;
    owned =
        () async {
          retire();
          await _nativeClosing;
          if (_closeFailure != null) {
            final failure = _closeFailure!;
            final stack = _closeStack!;
            // Cleanup may be retried after exact-view destruction. Only retirement
            // is replayed; the retired action can never be dispatched again.
            _nativeClosing = null;
            _closeFailure = null;
            _closeStack = null;
            Error.throwWithStackTrace(failure, stack);
          }
        }().whenComplete(() {
          if (identical(_closing, owned)) _closing = null;
        });
    _closing = owned;
    return owned;
  }
}
