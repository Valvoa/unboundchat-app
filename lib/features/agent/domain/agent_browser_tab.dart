// SPDX-License-Identifier: MIT
import 'agent_browser_session.dart';

/// One run-owned page. IDs never encode a URL, native handle or list index.
class AgentBrowserTab {
  const AgentBrowserTab({
    required this.id,
    required this.sessionId,
    required this.runId,
    required this.createdOrder,
    required this.active,
    this.openerId,
    this.url,
  });

  final String id;
  final String sessionId;
  final int runId;
  final int createdOrder;
  final bool active;
  final String? openerId;
  final Uri? url;

  /// Tool facts omit URL credentials, query strings and fragments.
  Map<String, Object?> toToolJson() => {
    'tab_id': id,
    'session_id': sessionId,
    'run_id': runId,
    'created_order': createdOrder,
    'active': active,
    if (openerId != null) 'opener_id': openerId,
    if (safeBrowserUrl(url) case final safe?) 'url': safe.toString(),
  };
}

/// A refusal at the tab boundary; engines map these to their tool outcomes.
enum BrowserTabFault {
  limit,
  unknownTab,
  wrongOwner,
  staleReference,
  inactiveTab,
  dialogPending,
  staleDialog,
  permitMismatch,
  retired,
  bufferLimit,
  nativeChildUnsupported,
  childSetupUnavailable,
  blockedUrl,
}

/// Carries a fixed typed reason, never page content or a computed error code.
class BrowserTabException implements Exception {
  const BrowserTabException(this.fault);

  final BrowserTabFault fault;
}
