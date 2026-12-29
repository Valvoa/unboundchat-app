// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:http/http.dart' as http;

import '../sync/connector_metadata_sync_models.dart';
import 'google_connector_auth_models.dart';

/// Single Google API error mapper shared by the metadata sync clients and
/// the on-demand Gmail/Contacts search clients.
///
/// The googleapis package generates a distinct `DetailedApiRequestError`
/// class per API library, so structured detail (HTTP `status` and the first
/// `errors[].reason` token) is extracted dynamically. Only the sanitized
/// status int and reason enum token ever leave this function — never error
/// message bodies.
ConnectorMetadataSyncException mapGoogleApiError(Object error) {
  if (error is ConnectorMetadataSyncException) return error;
  if (error is ConnectorMetadataSyncCancelled) {
    return const ConnectorMetadataSyncException(
      ConnectorMetadataSyncErrorType.cancelled,
    );
  }
  if (error is GoogleConnectorAuthException) {
    return ConnectorMetadataSyncException(authSyncErrorType(error.type));
  }
  if (error is TimeoutException || error is http.ClientException) {
    return const ConnectorMetadataSyncException(
      ConnectorMetadataSyncErrorType.transientNetwork,
    );
  }

  final detail = _googleErrorDetail(error);
  final status = detail.status;
  final reason = sanitizeConnectorErrorReason(detail.reason);
  final reasonLower = reason?.toLowerCase();

  if (status == 429 ||
      _isRateLimitReason(reasonLower) ||
      _messageMentionsRateLimit(detail.message)) {
    return ConnectorMetadataSyncException(
      ConnectorMetadataSyncErrorType.rateLimited,
      status: status,
      reason: reason,
    );
  }
  if (status == 403) {
    if (reasonLower == 'accessnotconfigured' ||
        reasonLower == 'service_disabled' ||
        _messageMentionsApiDisabled(detail.message)) {
      return ConnectorMetadataSyncException(
        ConnectorMetadataSyncErrorType.apiDisabled,
        status: status,
        reason: reason,
      );
    }
    return ConnectorMetadataSyncException(
      ConnectorMetadataSyncErrorType.permissionDenied,
      status: status,
      reason: reason,
    );
  }
  if (status == 401) {
    return ConnectorMetadataSyncException(
      ConnectorMetadataSyncErrorType.authUnavailable,
      status: status,
      reason: reason,
    );
  }
  return ConnectorMetadataSyncException(
    ConnectorMetadataSyncErrorType.providerError,
    status: status,
    reason: reason,
  );
}

/// Runs [action], translating any thrown Google API error into a
/// [ConnectorMetadataSyncException]. Cancellations pass through untouched so
/// callers can convert them to their own cancellation type.
Future<T> guardGoogleApiErrors<T>(Future<T> Function() action) async {
  try {
    return await action();
  } on ConnectorMetadataSyncCancelled {
    rethrow;
  } catch (error) {
    throw mapGoogleApiError(error);
  }
}

ConnectorMetadataSyncErrorType authSyncErrorType(
  GoogleConnectorAuthErrorType type,
) {
  return switch (type) {
    GoogleConnectorAuthErrorType.notConnected =>
      ConnectorMetadataSyncErrorType.notConnected,
    GoogleConnectorAuthErrorType.scopeMissing =>
      ConnectorMetadataSyncErrorType.scopeMissing,
    GoogleConnectorAuthErrorType.authUnavailable =>
      ConnectorMetadataSyncErrorType.authUnavailable,
    GoogleConnectorAuthErrorType.transientNetwork =>
      ConnectorMetadataSyncErrorType.transientNetwork,
    GoogleConnectorAuthErrorType.providerError ||
    GoogleConnectorAuthErrorType.userCancelled =>
      ConnectorMetadataSyncErrorType.providerError,
  };
}

({int? status, String? reason, String? message}) _googleErrorDetail(
  Object error,
) {
  final dynamic dynamicError = error;
  int? status;
  String? reason;
  String? message;
  // Each property is probed independently: plain ApiRequestError carries only
  // `message`, DetailedApiRequestError adds `status` and `errors`.
  try {
    final rawStatus = dynamicError.status;
    if (rawStatus is int) status = rawStatus;
  } catch (_) {}
  try {
    final rawMessage = dynamicError.message;
    if (rawMessage is String) message = rawMessage;
  } catch (_) {}
  try {
    final errors = dynamicError.errors;
    if (errors is Iterable) {
      for (final dynamic detail in errors) {
        final rawReason = detail.reason;
        if (rawReason is String && rawReason.isNotEmpty) {
          reason = rawReason;
          break;
        }
      }
    }
  } catch (_) {}
  return (status: status, reason: reason, message: message);
}

bool _isRateLimitReason(String? reasonLower) {
  return reasonLower == 'ratelimitexceeded' ||
      reasonLower == 'userratelimitexceeded' ||
      reasonLower == 'quotaexceeded' ||
      reasonLower == 'dailylimitexceeded';
}

bool _messageMentionsRateLimit(String? message) {
  if (message == null) return false;
  final lower = message.toLowerCase();
  return lower.contains('rate limit') || lower.contains('quota');
}

/// Newer-style Google APIs (e.g. People) report a disabled API through the
/// error message rather than a reason token. The message is inspected for
/// classification only and never stored or logged.
bool _messageMentionsApiDisabled(String? message) {
  if (message == null) return false;
  final lower = message.toLowerCase();
  return lower.contains('has not been used in project') ||
      lower.contains('it is disabled') ||
      lower.contains('service_disabled') ||
      lower.contains('api not enabled');
}
