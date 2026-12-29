// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

typedef CloudGrantTokenSource = FutureOr<String?> Function();
const cloudServiceGrantHeader = 'X-Unbound-Service-Grant';

bool cloudGrantDestinationAllowed(Uri target, Uri trustedOrigin) =>
    target.scheme == 'wss' &&
    trustedOrigin.scheme == 'https' &&
    target.host == trustedOrigin.host &&
    (target.hasPort ? target.port : 443) == trustedOrigin.port &&
    target.userInfo.isEmpty &&
    trustedOrigin.userInfo.isEmpty;

/// Grant acquisition cannot veto an otherwise valid send. In production this
/// reads session memory; the bound also protects alternate/test adapters.
Future<Map<String, String>> cloudGrantHeaders(
  CloudGrantTokenSource? read,
) async {
  if (read == null) return const {};
  Future<String?> safeRead() async {
    try {
      return await read();
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.subscriptionCloudRefreshTimedOut
            : LogEvents.subscriptionCloudRefreshDegraded,
        fields: {
          'reason': LogValue.token('request_header'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            error is TimeoutException
                ? AppErrorCode.providerTimeout
                : AppErrorCode.asyncReadFailed,
          ),
        },
      );
      return null;
    }
  }

  final token = await boundedOr(
    safeRead(),
    fallback: null,
    within: const Duration(milliseconds: 500),
    onFailure: LogEvents.subscriptionCloudRefreshTimedOut,
    fields: {
      'reason': LogValue.token('request_header'),
      'errorRuntimeType': LogValue.errorType(TimeoutException('cloud_header')),
      'errorCode': LogValue.errorCode(AppErrorCode.providerTimeout),
    },
  );
  return token == null ? const {} : {cloudServiceGrantHeader: token};
}
