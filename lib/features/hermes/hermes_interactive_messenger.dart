// SPDX-License-Identifier: MIT
import 'hermes_prompt.dart';

enum HermesPromptPendingState { sending, submitUnknown, failed }

enum HermesPromptAnswerFailureReason {
  ambiguousTransport,
  staleCapabilityProfile,
  deviceGenerationMismatch,
  localAdmissionInvalidated,
  knownRejection,
}

final class HermesPendingPromptAnswer {
  const HermesPendingPromptAnswer({
    required this.answerId,
    required this.optionId,
    required this.deviceId,
    required this.deviceGeneration,
    required this.state,
    required this.attemptFence,
    required this.retryCount,
    required this.hadAmbiguousAttempt,
    required this.failureReason,
    required this.restoreQuarantined,
  });

  final String answerId;
  final String optionId;
  final String deviceId;
  final String deviceGeneration;
  final HermesPromptPendingState state;
  final int attemptFence;
  final int retryCount;
  final bool hadAmbiguousAttempt;
  final HermesPromptAnswerFailureReason? failureReason;
  final bool restoreQuarantined;
}

final class HermesPromptAnswerTarget {
  const HermesPromptAnswerTarget({
    required this.localMessageId,
    required this.messageBindingId,
    required this.gatewayId,
    required this.channelId,
    required this.promptMessageId,
    required this.prompt,
    this.localPreparationReady = false,
    this.appliedSequence = 0,
  });

  final int localMessageId;
  final int messageBindingId;
  final String gatewayId;
  final String channelId;
  final String promptMessageId;
  final HermesPrompt prompt;

  /// Read-only local row eligibility; unknown/custom targets fail closed.
  final bool localPreparationReady;

  /// Refresh from this reviewed projection even if catch-up has moved ahead.
  final int appliedSequence;

  /// Snapshot eligibility only; the repository still validates before writing.
  bool permitsAnswerPreparation(String optionId, {bool retry = false}) =>
      localPreparationReady &&
      prompt.state == HermesPromptState.open &&
      prompt.ownerEvidence == HermesPromptOwnerEvidence.matching &&
      prompt.selectedOptionId == null &&
      (prompt.pendingAnswer == null ||
          (retry &&
              !prompt.pendingAnswer!.restoreQuarantined &&
              prompt.pendingAnswer!.optionId == optionId &&
              prompt.pendingAnswer!.state !=
                  HermesPromptPendingState.sending)) &&
      prompt.options.any((option) => option.id == optionId);
}

/// One atomically claimed HTTP attempt for a stable prompt-answer identity.
final class HermesPromptAnswerAttempt {
  const HermesPromptAnswerAttempt({
    required this.target,
    required this.answerId,
    required this.optionId,
    required this.deviceId,
    required this.deviceGeneration,
    required this.attemptFence,
    required this.retryCount,
    required this.hadAmbiguousAttempt,
    required this.claimed,
  });

  final HermesPromptAnswerTarget target;
  final String answerId;
  final String optionId;
  final String deviceId;
  final String deviceGeneration;
  final int attemptFence;
  final int retryCount;
  final bool hadAmbiguousAttempt;
  final bool claimed;
}

enum HermesPromptAnswerOutcomeKind { accepted, unknown, notSent, rejected }

/// Persistence outcome for one prompt HTTP attempt.
final class HermesPromptAnswerOutcome {
  const HermesPromptAnswerOutcome._({
    required this.kind,
    this.eventId,
    this.sequence,
    this.failureReason,
    this.promptOutdated = false,
  });

  const HermesPromptAnswerOutcome.accepted({
    required String eventId,
    required int sequence,
  }) : this._(
         kind: HermesPromptAnswerOutcomeKind.accepted,
         eventId: eventId,
         sequence: sequence,
       );

  const HermesPromptAnswerOutcome.unknown()
    : this._(kind: HermesPromptAnswerOutcomeKind.unknown);

  const HermesPromptAnswerOutcome.notSent()
    : this._(
        kind: HermesPromptAnswerOutcomeKind.notSent,
        failureReason:
            HermesPromptAnswerFailureReason.localAdmissionInvalidated,
      );

  const HermesPromptAnswerOutcome.rejected(
    HermesPromptAnswerFailureReason reason, {
    bool promptOutdated = false,
  }) : this._(
         kind: HermesPromptAnswerOutcomeKind.rejected,
         failureReason: reason,
         promptOutdated: promptOutdated,
       );

  final HermesPromptAnswerOutcomeKind kind;
  final String? eventId;
  final int? sequence;
  final HermesPromptAnswerFailureReason? failureReason;
  final bool promptOutdated;
}

enum HermesPromptAnswerActionState {
  /// No answer call was delegated; this does not assert valid authority.
  notAttempted,

  /// Readiness temporarily blocked the action before durable preparation.
  /// This invocation reserved no answer identity and sent no request.
  preparationNotStarted,
  submitted,
  submitUnknown,
  failed,
  unavailable,
}

final class HermesPromptAnswerActionResult {
  const HermesPromptAnswerActionResult({
    required this.state,
    this.answerId,
    this.reason,
    this.connectorCode,
    this.error,
  });

  final HermesPromptAnswerActionState state;
  final String? answerId;

  /// Source-declared diagnostic tokens; never prompt or option text.
  final String? reason;
  final String? connectorCode;
  final Object? error;
}

enum HermesLiveStopState { requested, disconnected, unknown, unavailable }

final class HermesLiveStopResult {
  const HermesLiveStopResult({
    required this.state,
    required this.clientActionId,
  });

  final HermesLiveStopState state;
  final String? clientActionId;
}

/// Durable prompt surface implemented by the concrete Hermes repository.
abstract interface class HermesInteractiveMessengerRepository {
  Future<HermesPromptAnswerTarget> loadPromptAnswerTarget(
    int promptLocalMessageId,
  );

  Future<HermesPromptAnswerAttempt> preparePromptAnswer({
    required HermesPromptAnswerTarget target,
    required String optionId,
    required String deviceId,
    required String deviceGeneration,
  });

  Future<List<HermesPromptAnswerAttempt>> claimResumablePromptAnswers({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
  });

  Future<bool> finishPromptAnswerAttempt(
    HermesPromptAnswerAttempt attempt,
    HermesPromptAnswerOutcome outcome,
  );

  Future<void> recoverInterruptedPromptAnswers();
}

/// Feature-facing actions supplied by the live relay session when ready.
abstract interface class HermesInteractiveMessenger {
  Future<HermesPromptAnswerActionResult> answerPrompt({
    required int promptLocalMessageId,
    required String optionId,
  });

  Future<HermesLiveStopResult> requestLiveStop({required int conversationId});
}
