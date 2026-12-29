// SPDX-License-Identifier: MIT
import 'package:supabase_flutter/supabase_flutter.dart';

import 'remote_blob_store.dart';
import 'sync_log.dart';
import 'sync_types.dart';

/// Returns the typed auth failure when a refresh received a retryable response.
AuthException? syncPushRefreshFailure(Object? error) {
  if (error == null) return null;
  final unwrapped = SyncLog.unwrapCause(error);
  final cause = unwrapped is RemoteBlobStoreException
      ? unwrapped.cause
      : unwrapped;
  if (cause is AuthRetryableFetchException) {
    final status = int.tryParse(cause.statusCode ?? '');
    if (status != null && status >= 500 && status <= 599) return cause;
  }
  if (cause is AuthApiException &&
      cause.statusCode == '429' &&
      cause.code == 'over_request_rate_limit') {
    return cause;
  }
  return null;
}

/// Carrier used by push loops to defer remaining work after a refresh failure.
AuthException? deferredPushRefreshFailure(Object? error) {
  if (error case SyncReasonException(
    reason: SyncStatusReason.pendingRetry,
    :final cause,
  )) {
    return syncPushRefreshFailure(cause);
  }
  return null;
}
