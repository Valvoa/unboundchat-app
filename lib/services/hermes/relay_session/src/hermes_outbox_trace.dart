// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../../core/utils/log_ref.dart';
import '../../../../features/hermes/hermes_messenger.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_event.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../../hermes_relay_media.dart';

final outboxTraceKey = Object();

enum HermesOutboxMediaPhase { context, verify, status, upload, submit }

/// One content-free receipt for every claimed attempt, including stale owners.
final class HermesOutboxTrace {
  HermesOutboxTrace(this.attempt, this.protocolVersion) {
    emit(LogEvents.syncHermesOutboxStarted, 'started', 'claimed');
  }

  final HermesOutboxAttemptFence attempt;
  final int protocolVersion;
  final watch = Stopwatch()..start();
  String kind = 'unknown';
  String outcome = 'released';
  String reason = 'owner_changed';
  Object? error;
  int? statusCode;
  HermesOutboxMediaPhase? mediaPhase;
  HermesRelayMediaActionState? mediaStatus;

  static HermesOutboxTrace? get current =>
      Zone.current[outboxTraceKey] as HermesOutboxTrace?;

  void record(HermesOutboxOutcome result, bool applied) {
    outcome = !applied
        ? 'released'
        : switch (result.kind) {
            HermesOutboxOutcomeKind.accepted => 'ok',
            HermesOutboxOutcomeKind.temporaryFailure => 'retryable',
            _ => 'permanent',
          };
    reason = !applied
        ? 'stale_fence'
        : result.reasonCode == null
        ? 'accepted'
        : enumToken(result.reasonCode!.name);
  }

  void emit(LogEvent event, String result, String code) {
    final capturedError = error;
    final phase = mediaPhase;
    final status = mediaStatus;
    AppLogger.instance.event(
      event,
      fields: {
        'messageId': LogValue.ref(LogRef.rowId(attempt.localMessageId)),
        'clientMessageId': LogValue.ref(LogRef.uuid(attempt.clientMessageId)),
        'gatewayId': LogValue.ref(LogRef.gateway(attempt.gatewayId)),
        'attempt': LogValue.count(attempt.retryCount),
        'protocolVersion': LogValue.count(protocolVersion),
        'kind': LogValue.token(kind),
        'outcome': LogValue.token(result),
        'reason': LogValue.token(code),
        'elapsedMs': LogValue.elapsed(watch.elapsed),
        if (statusCode != null) 'statusCode': LogValue.number(statusCode!),
        if (result != 'started' && result != 'ok' && capturedError != null) ...{
          ...asyncFailureFields(
            capturedError,
            source: 'hermes_relay_outbox',
            operation: 'send',
            category: 'sync',
          ),
          'errorRuntimeType': LogValue.errorType(capturedError),
        },
        if (phase != null) 'phase': LogValue.token(phase.name),
        if (status != null) 'status': LogValue.token(status.wireName),
      },
    );
  }

  void complete() => emit(
    switch (outcome) {
      'ok' => LogEvents.syncHermesOutboxOk,
      'permanent' => LogEvents.syncHermesOutboxFailed,
      'retryable' when reason == 'timed_out' =>
        LogEvents.syncHermesOutboxTimedOut,
      'retryable' => LogEvents.syncHermesOutboxDegraded,
      _ => LogEvents.syncHermesOutboxCancelled,
    },
    outcome,
    reason,
  );
}
