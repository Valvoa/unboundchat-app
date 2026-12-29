// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_failure_taxonomy.dart';

void main() {
  test('classifies connector auth and scope tokens', () {
    expect(
      classifyAgentFailureToken('not_connected'),
      AgentFailureCategory.blockedLogin,
    );
    expect(
      classifyAgentFailureToken('account_disconnected'),
      AgentFailureCategory.blockedLogin,
    );
    expect(
      classifyAgentFailureToken('scope_missing'),
      AgentFailureCategory.scopeMissing,
    );
  });

  test('classifies provider 403 tokens (disabled API, permission denied) as '
      'scopeMissing so they route to reconnect, not a network retry', () {
    expect(
      classifyAgentFailureToken('provider_permission_denied'),
      AgentFailureCategory.scopeMissing,
    );
    expect(
      classifyAgentFailureToken('api_disabled'),
      AgentFailureCategory.scopeMissing,
    );
    expect(
      AgentFailureCategory.scopeMissing.recoveryAction,
      AgentFailureRecoveryAction.reconnectAccount,
    );
    expect(
      classifyAgentFailureToken('provider_error'),
      AgentFailureCategory.network,
    );
  });

  test('classifies input, target, and unsupported tokens', () {
    expect(
      classifyAgentFailureToken('invalid_payload'),
      AgentFailureCategory.missingInput,
    );
    expect(
      classifyAgentFailureToken('file_not_found'),
      AgentFailureCategory.missingInput,
    );
    expect(
      classifyAgentFailureToken('ambiguous_target'),
      AgentFailureCategory.ambiguousTarget,
    );
    expect(
      classifyAgentFailureToken('unsupported_attachments'),
      AgentFailureCategory.unsupportedOperation,
    );
    expect(
      classifyAgentFailureToken('browser_engine_unavailable'),
      AgentFailureCategory.unsupportedOperation,
    );
  });

  test('classifies permission, network, rate limit, and confirmations', () {
    expect(
      classifyAgentFailureToken('permission_denied'),
      AgentFailureCategory.permissionDenied,
    );
    expect(
      classifyAgentFailureToken('transient_network'),
      AgentFailureCategory.network,
    );
    expect(
      classifyAgentFailureToken('rate_limited'),
      AgentFailureCategory.rateLimited,
    );
    expect(
      classifyAgentFailureToken('external_confirmation_required'),
      AgentFailureCategory.confirmationRequired,
    );
    expect(
      classifyAgentFailureToken('revision_conflict'),
      AgentFailureCategory.staleRevision,
    );
    expect(
      classifyAgentFailureToken('agent_run_cancelled'),
      AgentFailureCategory.interrupted,
    );
    expect(
      classifyAgentFailureToken('external_action_invalidStatus'),
      AgentFailureCategory.confirmationRequired,
    );
    expect(
      classifyAgentFailureToken('external_action_alreadyExecuted'),
      AgentFailureCategory.confirmationRequired,
    );
    expect(classifyAgentFailureToken('unknown_token_xyz'), isNull);
    expect(classifyAgentFailureToken(null), isNull);
  });

  test('message heuristics cover token-less capability failures', () {
    expect(
      classifyAgentFailureMessage(
        'Workspace file is too large for OCR. Maximum size is 10485760 bytes.',
      ),
      AgentFailureCategory.unsupportedOperation,
    );
    expect(
      classifyAgentFailureMessage(
        'The selected agent model does not support image OCR.',
      ),
      AgentFailureCategory.unsupportedOperation,
    );
    expect(
      classifyAgentFailureMessage('Workspace file not found.'),
      AgentFailureCategory.missingInput,
    );
    expect(
      classifyAgentFailureMessage('Permission denied for memory_write.'),
      AgentFailureCategory.permissionDenied,
    );
    expect(
      classifyAgentFailureMessage('Project file revision changed.'),
      AgentFailureCategory.staleRevision,
    );
    expect(classifyAgentFailureMessage('Something odd happened.'), isNull);
  });

  test('classifies terminal run failures from sanitized metadata', () {
    expect(
      classifyAgentRunFailure(
        errorType: 'OpenRouterException',
        httpStatus: 429,
      ),
      AgentFailureCategory.rateLimited,
    );
    // Provider 401/403 is an API-key problem; both the "reconnect the
    // account" and "wait and retry" hints would mislead, so it stays
    // unclassified and the plain error shows.
    expect(
      classifyAgentRunFailure(
        errorType: 'OpenRouterException',
        httpStatus: 401,
      ),
      isNull,
    );
    expect(
      classifyAgentRunFailure(errorType: 'StateError', httpStatus: 403),
      isNull,
    );
    expect(
      classifyAgentRunFailure(errorType: 'SocketException'),
      AgentFailureCategory.network,
    );
    expect(
      classifyAgentRunFailure(errorType: 'TimeoutException'),
      AgentFailureCategory.network,
    );
    expect(
      classifyAgentRunFailure(errorType: 'tool_iteration_limit'),
      AgentFailureCategory.interrupted,
    );
    expect(classifyAgentRunFailure(errorType: 'StateError'), isNull);
  });

  test('every category maps to a recovery action and stable json name', () {
    for (final category in AgentFailureCategory.values) {
      expect(category.recoveryAction, isNotNull, reason: category.name);
      expect(
        AgentFailureCategory.fromJson(category.jsonName),
        category,
        reason: category.jsonName,
      );
    }
    for (final action in AgentFailureRecoveryAction.values) {
      expect(
        AgentFailureRecoveryAction.fromJson(action.jsonName),
        action,
        reason: action.jsonName,
      );
    }
  });
}
