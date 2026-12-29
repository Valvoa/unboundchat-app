// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/database/tables.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../data/providers/agent_run_state_provider.dart';

/// The honest, user-facing state of one v2 turn.
enum RuntimeTurnPhase {
  /// The model or a tool is working.
  working,

  /// Stop was pressed and the turn is winding down.
  stopping,

  /// Blocked on the user: a permission, a draft, a question or a browser.
  waitingForUser,

  /// Finished with an answer.
  completed,

  /// Hit the iteration cap; the answer is the grace-call summary.
  iterationCapSummary,

  /// Hit the iteration cap and the summary call produced nothing.
  iterationCapNoSummary,

  /// Hit a time budget; the answer sums up the work so far.
  timeCapSummary,

  /// Hit a time budget without a final answer.
  timeCapNoSummary,

  /// The user stopped it.
  cancelled,

  /// The app ended it mid-flight (process death or a lifecycle fence).
  interrupted,

  /// Ended with an error.
  failed,
}

/// Why a failed turn ended, mapped from the run's status reason (§5.1).
enum RuntimeFailureReason {
  auth,
  model,
  modelUnavailable,

  /// The provider refused the request itself (HTTP 400); nothing was retried.
  invalidRequest,
  freeTierRejected,

  /// The free service refused the app's own credential, not a user key.
  freeTierAppVerification,
  context,
  freeTierContext,
  contentPolicy,
  storage,
  repeating,
  budget,
  account,
  consent,
  background,
  unknown,
}

/// A turn's phase plus the precise failure reason when there is one.
class RuntimeTurnStatus {
  /// Creates a status.
  const RuntimeTurnStatus(this.phase, {this.failureReason, this.waitKind});

  /// Resolves the status from the run the chat card already watches.
  factory RuntimeTurnStatus.fromTimeline(
    AgentRunTimelineState state, {
    bool waitingForChild = false,
    Map<String, dynamic>? metadata,
    String? childWaitKind,
  }) {
    final run = state.run;
    if (run == null) return const RuntimeTurnStatus(RuntimeTurnPhase.failed);
    final reason = state.statusReason;
    switch (run.status) {
      case AgentRunStatus.queued || AgentRunStatus.running:
        if (state.status == AgentRunFeatureStatus.cancelling) {
          return const RuntimeTurnStatus(RuntimeTurnPhase.stopping);
        }
        final waitKind =
            runtimeUserWaitKind(
              state,
              metadata ?? _runMetadata(run.metadata),
            ) ??
            childWaitKind;
        final waiting =
            waitKind != null ||
            waitingForChild ||
            state.needsConfirmation ||
            state.status == AgentRunFeatureStatus.waitingForFeedback ||
            state.pendingExternalActionDrafts.isNotEmpty ||
            state.permissionState.pendingRequests.isNotEmpty;
        return RuntimeTurnStatus(
          waiting ? RuntimeTurnPhase.waitingForUser : RuntimeTurnPhase.working,
          waitKind: waitKind,
        );
      case AgentRunStatus.completed:
        return RuntimeTurnStatus(switch (reason) {
          'timeCapSummary' ||
          'budgetExhausted' ||
          'watchdogSettled' => RuntimeTurnPhase.timeCapSummary,
          'iterationCapSummary' ||
          'iteration_cap' => RuntimeTurnPhase.iterationCapSummary,
          _ => RuntimeTurnPhase.completed,
        });
      case AgentRunStatus.cancelled:
        return const RuntimeTurnStatus(RuntimeTurnPhase.cancelled);
      case AgentRunStatus.failed:
        if (reason == 'interrupted') {
          return const RuntimeTurnStatus(RuntimeTurnPhase.interrupted);
        }
        if (agentRunStoppedAtTimeLimit(run.status, reason)) {
          return const RuntimeTurnStatus(RuntimeTurnPhase.timeCapNoSummary);
        }
        if (reason == 'iterationCapNoSummary' || reason == 'iteration_cap') {
          return const RuntimeTurnStatus(
            RuntimeTurnPhase.iterationCapNoSummary,
          );
        }
        if (reason == 'cancelled') {
          return const RuntimeTurnStatus(RuntimeTurnPhase.cancelled);
        }
        return RuntimeTurnStatus(
          RuntimeTurnPhase.failed,
          failureReason: runtimeFailureReasonFor(reason),
        );
    }
  }

  /// The kind of input the active turn needs.
  final String? waitKind;

  /// Whether more work can be requested after a work-time stop.
  bool get isBudgetStop =>
      phase == RuntimeTurnPhase.timeCapSummary ||
      phase == RuntimeTurnPhase.timeCapNoSummary;

  /// The phase.
  final RuntimeTurnPhase phase;

  /// Set only for [RuntimeTurnPhase.failed].
  final RuntimeFailureReason? failureReason;

  /// Whether the turn can still change on its own.
  bool get isActive =>
      phase == RuntimeTurnPhase.working ||
      phase == RuntimeTurnPhase.stopping ||
      phase == RuntimeTurnPhase.waitingForUser;
}

/// Maps a stored status reason to a failure explanation.
///
/// The facade stores the `TurnStopReason` name; the contract table uses a few
/// snake_case aliases. Both spellings are accepted.
RuntimeFailureReason runtimeFailureReasonFor(String? reason) =>
    switch (reason) {
      'apiKeyRejected' => RuntimeFailureReason.auth,
      'modelFailed' => RuntimeFailureReason.model,
      'modelUnavailable' => RuntimeFailureReason.modelUnavailable,
      'invalidRequest' => RuntimeFailureReason.invalidRequest,
      'freeTierRejected' => RuntimeFailureReason.freeTierRejected,
      'freeTierAppVerificationFailed' =>
        RuntimeFailureReason.freeTierAppVerification,
      'contextOverflow' => RuntimeFailureReason.context,
      'freeTierContextOverflow' => RuntimeFailureReason.freeTierContext,
      'contentPolicy' => RuntimeFailureReason.contentPolicy,
      'persistenceFailed' ||
      'persistence_failed' => RuntimeFailureReason.storage,
      'guardrailHalt' => RuntimeFailureReason.repeating,
      'budgetBlocked' || 'budget_exceeded' => RuntimeFailureReason.budget,
      'accountChanged' || 'account_changed' => RuntimeFailureReason.account,
      'consentBlocked' || 'consent_blocked' => RuntimeFailureReason.consent,
      'background_lease' => RuntimeFailureReason.background,
      _ => RuntimeFailureReason.unknown,
    };

/// Reads the watchdog's persisted wait, with legacy state as a fallback.
String? runtimeUserWaitKind(
  AgentRunTimelineState state,
  Map<String, dynamic> metadata,
) {
  final persisted = metadata['userWait'];
  if (const {
    'approval',
    'question',
    'takeover',
    'confirmation',
  }.contains(persisted)) {
    return persisted as String;
  }
  if (state.pendingExternalActionDrafts.isNotEmpty) return 'confirmation';
  if (state.status == AgentRunFeatureStatus.browserRecoveryNeeded) {
    return 'takeover';
  }
  final requests = state.permissionState.pendingRequests;
  if (requests.isNotEmpty) {
    return requests.every(
          (request) => request.capabilityName == 'agent_ask_user',
        )
        ? 'question'
        : 'approval';
  }
  return switch (state.status) {
    AgentRunFeatureStatus.waitingForPermission => 'approval',
    AgentRunFeatureStatus.waitingForFeedback => 'question',
    AgentRunFeatureStatus.confirmationNeeded => 'confirmation',
    _ => null,
  };
}

/// A static, specific user-wait label shared by the run's visible indicators.
String runtimeUserWaitLabel(AppLocalizations l10n, String? kind) =>
    switch (kind) {
      'approval' => l10n.runtimeWaitApproval,
      'question' => l10n.runtimeWaitQuestion,
      'takeover' => l10n.runtimeWaitTakeover,
      'confirmation' => l10n.runtimeWaitConfirmation,
      _ => l10n.agentRunNeedsYou,
    };

Map<String, dynamic> _runMetadata(String? raw) {
  if (raw == null || raw.isEmpty) return const {};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) return decoded;
    throw const FormatException('Expected run metadata object');
  } catch (error) {
    AppLogger.instance.event(
      LogEvents.uiSectionUnavailable,
      fields: {
        'section': LogValue.token('runtime_run_metadata'),
        'causeType': LogValue.errorType(error),
      },
    );
    return const {};
  }
}
