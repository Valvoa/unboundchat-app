// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/async/bounded.dart';
import '../../core/database/database_encryption.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/startup_recovery_controller.dart';
import '../../core/config/interaction_budgets.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../storage/secure_storage_read_cache.dart';

/// The observed startup step is waiting, slow, or settled with an error.
enum StartupWaitState { waiting, slow, failed }

/// A deadline marks work as slow, never cancels the storage operation.
/// Retry observes live work again; only a settled failure can start new work.
/// This keeps a late key write or migration from racing its replacement.
final class StartupWaitController extends ChangeNotifier {
  StartupWaitState _state = StartupWaitState.waiting;
  bool _retired = false;
  int _attempt = 0;
  String _step = 'startup';
  Object? _error;
  bool _retryRequested = false;
  final _retryWatch = Stopwatch();

  int get attempt => _attempt;
  String get step => _step;
  Object? get error => _error;

  String get errorCode => _error is DatabaseEncryptionException
      ? (_error as DatabaseEncryptionException).reason.token
      : _error is LoggableError
      ? (_error as LoggableError).errorCode
      : _recovery?.state.accountDeletionStarted == true
      ? AppErrorCode.accountDeletionFailed
      : AppErrorCode.startupFailed;

  /// The startup future can still be waiting after recovery has settled.
  /// Only live work uses the slow screen, which deliberately has no retry.
  StartupWaitState get state {
    final recovery = _recovery;
    if (_state == StartupWaitState.slow &&
        recovery != null &&
        !recovery.isBusy &&
        const {
          StartupRecoveryStatus.unresolved,
          StartupRecoveryStatus.offline,
          StartupRecoveryStatus.paused,
        }.contains(recovery.state.status)) {
      return StartupWaitState.failed;
    }
    return _state;
  }

  /// The observed recovery settled on a failure a retry here cannot repair.
  bool get retryUnavailable =>
      state == StartupWaitState.failed &&
      (_recovery?.state.retryUnavailable ?? false);

  StartupRecoveryController? _recovery;

  /// Follows the owner without replacing its live operation or readiness gate.
  void observeRecovery(StartupRecoveryController recovery) {
    _clearRecovery();
    _recovery = recovery;
    recovery.addListener(notifyListeners);
    notifyListeners();
  }

  void _clearRecovery() {
    _recovery?.removeListener(notifyListeners);
    _recovery = null;
  }

  /// The loading surface observes slow work; settled failures offer Retry.
  bool get needsRetry => _state != StartupWaitState.waiting;
  Completer<void>? _retry;

  VoidCallback? _retryAction;

  /// Re-observes live work, or retries the last settled failure.
  void retry() {
    final retry = _retry;
    if (retry == null || retry.isCompleted) return;
    _retryRequested = state == StartupWaitState.failed;
    if (_retryRequested) {
      // Recovery may have repaired the backend while this attempt was failed.
      // Clear before onRetry too: it can resume a settled recovery owner while
      // the enclosing startup future is still waiting for readiness.
      SecureStorageReadCache.clearAll();
      _retryWatch
        ..reset()
        ..start();
    }
    _retryAction?.call();
    retry.complete();
  }

  /// Observes one stage with finite progress windows and explicit retries.
  Future<T> wait<T>(
    String step,
    Future<T> Function() action, {
    Duration within = InteractionBudgets.storage,
    VoidCallback? onRetry,
  }) async {
    // Startup must establish backend state before trusting process snapshots.
    SecureStorageReadCache.clearAll();
    _step = step;
    _attempt = 0;
    _error = null;
    Future<({T? value, Object? error})>? operation;
    ({T? value, Object? error})? settled;
    var attempt = 0;
    while (true) {
      if (_retired) throw StateError('Startup observation retired');
      _state = StartupWaitState.waiting;
      notifyListeners();
      if (operation == null) {
        attempt++;
        _attempt = attempt;
      }
      operation ??= Future<T>.sync(action).then(
        (value) {
          if (_retryRequested) {
            _retryRequested = false;
            AppLogger.instance.event(
              LogEvents.uiStartupRetryOk,
              fields: {
                'step': LogValue.token(step),
                'attempt': LogValue.count(attempt),
                'elapsedMs': LogValue.elapsed(_retryWatch.elapsed),
              },
            );
          }
          return settled = (value: value, error: null);
        },
        onError: (Object error, StackTrace stack) {
          _error = error;
          if (_retryRequested) {
            _retryRequested = false;
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.uiStartupRetryTimedOut
                  : LogEvents.uiStartupRetryFailed,
              fields: {
                'step': LogValue.token(step),
                'attempt': LogValue.count(attempt),
                'reason': LogValue.token(errorCode),
                'errorCode': LogValue.errorCode(
                  error is TimeoutException
                      ? AppErrorCode.operationTimedOut
                      : error is LoggableError
                      ? error.errorCode
                      : errorCode,
                ),
                'errorRuntimeType': LogValue.errorType(error),
                'elapsedMs': LogValue.elapsed(_retryWatch.elapsed),
              },
              error: error,
            );
          }
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.uiActionTimedOut
                : LogEvents.performanceStartupStepFailed,
            fields: {
              'operation': LogValue.token('startup'),
              'step': LogValue.token(step),
              'attempt': LogValue.count(attempt),
            },
            error: error,
            stackTrace: stack,
          );
          return settled = (value: null, error: error);
        },
      );
      final result = await boundedOr(
        operation,
        fallback: null,
        within: within,
        onFailure: LogEvents.uiActionTimedOut,
        fields: {
          'operation': LogValue.token('startup'),
          'step': LogValue.token(step),
        },
      );
      if (_retired) throw StateError('Startup observation retired');
      if (result != null && result.error == null) {
        _clearRecovery();
        return result.value as T;
      }

      final retry = Completer<void>();
      _retry = retry;
      _retryAction = onRetry;
      _state = settled == null
          ? StartupWaitState.slow
          : StartupWaitState.failed;
      notifyListeners();
      if (settled == null) {
        await Future.any([operation, retry.future]);
        // A late failure still needs consent to retry. It cannot cause a hot
        // loop of key writes just because its observation deadline passed.
        if (settled?.error != null && !retry.isCompleted && !_retired) {
          _state = StartupWaitState.failed;
          notifyListeners();
          await retry.future;
        }
      } else {
        await retry.future;
      }
      _retry = null;
      _retryAction = null;
      if (settled?.error != null) {
        operation = null;
        settled = null;
      }
    }
  }

  @override
  void dispose() {
    _retired = true;
    _clearRecovery();
    final retry = _retry;
    if (retry != null && !retry.isCompleted) retry.complete();
    super.dispose();
  }
}
