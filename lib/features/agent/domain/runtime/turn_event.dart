// SPDX-License-Identifier: MIT
import 'session_message.dart';

enum TurnKind { live, child, review, scheduled, curator }

enum TurnStopReason {
  outputLimit,
  networkInterrupted,
  completed,
  iterationCapSummary,
  iterationCapNoSummary,
  cancelled,
  interrupted,
  modelFailed,
  contextOverflow,
  contentPolicy,
  persistenceFailed,
  guardrailHalt,
  budgetBlocked,
  accountChanged,
  consentBlocked,
  pauseSettled,

  // Persisted by name, never by ordinal. Keep existing names stable for sync
  // and backup readers, which preserve unknown statusReason strings.
  timeCapSummary,
  timeCapNoSummary,

  /// Active work ended and the turn delivered its best available report.
  budgetExhausted,

  /// The facade fenced a turn that did not settle after its budget.
  watchdogSettled,
}

class TurnOutcomeSummary {
  const TurnOutcomeSummary({
    required this.reason,
    required this.iterationsUsed,
    required this.toolCallCount,
    this.errorCode,
  });
  final TurnStopReason reason;
  final int iterationsUsed;
  final int toolCallCount;
  final String? errorCode;
}

sealed class TurnEvent {
  const TurnEvent({required this.runId, required this.at});
  final int runId;
  final DateTime at;
}

final class TurnStarted extends TurnEvent {
  const TurnStarted({required super.runId, required super.at});
}

final class ModelCallStarted extends TurnEvent {
  const ModelCallStarted({
    required super.runId,
    required super.at,
    required this.iteration,
    required this.modelId,
    required this.attempt,
    this.isGraceCall = false,
    this.isFallback = false,
  });
  final int iteration;
  final String modelId;
  final int attempt;
  final bool isGraceCall;
  final bool isFallback;
}

final class AssistantTextDelta extends TurnEvent {
  const AssistantTextDelta({
    required super.runId,
    required super.at,
    required this.iteration,
    required this.delta,
  });
  final int iteration;
  final String delta;
}

final class ReasoningDelta extends TurnEvent {
  const ReasoningDelta({
    required super.runId,
    required super.at,
    required this.iteration,
    required this.delta,
  });
  final int iteration;
  final String delta;
}

final class ServerToolActivityEvent extends TurnEvent {
  const ServerToolActivityEvent({
    required super.runId,
    required super.at,
    required this.iteration,
    required this.count,
    required this.queries,
  });
  final int iteration;
  final int count;
  final List<String> queries;
}

final class SessionRowsPersisted extends TurnEvent {
  const SessionRowsPersisted({
    required super.runId,
    required super.at,
    required this.messageIds,
  });
  final List<int> messageIds;
}

final class ToolCallStarted extends TurnEvent {
  const ToolCallStarted({
    required super.runId,
    required super.at,
    required this.toolCallId,
    required this.toolName,
  });
  final String toolCallId;
  final String toolName;
}

final class ToolCallFinished extends TurnEvent {
  const ToolCallFinished({
    required super.runId,
    required super.at,
    required this.toolCallId,
    required this.toolName,
    required this.outcome,
  });
  final String toolCallId;
  final String toolName;
  final SessionToolOutcome outcome;
}

final class SteerAccepted extends TurnEvent {
  const SteerAccepted({
    required super.runId,
    required super.at,
    required this.messageId,
  });
  final int messageId;
}

final class CompressionStarted extends TurnEvent {
  const CompressionStarted({required super.runId, required super.at});
}

final class CompressionFinished extends TurnEvent {
  const CompressionFinished({
    required super.runId,
    required super.at,
    required this.applied,
    required this.deactivatedRows,
  });
  final bool applied;
  final int deactivatedRows;
}

final class RetryScheduled extends TurnEvent {
  const RetryScheduled({
    required super.runId,
    required super.at,
    required this.attempt,
    required this.delay,
    required this.reasonCode,
  });
  final int attempt;
  final Duration delay;
  final String reasonCode;
}

final class FallbackActivated extends TurnEvent {
  const FallbackActivated({
    required super.runId,
    required super.at,
    required this.fromModelId,
    required this.toModelId,
  });
  final String fromModelId;
  final String toModelId;
}

final class GraceCallStarted extends TurnEvent {
  const GraceCallStarted({required super.runId, required super.at});
}

final class TurnFinished extends TurnEvent {
  const TurnFinished({
    required super.runId,
    required super.at,
    required this.summary,
  });
  final TurnOutcomeSummary summary;
}
