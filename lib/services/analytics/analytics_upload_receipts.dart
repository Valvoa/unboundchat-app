// SPDX-License-Identifier: MIT
part of 'analytics_service.dart';

/// Local-only receipts for an upload outage and its eventual queue recovery.
extension AnalyticsUploadReceipts on AnalyticsService {
  void _noteSendFailure(
    Object error, {
    required String phase,
    Map<String, dynamic>? row,
  }) {
    final delay = _nextUploadRetryDelay();
    _remoteSendBlockedUntil = _clock().add(delay);
    final failure = AnalyticsUploadFailure.from(error);
    _offlineEpisodeLogged = true;
    _remoteUploadFailure = failure;
    _remoteUploadFailureStartedAt ??= _clock();
    _remoteUploadEpisodeRef ??= LogRef.uuid(const Uuid().v4());
    AppLogger.instance.event(
      failure.code == AnalyticsRpcFailureCode.timeout
          ? LogEvents.analyticsRemoteUploadTimedOut
          : LogEvents.analyticsRemoteUploadDegraded,
      fields: {
        'sourceFailureRef': LogValue.ref(_remoteUploadEpisodeRef!),
        'retryState': LogValue.token('queued'),
        'retryAfterMs': LogValue.elapsed(delay),
        'phase': LogValue.token(phase),
        'attempt': LogValue.count(
          phase == 'buffer_replay' || phase == 'retry'
              ? _uploadRetry.attempt
              : 1,
        ),
        'attempted': LogValue.count(row == null ? 0 : 1),
        'rowRef': LogValue.ref(LogRef.uuid(row?['client_row_id'])),
        'pending': LogValue.count(_logBuffer.length),
      },
      error: failure,
      releaseVisible: true,
    );
    _localDebugSink(
      'AnalyticsService: remote log send failed; code=${failure.errorCode}',
    );
    if (!_enabled || _uploadRetry.disposed || !_uploadRetry.foreground) {
      _stopUploadRetry(
        _uploadRetry.disposed
            ? 'disposed'
            : !_enabled
            ? 'consent_withdrawn'
            : 'background',
      );
    } else {
      _armUploadRetry();
    }
  }

  void _noteSendSuccess({int? drained, int duplicated = 0}) {
    // A successful new upload does not prove that the old backlog drained.
    if (_logBuffer.isNotEmpty) {
      _remoteSendBlockedUntil = null;
      return;
    }
    _stopUploadRetry('queue_empty');
    _remoteSendBlockedUntil = null;
    _uploadRetry.failures = 0;
    if (_offlineEpisodeLogged) {
      AppLogger.instance.event(
        LogEvents.analyticsRemoteUploadOk,
        fields: {
          'rpc': LogValue.token('record_app_log_v2'),
          'sourceFailureRef': LogValue.ref(_remoteUploadEpisodeRef!),
          'recoveredRpcCode': LogValue.name(_remoteUploadFailure!.code),
          'retryState': LogValue.token(
            drained == null ? 'accepted' : 'drained',
          ),
          'drained': LogValue.count(drained ?? 0),
          'duplicated': LogValue.count(duplicated),
          'pending': LogValue.count(_logBuffer.length),
          'elapsedMs': LogValue.elapsed(
            _clock().difference(_remoteUploadFailureStartedAt!),
          ),
        },
        releaseVisible: true,
      );
    }
    _offlineEpisodeLogged = false;
    _remoteUploadFailure = null;
    _remoteUploadEpisodeRef = null;
    _remoteUploadFailureStartedAt = null;
    _uploadRetry.attempt = 0;
  }
}
