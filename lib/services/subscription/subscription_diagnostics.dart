// SPDX-License-Identifier: MIT
import 'package:unbound_platform/unbound_platform.dart';

import '../../core/errors/exceptions.dart';
import '../logging/failure_diagnostics.dart';
import '../logging/log_event.dart';
import '../logging/log_fields.dart';

/// The native adapter retains purchases_flutter enum names, not its numeric
/// PlatformException codes. Classify that evidence without inspecting messages
/// or changing purchase results. Unknown codes keep the operation's fallback.
FailureDiagnostic subscriptionStoreDiagnostic(
  Object error, {
  String fallbackCode = AppErrorCode.subscriptionReadFailed,
}) {
  if (error is BillingException && error.status == PlatformStatus.failed) {
    final diagnosis = switch (error.code) {
      'storeProblemError' ||
      'productNotAvailableForPurchaseError' ||
      'unsupportedError' ||
      'featureNotSupportedWithStoreKit1' => (
        'store_unavailable',
        AppErrorCode.subscriptionStoreUnavailable,
        LogOutcome.blocked,
      ),
      'productRequestTimeout' => (
        'deadline_exceeded',
        AppErrorCode.subscriptionReadOutcomeUnknown,
        LogOutcome.timedOut,
      ),
      'apiEndpointBlocked' => (
        'network_unavailable',
        AppErrorCode.subscriptionNetworkUnavailable,
        LogOutcome.degraded,
      ),
      'invalidAppUserIdError' => (
        'store_configuration',
        AppErrorCode.subscriptionStoreConfiguration,
        LogOutcome.failed,
      ),
      'invalidAppleSubscriptionKeyError' => (
        'store_credentials_invalid',
        AppErrorCode.subscriptionStoreCredentialsInvalid,
        LogOutcome.failed,
      ),
      'insufficientPermissionsError' => (
        'permission_denied',
        AppErrorCode.subscriptionPermissionDenied,
        LogOutcome.failed,
      ),
      'unexpectedBackendResponseError' ||
      'customerInfoError' ||
      'signatureVerificationFailed' => (
        'invalid_response',
        AppErrorCode.subscriptionResponseInvalid,
        LogOutcome.failed,
      ),
      _ => null,
    };
    if (diagnosis != null) {
      return FailureDiagnostic(
        reason: diagnosis.$1,
        errorCode: diagnosis.$2,
        outcome: diagnosis.$3,
        cause: error,
        // Only the fixed enum names matched above can reach telemetry.
        // Spell out the StoreKit version: a long mixed-case field with a digit
        // resembles a credential to the exported-log entropy redactor.
        providerCode: error.code == 'featureNotSupportedWithStoreKit1'
            ? 'storekit_one_unsupported'
            : enumToken(error.code),
      );
    }
  }
  return FailureDiagnostic.subscription(error, fallbackCode: fallbackCode);
}
