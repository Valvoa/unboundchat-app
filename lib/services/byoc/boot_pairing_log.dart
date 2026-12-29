// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import 'byoc_models.dart';
import 'boot_admission.dart';
import 'boot_pairing_diagnostics.dart';
import '../logging/app_logger.dart';
import '../logging/failure_diagnosis.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Existing Hermes events carry a bounded operation and phase, never content.
void bootPairingLog(
  String operation,
  String state, {
  Object? error,
  Duration? elapsed,
  String? operationId,
  int? count,
  String? problem,
  String? stage,
  int? httpStatus,
  bool httpStep = false,
  bool? resourceCreated,
}) {
  final timedOut =
      error is TimeoutException ||
      error is ByocException && error.timedOut ||
      error is ByocBootstrapException && error.timedOut;
  final status = error is ByocException ? error.httpStatus : httpStatus;
  AppLogger.instance.event(
    error == null ||
            BootPairingDiagnostics.current != null &&
                !BootPairingDiagnostics.current!.reports(operation)
        ? LogEvents.apiHermesPathObserved
        : timedOut
        ? LogEvents.apiHermesConnectTimedOut
        : LogEvents.apiProviderFailed,
    fields: {
      ...?BootPairingDiagnostics.current?.fields,
      'operation': LogValue.token(operation),
      'state': LogValue.token(timedOut ? 'timedOut' : state),
      'mode': LogValue.token('boot_pairing_v1'),
      if (problem != null) 'problem': LogValue.token(problem),
      if (stage != null) 'stage': LogValue.token(stage),
      if (resourceCreated != null) ...{
        'resourceCreated': LogValue.flag(resourceCreated),
        'origin': LogValue.token(
          error is ByocException &&
                  (error.fromBootRelay || error.relayError != null)
              ? 'boot_relay'
              : error is ByocException &&
                    (error.httpStatus != null || error.providerCode != null)
              ? 'cloud_provider'
              : 'local',
        ),
      },
      if (operationId != null)
        'operationId': LogValue.ref(LogRef.opaque(operationId)),
      if (count != null) 'count': LogValue.count(count),
      if (elapsed != null) 'elapsedMs': LogValue.elapsed(elapsed),
      if (error != null) 'causeType': LogValue.errorType(error),
      if (error != null) 'errorRuntimeType': LogValue.errorType(error),
      if (status != null) 'httpStatus': LogValue.number(status),
      if (resourceCreated != null || httpStep || status != null)
        'httpStatusClass': LogValue.token(
          status == null ? 'unknown' : '${status ~/ 100}xx',
        ),
      if (httpStep || error is ByocException && error.providerCode != null)
        'providerCode': LogValue.token(
          error is ByocException ? error.providerCode ?? 'unknown' : 'none',
        ),
      if (bootRelayError(error) case final relayError?)
        'relayError': LogValue.token(relayError),
      if (error != null)
        'reason': LogValue.token(
          bootFailureReason(error, operation: operation),
        ),
      if (error != null)
        'errorCode': LogValue.errorCode(
          bootFailureCode(error, operation: operation),
        ),
    },
  );
}

/// Protocol errors are fixed wire codes, never arbitrary exception payloads.
String bootFailureReason(Object error, {String? operation}) {
  final retained = BootPairingDiagnostics.current?.reasonFor(error);
  if (retained != null) return retained;
  if (error is BootAdmissionException) return error.reason.token;
  if (error is ByocException &&
      error.failure == ByocFailure.permissionMissing) {
    return operation?.contains('_delete') == true
        ? 'delete_permission_missing'
        : 'permission_missing';
  }
  final relayError = bootRelayError(error);
  if (relayError != null &&
      relayError != 'other' &&
      relayError != 'unparseable') {
    return relayError;
  }
  if (error is FormatException) {
    return switch (error.message) {
      'BYOC user data exceeds provider limit' => 'user_data_limit',
      'invalid_signature' => 'invalid_signature',
      'invalid_key' => 'invalid_key',
      'recipient_mismatch' => 'recipient_mismatch',
      'limit_exceeded' => 'limit_exceeded',
      'candidate_rejected' => 'candidate_rejected',
      'untrusted_signer' => 'untrusted_signer',
      'pair_expired' => 'pair_expired',
      'pair_used' => 'pair_used',
      'invalid_shape' => 'invalid_shape',
      'invalid_encoding' => 'invalid_encoding',
      'recovery_blocked' => 'recovery_blocked',
      'downgrade_refused' => 'downgrade_refused',
      _ => 'protocol_rejected',
    };
  }
  return error is ByocException
      ? error.errorCode == AppErrorCode.byocUnknown
            ? 'unclassified_byoc_failure'
            : error.reason
      : error is TimeoutException
      ? 'deadline_unknown'
      : diagnoseFailure(
          error,
          fallbackCode: AppErrorCode.byocOperationFailed,
        ).reason;
}

/// Preserve typed causes; a protocol refusal must not collapse to byoc_unknown.
String bootFailureCode(Object error, {String? operation}) {
  if (error is ByocException && error.timedOut) {
    return AppErrorCode.providerTimeout;
  }
  if (error is FormatException) {
    final reason = bootFailureReason(error);
    return switch (reason) {
      'user_data_limit' => AppErrorCode.byocUserDataLimit,
      'invalid_signature' => AppErrorCode.bootInvalidSignature,
      'invalid_key' => AppErrorCode.bootInvalidKey,
      'recipient_mismatch' => AppErrorCode.bootRecipientMismatch,
      'recovery_blocked' => AppErrorCode.bootRecoveryBlocked,
      _ =>
        BootRelayError.fromCode(reason).errorCode ??
            AppErrorCode.bootProtocolRejected,
    };
  }
  final code = diagnoseFailure(
    error,
    fallbackCode: AppErrorCode.byocOperationFailed,
  ).code;
  if (code != AppErrorCode.byocUnknown) return code;
  // The journal lease encloses cloud effects too; its wrapper is not evidence
  // that an unknown exception came from disk.
  return operation == 'byoc_journal' ? AppErrorCode.byocOperationFailed : code;
}

/// Only typed, allowlisted refusal tokens survive the HTTP boundary.
String? bootRelayError(Object? error) => switch (error) {
  ByocException(:final relayError) => relayError?.token,
  BootAdmissionException(
    :final failure,
    reason: BootAdmissionReason.relayRejected,
  ) =>
    failure.code,
  _ => null,
};
