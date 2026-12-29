// SPDX-License-Identifier: MIT
part of 'analytics_service.dart';

final class _UploadRetryState {
  Timer? timer;
  AppLifecycleListener? lifecycle;
  void Function()? removeConsentListener;
  bool foreground = true;
  bool disposed = false;
  int attempt = 0;
  int failures = 0;
  String? failingRow;
  int rowFailures = 0;
}

extension _AnalyticsUploadRetry on AnalyticsService {
  Future<String> _recordRemoteLogWithin(
    Map<String, dynamic> log, {
    required _RemoteReplayDeadline deadline,
    required String phase,
  }) async {
    final attempt = phase == 'buffer_replay' ? _uploadRetry.attempt : 1;
    final guardedCall = _recordRemoteLog(log).then<_RemoteRpcOutcome>(
      _RemoteRpcOutcome.recorded,
      onError: (Object error, StackTrace stackTrace) {
        final failure = AnalyticsUploadFailure.from(error);
        AppLogger.instance.event(
          failure.code == AnalyticsRpcFailureCode.timeout
              ? LogEvents.analyticsAsyncOperationTimedOut
              : LogEvents.analyticsAsyncOperationDegraded,
          fields: {
            'origin': LogValue.token('analytics_service'),
            'rpc': LogValue.token('record_app_log_v2'),
            'phase': LogValue.token(phase),
            'retryState': LogValue.token('queue_owner'),
            'attempt': LogValue.count(attempt),
            'attempted': LogValue.count(1),
            'pending': LogValue.count(_logBuffer.length),
            'rowRef': LogValue.ref(LogRef.uuid(log['client_row_id'])),
          },
          error: failure,
          releaseVisible: true,
        );
        return _RemoteRpcOutcome.failed(error, stackTrace);
      },
    );
    final outcome = await bounded<_RemoteRpcOutcome>(
      guardedCall,
      within: deadline.remaining,
      onTimeout: LogEvents.analyticsLogBufferDrainTimedOut,
      fields: {
        'phase': LogValue.token(phase),
        'attempt': LogValue.count(attempt),
        'attempted': LogValue.count(1),
        'pending': LogValue.count(_logBuffer.length),
        'rowRef': LogValue.ref(LogRef.uuid(log['client_row_id'])),
      },
    );
    final error = outcome.error;
    if (error != null) {
      Error.throwWithStackTrace(error, outcome.stackTrace!);
    }
    return outcome.result!;
  }

  void _startUploadLifecycle() {
    if (_uploadRetry.lifecycle != null || _uploadRetry.disposed) return;
    final state = WidgetsBinding.instance.lifecycleState;
    _uploadRetry.foreground =
        state == null || state == AppLifecycleState.resumed;
    _noteUploadLifecycle('startup');
    _uploadRetry.lifecycle = AppLifecycleListener(
      onStateChange: (state) {
        final foreground = state == AppLifecycleState.resumed;
        if (_uploadRetry.foreground == foreground) return;
        _uploadRetry.foreground = foreground;
        _noteUploadLifecycle('lifecycle');
        if (!_uploadRetry.foreground) {
          _stopUploadRetry('background');
          _toolFaultState.timer?.cancel();
          _toolFaultState.timer = null;
        } else {
          _armUploadRetry(reason: 'foreground');
          _armToolFaultFlush();
        }
      },
    );
    _uploadRetry.removeConsentListener = addConsentListener((enabled, epoch) {
      if (!enabled || !_enabled) {
        _stopUploadRetry('consent_withdrawn');
        _clearToolFaultState();
      }
    });
  }

  void _noteUploadLifecycle(String phase) {
    AppLogger.instance.event(
      LogEvents.analyticsRemoteUploadObserved,
      fields: {
        'phase': LogValue.token(phase),
        'retryState': LogValue.token('mode'),
        'foreground': LogValue.flag(_uploadRetry.foreground),
        'pending': LogValue.count(_logBuffer.length),
      },
      releaseVisible: true,
    );
  }

  Duration _nextUploadRetryDelay() {
    // Bound both the exponent and the delay during a long offline session.
    if (_uploadRetry.failures < 5) _uploadRetry.failures++;
    final seconds = 60 * (1 << (_uploadRetry.failures - 1));
    return Duration(seconds: seconds > 900 ? 900 : seconds);
  }

  void _armUploadRetry({String reason = 'failure'}) {
    if (_uploadRetry.timer != null ||
        _uploadRetry.disposed ||
        !_uploadRetry.foreground ||
        !_enabled ||
        !_emitRemotely ||
        !_initialized ||
        _bufferDrainActive ||
        !_hasRemoteTransport ||
        _logBuffer.isEmpty) {
      return;
    }
    if (_logBuffer.every(_toolFaultWindowOpen)) {
      _armToolFaultFlush();
      return;
    }
    final due = _remoteSendBlockedUntil ??= _clock().add(
      reason == 'foreground' ? Duration.zero : const Duration(minutes: 1),
    );
    final remaining = due.difference(_clock());
    final wait = remaining.isNegative ? Duration.zero : remaining;
    AppLogger.instance.event(
      LogEvents.analyticsRemoteUploadObserved,
      fields: {
        'retryState': LogValue.token('scheduled'),
        'reason': LogValue.token(reason),
        'retryAfterMs': LogValue.elapsed(wait),
        'attempt': LogValue.count(_uploadRetry.attempt + 1),
        'pending': LogValue.count(_logBuffer.length),
      },
      releaseVisible: true,
    );
    _toolFaultState.timer?.cancel();
    _toolFaultState.timer = null;
    _uploadRetry.timer = Timer(wait, () async {
      _uploadRetry.timer = null;
      if (!_enabled || _uploadRetry.disposed || !_uploadRetry.foreground) {
        _stopUploadRetry(
          _uploadRetry.disposed
              ? 'disposed'
              : !_enabled
              ? 'consent_withdrawn'
              : 'background',
        );
        return;
      }
      // Clear only the elapsed cooldown. A shared drain still owns its attempt.
      if (_remoteSendBlocked) {
        _armUploadRetry(reason: 'cooldown');
        return;
      }
      try {
        await _flushBuffer(
          deadline: _RemoteReplayDeadline(_remoteReplayDeadline),
        );
        // log-hygiene: ignore _noteSendFailure emits analytics.remote_upload.degraded or timedOut with typed codes
      } catch (error) {
        _noteSendFailure(error, phase: 'retry');
      } finally {
        _armUploadRetry();
      }
    });
  }

  void _stopUploadRetry(String reason) {
    if (_uploadRetry.timer == null && _remoteSendBlockedUntil == null) return;
    _uploadRetry.timer?.cancel();
    _uploadRetry.timer = null;
    AppLogger.instance.event(
      LogEvents.analyticsRemoteUploadObserved,
      fields: {
        'retryState': LogValue.token('stopped'),
        'reason': LogValue.token(reason),
        'attempt': LogValue.count(_uploadRetry.attempt),
        'pending': LogValue.count(_logBuffer.length),
      },
      releaseVisible: true,
    );
    if (reason == 'consent_withdrawn' || reason == 'disposed') {
      _remoteSendBlockedUntil = null;
    }
  }

  bool _retireBlockedRow(Map<String, dynamic> row, Object error) {
    final failure = AnalyticsUploadFailure.from(error);
    final rowId = row['client_row_id'] as String;
    if (!failure.isPermanentDatabaseFailure) {
      _uploadRetry.failingRow = null;
      _uploadRetry.rowFailures = 0;
      return false;
    }
    _uploadRetry.rowFailures = _uploadRetry.failingRow == rowId
        ? _uploadRetry.rowFailures + 1
        : 1;
    _uploadRetry.failingRow = rowId;
    if (_uploadRetry.rowFailures < 3 || !_enabled || _uploadRetry.disposed) {
      return false;
    }
    final rowFailures = _uploadRetry.rowFailures;
    _removeBufferedRow(row);
    AppLogger.instance.event(
      LogEvents.analyticsRemoteUploadBlocked,
      fields: {
        'phase': LogValue.token('buffer_replay'),
        'reason': LogValue.token('permanent_row_failure'),
        'attempt': LogValue.count(_uploadRetry.attempt),
        'attempted': LogValue.count(1),
        'rowFailures': LogValue.count(rowFailures),
        'rowRef': LogValue.ref(LogRef.uuid(rowId)),
        'dropped': LogValue.count(1),
        'pending': LogValue.count(_logBuffer.length),
      },
      error: failure,
      releaseVisible: true,
    );
    _remoteSendBlockedUntil = null;
    _uploadRetry.failures = 0;
    return true;
  }
}
