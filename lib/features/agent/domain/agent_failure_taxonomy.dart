// SPDX-License-Identifier: MIT
/// Unified agent failure taxonomy (prompt 66).
///
/// Maps the machine error tokens produced by connector, browser, file,
/// OCR, spreadsheet, and orchestrator failure paths onto one category set
/// so timelines, recovery cards, and run metadata can describe every
/// blocked or failed state consistently. Category values are stable JSON
/// tokens; UI copy is localized separately.
library;

const agentFailureCategoryMetadataKey = 'failureCategory';
const agentFailureCategoryResultKey = 'failure_category';
const agentFailureRecoveryActionResultKey = 'failure_recovery_action';

enum AgentFailureCategory {
  blockedLogin,
  captchaRequired,
  missingInput,
  unsupportedOperation,
  ambiguousTarget,
  permissionDenied,
  scopeMissing,
  network,
  rateLimited,
  confirmationRequired,
  staleRevision,
  interrupted;

  String get jsonName => switch (this) {
    AgentFailureCategory.blockedLogin => 'blocked_login',
    AgentFailureCategory.captchaRequired => 'captcha_required',
    AgentFailureCategory.missingInput => 'missing_input',
    AgentFailureCategory.unsupportedOperation => 'unsupported_operation',
    AgentFailureCategory.ambiguousTarget => 'ambiguous_target',
    AgentFailureCategory.permissionDenied => 'permission_denied',
    AgentFailureCategory.scopeMissing => 'scope_missing',
    AgentFailureCategory.network => 'network',
    AgentFailureCategory.rateLimited => 'rate_limited',
    AgentFailureCategory.confirmationRequired => 'confirmation_required',
    AgentFailureCategory.staleRevision => 'stale_revision',
    AgentFailureCategory.interrupted => 'interrupted',
  };

  static AgentFailureCategory? fromJson(Object? value) {
    final text = value?.toString().trim();
    for (final category in values) {
      if (category.jsonName == text || category.name == text) return category;
    }
    return null;
  }

  AgentFailureRecoveryAction get recoveryAction => switch (this) {
    AgentFailureCategory.blockedLogin || AgentFailureCategory.scopeMissing =>
      AgentFailureRecoveryAction.reconnectAccount,
    AgentFailureCategory.captchaRequired =>
      AgentFailureRecoveryAction.completeInBrowser,
    AgentFailureCategory.missingInput =>
      AgentFailureRecoveryAction.attachMissingInfo,
    AgentFailureCategory.unsupportedOperation =>
      AgentFailureRecoveryAction.tryDifferentApproach,
    AgentFailureCategory.ambiguousTarget =>
      AgentFailureRecoveryAction.chooseTarget,
    AgentFailureCategory.permissionDenied =>
      AgentFailureRecoveryAction.reviewPermissions,
    AgentFailureCategory.network ||
    AgentFailureCategory.rateLimited => AgentFailureRecoveryAction.retryLater,
    AgentFailureCategory.confirmationRequired =>
      AgentFailureRecoveryAction.confirmAction,
    AgentFailureCategory.staleRevision =>
      AgentFailureRecoveryAction.reloadAndRetry,
    AgentFailureCategory.interrupted => AgentFailureRecoveryAction.resumeRun,
  };
}

enum AgentFailureRecoveryAction {
  reconnectAccount,
  completeInBrowser,
  attachMissingInfo,
  chooseTarget,
  reviewPermissions,
  retryLater,
  confirmAction,
  reloadAndRetry,
  tryDifferentApproach,
  resumeRun;

  String get jsonName => switch (this) {
    AgentFailureRecoveryAction.reconnectAccount => 'reconnect_account',
    AgentFailureRecoveryAction.completeInBrowser => 'complete_in_browser',
    AgentFailureRecoveryAction.attachMissingInfo => 'attach_missing_info',
    AgentFailureRecoveryAction.chooseTarget => 'choose_target',
    AgentFailureRecoveryAction.reviewPermissions => 'review_permissions',
    AgentFailureRecoveryAction.retryLater => 'retry_later',
    AgentFailureRecoveryAction.confirmAction => 'confirm_action',
    AgentFailureRecoveryAction.reloadAndRetry => 'reload_and_retry',
    AgentFailureRecoveryAction.tryDifferentApproach => 'try_different_approach',
    AgentFailureRecoveryAction.resumeRun => 'resume_run',
  };

  static AgentFailureRecoveryAction? fromJson(Object? value) {
    final text = value?.toString().trim();
    for (final action in values) {
      if (action.jsonName == text || action.name == text) return action;
    }
    return null;
  }
}

/// Classifies a machine error token emitted by any capability failure path.
/// Returns null for unknown tokens so callers can fall back to message
/// heuristics or omit classification entirely.
AgentFailureCategory? classifyAgentFailureToken(Object? errorType) {
  final token = _normalizeToken(errorType);
  if (token == null) return null;
  // External-action guard refusals (external_action_invalidStatus,
  // external_action_alreadyExecuted, ...) all mean the draft needs a fresh
  // review-and-confirm cycle.
  if (token.startsWith('external_action_')) {
    return AgentFailureCategory.confirmationRequired;
  }
  return switch (token) {
    // Connector/browser authentication.
    'not_connected' ||
    'account_disconnected' ||
    'account_not_found' ||
    'auth_unavailable' ||
    'login_required' ||
    'auth_required' ||
    'authentication_required' ||
    'signin_required' => AgentFailureCategory.blockedLogin,
    // Anti-bot walls.
    'captcha_required' ||
    'captcha_detected' ||
    'recaptcha_required' ||
    'hcaptcha_required' ||
    'anti_bot_required' => AgentFailureCategory.captchaRequired,
    // Bad or missing caller input and unresolved targets.
    'missing_user_input' ||
    'invalid_request' ||
    'invalid_payload' ||
    'invalid_target' ||
    'validation_error' ||
    'invalid_field_values' ||
    'invalid_sensitive_field_ids' ||
    'invalid_expected_revision' ||
    'invalid_file_id' ||
    'invalid_file_name' ||
    'file_not_found' ||
    'item_not_found' ||
    'missing_url' ||
    'invalid_url' ||
    'absolute_url_required' ||
    'missing_url_host' ||
    'missing_provider_handle' ||
    'provider_handle_missing' ||
    'parent_missing' ||
    'invalid_session_id' ||
    'browser_session_not_found' ||
    'browser_action_draft_not_found' ||
    'invalid_draft_id' ||
    'invalid_element_id' => AgentFailureCategory.missingInput,
    // Unsupported conversions, engines, and operations.
    'unsupported_operation' ||
    'unsupported_content_kind' ||
    'unsupported_attachments' ||
    'unsupported_mime_type' ||
    'unsupported_item_kind' ||
    'unsupported_provider' ||
    'unsupported_page' ||
    'unsupported_url_scheme' ||
    'unsupported_browser_engine' ||
    'browser_engine_unavailable' ||
    'path_isolation_failed' ||
    'invalid_mode' ||
    'invalid_operation' ||
    'url_userinfo_not_allowed' ||
    'blocked_url_host' => AgentFailureCategory.unsupportedOperation,
    // Multiple or moved matches.
    'ambiguous_target' ||
    'ambiguous_source' ||
    'target_conflict' ||
    'link_not_found' ||
    'element_not_found' ||
    'browser_link_not_found' ||
    'browser_submit_control_not_found' => AgentFailureCategory.ambiguousTarget,
    // Agent permission layer.
    'permission_denied' ||
    'permission_not_confirmed' ||
    'write_target_not_granted' => AgentFailureCategory.permissionDenied,
    // Provider-side 403s: token lacks access or the Google API is disabled
    // for the app's Cloud project. Both need account/scope attention, not a
    // retry — so they classify as scopeMissing, never network.
    'scope_missing' ||
    'provider_permission_denied' ||
    'api_disabled' => AgentFailureCategory.scopeMissing,
    // Connectivity and provider trouble.
    'transient_network' ||
    'timeout' ||
    'navigation_timeout' ||
    'navigation_failed' ||
    'dns_lookup_failed' ||
    'provider_error' => AgentFailureCategory.network,
    'rate_limited' || 'rate_limit' => AgentFailureCategory.rateLimited,
    // External writes awaiting or failing confirmation.
    'external_confirmation_required' ||
    'invalid_confirmation' ||
    'browser_submit_target_changed' ||
    'draft_expired' ||
    'blocked_field_value' ||
    'prohibited_browser_field_value' =>
      AgentFailureCategory.confirmationRequired,
    'revision_conflict' => AgentFailureCategory.staleRevision,
    // Cancellation and interruption.
    'cancelled' ||
    'user_cancelled' ||
    'agent_run_cancelled' ||
    'browser_session_closed' ||
    'interrupted' => AgentFailureCategory.interrupted,
    _ => null,
  };
}

/// Heuristic classification for failure paths that only carry a message
/// (OCR, document, and workbook capabilities). Display-only guidance; the
/// message itself remains the authoritative model-readable error.
AgentFailureCategory? classifyAgentFailureMessage(String? message) {
  if (message == null) return null;
  final normalized = message.toLowerCase();
  if (normalized.isEmpty) return null;
  if (normalized.contains('permission denied')) {
    return AgentFailureCategory.permissionDenied;
  }
  if (normalized.contains('too large') ||
      normalized.contains('not a supported') ||
      normalized.contains('does not support') ||
      normalized.contains('unsupported')) {
    return AgentFailureCategory.unsupportedOperation;
  }
  if (normalized.contains('revision changed') ||
      normalized.contains('revision conflict')) {
    return AgentFailureCategory.staleRevision;
  }
  if (normalized.contains('ambiguous')) {
    return AgentFailureCategory.ambiguousTarget;
  }
  if (normalized.contains('not found')) {
    return AgentFailureCategory.missingInput;
  }
  if (normalized.contains('cancelled')) {
    return AgentFailureCategory.interrupted;
  }
  return null;
}

/// Classifies a terminal run failure from the sanitized run metadata that
/// the orchestrator records (`errorType` holds a Dart runtime type name,
/// `httpStatus` an optional provider status).
AgentFailureCategory? classifyAgentRunFailure({
  Object? errorType,
  Object? httpStatus,
}) {
  final status = httpStatus is int ? httpStatus : int.tryParse('$httpStatus');
  if (status != null) {
    if (status == 429) return AgentFailureCategory.rateLimited;
    // 401/403 from the model provider is an API-key problem, not a connector
    // account issue and not a transient network fault; every available hint
    // ("reconnect the account", "wait and retry") would mislead, so leave it
    // unclassified and show the plain error.
    if (status == 401 || status == 403) return null;
    if (status >= 500) return AgentFailureCategory.network;
  }
  final token = _normalizeToken(errorType);
  if (token == null) return null;
  if (token.contains('socket') ||
      token.contains('timeout') ||
      token.contains('client') ||
      token.contains('http') ||
      token.contains('handshake') ||
      token.contains('network') ||
      token.contains('openrouter')) {
    return AgentFailureCategory.network;
  }
  if (token.contains('cancel')) return AgentFailureCategory.interrupted;
  if (token == 'tool_iteration_limit') {
    return AgentFailureCategory.interrupted;
  }
  return null;
}

String? _normalizeToken(Object? raw) {
  final value = raw?.toString().trim().toLowerCase();
  if (value == null || value.isEmpty || value.length > 120) return null;
  final sanitized = value.replaceAll(RegExp(r'[^a-z0-9_.$-]'), '_');
  return sanitized.isEmpty ? null : sanitized;
}
