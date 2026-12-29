// SPDX-License-Identifier: MIT
part of '../agent_orchestrator_service.dart';

AgentCapabilityCall _capabilityCall({
  required AgentRunCancellationToken token,
  required AgentRun run,
  required String name,
  required Map<String, dynamic> arguments,
  required AgentCapabilityExecutionScope executionScope,
  required String toolCallId,
  required bool resumesPausedCall,
  required String modelId,
  required bool modelSupportsVision,
  required bool modelSupportsFiles,
  required bool modelSupportsZdr,
  required Set<String> trustedUrlFetchHosts,
  AgentDelegateTaskHandler? delegateTask,
  void Function(int stepId)? onStepStarted,
}) {
  return AgentCapabilityCall(
    run: run,
    name: name,
    arguments: arguments,
    executionScope: executionScope,
    toolCallId: toolCallId,
    resumesPausedCall: resumesPausedCall,
    modelId: modelId,
    modelSupportsVision: modelSupportsVision,
    modelSupportsFiles: modelSupportsFiles,
    modelSupportsZdr: modelSupportsZdr,
    zdrEnabled: token.zdrEnabled,
    trustedUrlFetchHosts: trustedUrlFetchHosts,
    // Delegation races feedback explicitly so it can persist a structured
    // interrupted result before the normal parent feedback-wait flow resumes.
    isCancelled: () =>
        token.isCancelled ||
        !token.accountWritesAllowed ||
        token.isFeedbackPauseRequested,
    cancellationSignal: token.cancelled,
    requestIsCurrent: () => token.requestIsCurrent,
    requireRequestCurrent: token.requirePrivacyCurrent,
    transferOperation: token.transferOperation,
    onStepStarted: (stepId) {
      token.currentStepId = stepId;
      onStepStarted?.call(stepId);
    },
    onStepFinished: (stepId) => token.finishStep(stepId),
    delegateTask: delegateTask,
    budgetParent: token.budgetAdmissionReservation,
  );
}

bool _isExecutionBoundaryRejection(AgentCapabilityResult result) {
  return agentCapabilityExecutionBoundaryErrorTypes.contains(
    result.data['error_type'],
  );
}

String? _pendingExternalActionDraftId(AgentCapabilityResult result) {
  if (result.hasError) return null;
  final status = result.data['status']?.toString();
  if (status != 'pending_confirmation') return null;
  final draftId = sanitizeAgentExternalActionIdentifier(
    result.data['draft_id']?.toString(),
  );
  return draftId.isEmpty ? null : draftId;
}

AgentCapabilityResult _externalActionWaitFailure(
  _ExternalActionWaitOutcome outcome,
) {
  final errorType = switch (outcome) {
    _ExternalActionWaitOutcome.rejected => 'external_action_rejected',
    _ExternalActionWaitOutcome.expired => 'external_action_expired',
    _ExternalActionWaitOutcome.executed => 'external_action_already_executed',
    _ExternalActionWaitOutcome.missing => 'external_action_missing',
    _ExternalActionWaitOutcome.confirmed => 'external_action_unavailable',
  };
  return AgentCapabilityResult(
    data: {'status': 'failed', 'error_type': errorType},
    error: outcome == _ExternalActionWaitOutcome.expired
        ? 'External action failed: $errorType. Nobody confirmed it in time, so '
              'it was not carried out. Tell the user that. Do not say it was '
              'done, and do not prepare it again unless the user asks.'
        : 'External action failed: $errorType.',
  );
}

Map<String, dynamic> _browserRecoverySummaryFields(
  AgentBrowserRecovery recovery,
) {
  return {
    'browser_recovery_status': recovery.status.jsonName,
    'browser_recovery_reason': recovery.reason.jsonName,
    'browser_recovery_action': recovery.action.jsonName,
    if (recovery.sessionId != null) 'session_id': recovery.sessionId,
    if (recovery.host != null) 'host': recovery.host,
    if (recovery.path != null) 'path': recovery.path,
    if (recovery.targetId != null) 'target_id': recovery.targetId,
    if (recovery.targetCount != null) 'target_count': recovery.targetCount,
    if (recovery.fieldCount != null) 'field_count': recovery.fieldCount,
    if (recovery.linkCount != null) 'link_count': recovery.linkCount,
    if (recovery.statusCode != null) 'status_code': recovery.statusCode,
    if (recovery.timedOut) 'timed_out': true,
    if (recovery.fallbackUrl != null) 'fallback_available': true,
    if (recovery.feedbackByteCount != null)
      'feedback_byte_count': recovery.feedbackByteCount,
  };
}

String _browserRecoveryResumeInstruction(AgentBrowserRecovery recovery) {
  return switch (recovery.action) {
    AgentBrowserRecoveryAction.openBrowser =>
      'The user completed the required browser step manually. Re-inspect the current browser session before continuing. Do not ask for credentials, payment data, government IDs, or one-time codes in chat.',
    AgentBrowserRecoveryAction.chooseTarget =>
      'Use the user-provided target direction to choose the next visible browser element. If it is still ambiguous, stop and ask again.',
    AgentBrowserRecoveryAction.attachMissingInfo =>
      'Use the user-provided non-secret details to continue. If secret or credential material is required, stop and ask the user to enter it in the browser.',
    AgentBrowserRecoveryAction.tryHttpFetchFallback =>
      'Use agent_fetch_url with the fallback_url when available. Do not use browser-only state, cookies, forms, or query-dependent private pages.',
  };
}

enum _PermissionWaitOutcome { allow, deny }

enum _ExternalActionWaitOutcome {
  confirmed,
  rejected,
  expired,
  executed,
  missing,
}

class _PermissionBlocker {
  const _PermissionBlocker(this.category, this.decision, {this.scope});

  final AgentPermissionCategory category;
  final AgentPermissionDecision decision;
  final String? scope;
}
