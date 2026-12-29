// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/failure_diagnosis.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Fixed operation names prevent protocol bodies becoming diagnostic tokens.
enum AddCodeOperation {
  availability,
  fetch,
  open,
  ticket,
  chain,
  offer,
  proof,
  ready,
  comparison,
  approval,
  receipt,
  rejection,
  reconcile,
  clipboard,
  screenAwake,
}

/// Contains only closed-set phase/type tokens and an HTTP status, never a
/// retained Dio request, response, cause, message or stack containing content.
typedef AddCodeTransportDetails = ({String phase, String dioType, int? status});

sealed class AddCodeTransportDiagnostic {
  AddCodeTransportDetails get details;
}

/// Keeps transport failures diagnosable without retaining request or response
/// content in the exception passed to the operation's reporting boundary.
final class AddCodeTransportFailure extends FormatException
    implements AddCodeTransportDiagnostic {
  const AddCodeTransportFailure(
    this.details, [
    super.message = 'add_code_transport_unavailable',
  ]);
  @override
  final AddCodeTransportDetails details;
}

/// Preserves an unknown transport outcome and safe diagnostic context without
/// retaining the underlying request, response or content-bearing cause.
final class AddCodeTransportTimeout extends TimeoutException
    implements AddCodeTransportDiagnostic {
  AddCodeTransportTimeout(this.details) : super('add_code_transport_unknown');
  @override
  final AddCodeTransportDetails details;
}

int _operationSequence = 0;

/// Local diagnostic correlation, unrelated to any protocol or secret identity.
int nextAddCodeOperationId() => ++_operationSequence;

/// The enclosing operation owns errors; exception messages are never exported.
void addCodeEvent(
  AddCodeOperation operation,
  String state, {
  Object? error,
  Duration elapsed = Duration.zero,
  int count = 0,
  int? operationId,
  bool? enabled,
  String? side,
  String? waitingFor,
  Duration? stageElapsed,
  Duration? sessionElapsed,
  Duration? pollInterval,
  Duration? remaining,
  String? outcome,
}) {
  AppLogger.instance.event(
    error != null && failureIsTimedOut(error)
        ? LogEvents.apiAddCodeTimedOut
        : error != null
        ? (state == 'blocked'
              ? LogEvents.apiAddCodeBlocked
              : LogEvents.apiAddCodeDegraded)
        : switch (state) {
            'started' => LogEvents.apiAddCodeStarted,
            'ok' => LogEvents.apiAddCodeOk,
            _ => LogEvents.apiAddCodeObserved,
          },
    fields: {
      'stage': LogValue.token('add_code_r6'),
      'operation': LogValue.token(operation.name),
      'state': LogValue.token(state),
      'durationMs': LogValue.elapsed(elapsed),
      'count': LogValue.count(count),
      if (operationId != null) 'operationId': LogValue.count(operationId),
      if (enabled != null) 'enabled': LogValue.flag(enabled),
      if (side != null) 'side': LogValue.token(side),
      if (waitingFor != null) 'waitingFor': LogValue.token(waitingFor),
      if (stageElapsed != null)
        'stageElapsedMs': LogValue.elapsed(stageElapsed),
      if (sessionElapsed != null)
        'sessionElapsedMs': LogValue.elapsed(sessionElapsed),
      if (pollInterval != null)
        'pollIntervalMs': LogValue.elapsed(pollInterval),
      if (remaining != null) 'remainingMs': LogValue.elapsed(remaining),
      if (outcome != null) 'outcome': LogValue.token(outcome),
      if (error is AddCodeTransportDiagnostic) ...{
        'transportPhase': LogValue.token(error.details.phase),
        'dioType': LogValue.token(error.details.dioType),
        if (error.details.status != null)
          'statusCode': LogValue.count(error.details.status!),
      },
      if (error != null) ...{
        'errorRuntimeType': LogValue.errorType(error),
        'reason': LogValue.token(_reason(error)),
        'errorCode': LogValue.errorCode(
          failureIsTimedOut(error)
              ? (operation == AddCodeOperation.availability
                    ? AppErrorCode.e2eAddCodeAvailabilityUnknown
                    : AppErrorCode.e2ePairingOutcomeUnknown)
              : error is FormatException &&
                    error.message == 'mailbox_unavailable'
              ? AppErrorCode.e2eAddCodeMailboxUnavailable
              : error is FormatException && error.message == 'invalid_proof'
              ? AppErrorCode.e2eAddCodeInvalidProof
              : error is LoggableError
              ? error.errorCode
              : AppErrorCode.e2eAddCodeUnavailable,
        ),
      },
    },
  );
}

String _reason(Object error) {
  if (failureIsTimedOut(error)) return 'timeout';
  if (error is! FormatException) return 'unavailable';
  return switch (error.message) {
    'bad_checksum' => 'bad_checksum',
    'mailbox_unavailable' => 'mailbox_unavailable',
    'invalid_code' => 'invalid_code',
    'limit_exceeded' => 'limit_exceeded',
    'pair_history_too_long' => 'pair_history_too_long',
    'scope_mismatch' => 'scope_mismatch',
    'invalid_shape' => 'invalid_shape',
    'invalid_signature' => 'invalid_signature',
    'invalid_proof' => 'invalid_proof',
    'pair_expired' => 'pair_expired',
    'pair_used' => 'pair_used',
    'work_busy' => 'work_busy',
    'forbidden' => 'forbidden',
    'clock_skew' => 'clock_skew',
    'stale_epoch' => 'stale_epoch',
    'comparison_required' => 'comparison_required',
    'idempotency_conflict' => 'idempotency_conflict',
    'recovery_blocked' => 'recovery_blocked',
    'protocol_conflict' => 'protocol_conflict',
    'upgrade_required' => 'upgrade_required',
    _ => 'unavailable',
  };
}
