// SPDX-License-Identifier: MIT
part of 'sync_scheduler.dart';

void _recordResult(SyncScheduler owner, SyncResult result) {
  if (pausesSyncForSubscription(result.reason)) {
    // This has its own pause/recovery policy, rather than a retry deadline.
    owner._resetProgressBackoff();
    return;
  }
  final previous = owner._previousResult;
  final progressed =
      result.pushedCount > 0 ||
      result.pulledCount > 0 ||
      (previous != null &&
          (previous.remainingWork != result.remainingWork ||
              previous.remainingPendingCount != result.remainingPendingCount ||
              previous.quarantined.length != result.quarantined.length));
  if (progressed || (result.success && !result.isDegraded)) {
    owner._resetProgressBackoff();
  } else {
    owner._noProgressAttempts = (owner._noProgressAttempts + 1).clamp(1, 6);
    AppLogger.instance.event(
      LogEvents.syncScheduleDecisionTrace,
      fields: {
        'reason': LogValue.token('no_progress_backoff'),
        'attempt': LogValue.count(owner._noProgressAttempts),
        'backoff': LogValue.elapsed(owner.retryDelay),
      },
    );
  }
  owner._previousResult = result;
}

void _logQuickPushStarted(int pendingCount) {
  AppLogger.instance.event(
    LogEvents.syncPushBatchStarted,
    fields: {
      'mode': LogValue.token('quick'),
      'pendingCount': LogValue.count(pendingCount),
    },
  );
}
