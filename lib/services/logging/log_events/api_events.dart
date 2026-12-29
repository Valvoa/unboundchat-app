// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const apiHermesPromptAnswerProgress = LogEvent(
  LogSubsystem.api,
  'hermes_prompt_answer',
  LogOutcome.progress,
  category: LogCategory.api,
);

const apiProviderBlocked = LogEvent(
  LogSubsystem.api,
  'provider',
  LogOutcome.blocked,
  category: LogCategory.api,
);

const apiProviderCancelled = LogEvent(
  LogSubsystem.api,
  'provider',
  LogOutcome.cancelled,
  category: LogCategory.api,
);

const apiProviderTimedOut = LogEvent(
  LogSubsystem.api,
  'provider',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiHermesRootBootstrapStarted = LogEvent(
  LogSubsystem.api,
  'hermes_root_bootstrap',
  LogOutcome.started,
  category: LogCategory.api,
);

const apiHermesRootBootstrapOk = LogEvent(
  LogSubsystem.api,
  'hermes_root_bootstrap',
  LogOutcome.ok,
  category: LogCategory.api,
);

const apiHermesRootBootstrapFailed = LogEvent(
  LogSubsystem.api,
  'hermes_root_bootstrap',
  LogOutcome.failed,
  category: LogCategory.api,
);

const apiHermesRootBootstrapTimedOut = LogEvent(
  LogSubsystem.api,
  'hermes_root_bootstrap',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiHermesAuthorityBlocked = LogEvent(
  LogSubsystem.api,
  'hermes_add_authority',
  LogOutcome.blocked,
  category: LogCategory.api,
);

const apiHermesWaitDegraded = LogEvent(
  LogSubsystem.api,
  'hermes_pair_wait',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiHermesReconciliationObserved = LogEvent(
  LogSubsystem.api,
  'hermes_pair_reconciliation',
  LogOutcome.observed,
  category: LogCategory.api,
);

const apiHermesReconciliationDegraded = LogEvent(
  LogSubsystem.api,
  'hermes_pair_reconciliation',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiHermesPairingStarted = LogEvent(
  LogSubsystem.api,
  'hermes_pairing',
  LogOutcome.started,
  category: LogCategory.api,
);

const apiManualPairCommandDegraded = LogEvent(
  LogSubsystem.api,
  'manual_pair_command',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiHermesPairingOk = LogEvent(
  LogSubsystem.api,
  'hermes_pairing',
  LogOutcome.ok,
  category: LogCategory.api,
);

const apiHermesPairingFailed = LogEvent(
  LogSubsystem.api,
  'hermes_pairing',
  LogOutcome.failed,
  category: LogCategory.api,
);

const apiHermesPairingCancelled = LogEvent(
  LogSubsystem.api,
  'hermes_pairing',
  LogOutcome.cancelled,
  category: LogCategory.api,
);

const apiHermesPairingTimedOut = LogEvent(
  LogSubsystem.api,
  'hermes_pairing',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiHermesStartupStarted = LogEvent(
  LogSubsystem.api,
  'hermes_startup',
  LogOutcome.started,
  category: LogCategory.api,
);

const apiHermesStartupOk = LogEvent(
  LogSubsystem.api,
  'hermes_startup',
  LogOutcome.ok,
  category: LogCategory.api,
);

const apiHermesStartupFailed = LogEvent(
  LogSubsystem.api,
  'hermes_startup',
  LogOutcome.failed,
  category: LogCategory.api,
);

const apiHermesStartupTimedOut = LogEvent(
  LogSubsystem.api,
  'hermes_startup',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiHermesPathObserved = LogEvent(
  LogSubsystem.api,
  'hermes_path',
  LogOutcome.observed,
  category: LogCategory.api,
);

const apiHermesConnectTimedOut = LogEvent(
  LogSubsystem.api,
  'hermes_connect',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiHermesConnectDegraded = LogEvent(
  LogSubsystem.api,
  'hermes_connect',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiConnectivityOfflineDegraded = LogEvent(
  LogSubsystem.api,
  'connectivity_offline',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiConnectivityOfflineOk = LogEvent(
  LogSubsystem.api,
  'connectivity_offline',
  LogOutcome.ok,
  category: LogCategory.api,
);

const apiConnectivityProbeFailed = LogEvent(
  LogSubsystem.api,
  'connectivity_probe',
  LogOutcome.failed,
  category: LogCategory.api,
);

const apiConnectivityStreamFailed = LogEvent(
  LogSubsystem.api,
  'connectivity_stream',
  LogOutcome.failed,
  category: LogCategory.api,
);

const apiModelCatalogOk = LogEvent(
  LogSubsystem.api,
  'model_catalog',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiConnectionTestOk = LogEvent(
  LogSubsystem.api,
  'connection_test',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiMessageStreamTrace = LogEvent(
  LogSubsystem.api,
  'message_stream',
  LogOutcome.trace,
  category: LogCategory.api,
);
const apiModelNameResolveTrace = LogEvent(
  LogSubsystem.api,
  'model_name_resolve',
  LogOutcome.trace,
  category: LogCategory.api,
);
const apiMessageSerializeObserved = LogEvent(
  LogSubsystem.api,
  'message_serialize',
  LogOutcome.observed,
  category: LogCategory.api,
);
const apiMessageSerializeTrace = LogEvent(
  LogSubsystem.api,
  'message_serialize',
  LogOutcome.trace,
  category: LogCategory.api,
);
const apiZdrCatalogTrace = LogEvent(
  LogSubsystem.api,
  'zdr_catalog',
  LogOutcome.trace,
  category: LogCategory.api,
);
const apiZdrCatalogDecodeTrace = LogEvent(
  LogSubsystem.api,
  'zdr_catalog_decode',
  LogOutcome.trace,
  category: LogCategory.api,
);
const apiZdrCatalogOk = LogEvent(
  LogSubsystem.api,
  'zdr_catalog',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiZdrCatalogTimedOut = LogEvent(
  LogSubsystem.api,
  'zdr_catalog',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const apiZdrCatalogCancelled = LogEvent(
  LogSubsystem.api,
  'zdr_catalog',
  LogOutcome.cancelled,
  category: LogCategory.api,
);
const apiModelCatalogEnrichOk = LogEvent(
  LogSubsystem.api,
  'model_catalog_enrich',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiJsonMessageDecodeTrace = LogEvent(
  LogSubsystem.api,
  'json_message_decode',
  LogOutcome.trace,
  category: LogCategory.api,
);
const apiWebSearchStarted = LogEvent(
  LogSubsystem.api,
  'web_search',
  LogOutcome.started,
  category: LogCategory.api,
);
const apiWebSearchOk = LogEvent(
  LogSubsystem.api,
  'web_search',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiMessageStreamObserved = LogEvent(
  LogSubsystem.api,
  'message_stream',
  LogOutcome.observed,
  category: LogCategory.api,
);
const apiMessageStreamChunkTrace = LogEvent(
  LogSubsystem.api,
  'message_stream_chunk',
  LogOutcome.trace,
  category: LogCategory.api,
);
const apiGenerationCostTrace = LogEvent(
  LogSubsystem.api,
  'generation_cost',
  LogOutcome.trace,
  category: LogCategory.api,
);
const apiMessageStreamRequestShapeTrace = LogEvent(
  LogSubsystem.api,
  'message_stream_request_shape',
  LogOutcome.trace,
  category: LogCategory.api,
);
const apiSpeechStreamStarted = LogEvent(
  LogSubsystem.api,
  'speech_stream',
  LogOutcome.started,
  category: LogCategory.api,
);
const apiSpeechStreamConnectionOk = LogEvent(
  LogSubsystem.api,
  'speech_stream_connection',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiSpeechStreamOk = LogEvent(
  LogSubsystem.api,
  'speech_stream',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiSpeechStreamChunkTrace = LogEvent(
  LogSubsystem.api,
  'speech_stream_chunk',
  LogOutcome.trace,
  category: LogCategory.api,
);
const apiSpeechStreamChunkObserved = LogEvent(
  LogSubsystem.api,
  'speech_stream_chunk',
  LogOutcome.observed,
  category: LogCategory.api,
);
const apiSpeechGenerationOk = LogEvent(
  LogSubsystem.api,
  'speech_generation',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiSpeechRequestTimedOut = LogEvent(
  LogSubsystem.api,
  'speech_request',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const apiSpeechRequestCancelled = LogEvent(
  LogSubsystem.api,
  'speech_request',
  LogOutcome.cancelled,
  category: LogCategory.api,
);
const apiSseParseTrace = LogEvent(
  LogSubsystem.api,
  'sse_parse',
  LogOutcome.trace,
  category: LogCategory.api,
);
const apiStreamDecodeTrace = LogEvent(
  LogSubsystem.api,
  'stream_decode',
  LogOutcome.trace,
  category: LogCategory.api,
);
const apiToolCallDecodeTrace = LogEvent(
  LogSubsystem.api,
  'tool_call_decode',
  LogOutcome.trace,
  category: LogCategory.api,
);
const apiToolCallDecodeOk = LogEvent(
  LogSubsystem.api,
  'tool_call_decode',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiImageResponseDecodeTrace = LogEvent(
  LogSubsystem.api,
  'image_response_decode',
  LogOutcome.trace,
  category: LogCategory.api,
);
const apiWebSearchDecodeTrace = LogEvent(
  LogSubsystem.api,
  'web_search_decode',
  LogOutcome.trace,
  category: LogCategory.api,
);
const apiWebSearchDecodeObserved = LogEvent(
  LogSubsystem.api,
  'web_search_decode',
  LogOutcome.observed,
  category: LogCategory.api,
);
const apiUsageDecodeTrace = LogEvent(
  LogSubsystem.api,
  'usage_decode',
  LogOutcome.trace,
  category: LogCategory.api,
);
const apiRequestBuildTrace = LogEvent(
  LogSubsystem.api,
  'request_build',
  LogOutcome.trace,
  category: LogCategory.api,
);
const apiHttpRequestTimedOut = LogEvent(
  LogSubsystem.api,
  'http_request',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const apiHttpRequestCancelled = LogEvent(
  LogSubsystem.api,
  'http_request',
  LogOutcome.cancelled,
  category: LogCategory.api,
);
const apiErrorBodyReadTrace = LogEvent(
  LogSubsystem.api,
  'error_body_read',
  LogOutcome.trace,
  category: LogCategory.api,
);

/// A provider HTTP call or streaming operation that failed outright.
///
/// This shipped identifier predates the operation-specific catalogue. Its
/// `operation` field remains the finer discriminator for compatibility.
const apiProviderFailed = LogEvent(
  LogSubsystem.api,
  'provider',
  LogOutcome.failed,
  category: LogCategory.api,
);

/// A provider operation that continued despite losing something — a malformed
/// stream chunk skipped so the rest of the stream survives.
const apiProviderDegraded = LogEvent(
  LogSubsystem.api,
  'provider',
  LogOutcome.degraded,
  category: LogCategory.api,
);

/// A Hermes live-socket transient status hint that failed wire validation and
/// was discarded without disturbing the socket.
///
/// Hermes relay diagnostics live in this library because every other Hermes
/// relay event already reports through the `api` subsystem.
const apiHermesLiveTransientDegraded = LogEvent(
  LogSubsystem.api,
  'hermes_live_transient',
  LogOutcome.degraded,
  category: LogCategory.api,
);

/// A Hermes live socket attached without a capability revision, so its frames
/// are treated as bare durable wakes and never parsed.
const apiHermesLiveFrameBlocked = LogEvent(
  LogSubsystem.api,
  'hermes_live_frame',
  LogOutcome.blocked,
  category: LogCategory.api,
);

const apiHermesLiveSocketOk = LogEvent(
  LogSubsystem.api,
  'hermes_live_socket',
  LogOutcome.ok,
  category: LogCategory.api,
);

const apiHermesLiveSocketTimedOut = LogEvent(
  LogSubsystem.api,
  'hermes_live_socket',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiHermesLiveSocketDegraded = LogEvent(
  LogSubsystem.api,
  'hermes_live_socket',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiHermesLiveTransientOk = LogEvent(
  LogSubsystem.api,
  'hermes_live_transient',
  LogOutcome.ok,
  category: LogCategory.api,
);

/// The Hermes relay stopped answering at the network level (no HTTP
/// response). Logged on the transition and as a bounded periodic summary
/// instead of one `api.provider.failed` per attempt.
const apiHermesRelayReachabilityDegraded = LogEvent(
  LogSubsystem.api,
  'hermes_relay_reachability',
  LogOutcome.degraded,
  category: LogCategory.api,
);

/// The Hermes relay answered again after a reachability streak.
const apiHermesRelayReachabilityOk = LogEvent(
  LogSubsystem.api,
  'hermes_relay_reachability',
  LogOutcome.ok,
  category: LogCategory.api,
);

/// A tap could not resolve its message; navigation falls back to the chat.
const apiHermesNotificationLookupDegraded = LogEvent(
  LogSubsystem.api,
  'hermes_notification_lookup',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiHermesPreviewDegraded = LogEvent(
  LogSubsystem.api,
  'hermes_preview',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiHermesPreviewTimedOut = LogEvent(
  LogSubsystem.api,
  'hermes_preview',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

/// A native Hermes notification preview was confirmed on screen.
const apiHermesPreviewOutcomeOk = LogEvent(
  LogSubsystem.api,
  'hermes_preview_outcome',
  LogOutcome.ok,
  category: LogCategory.api,
);

/// A preview was refused or skipped with a known local reason.
const apiHermesPreviewOutcomeDegraded = LogEvent(
  LogSubsystem.api,
  'hermes_preview_outcome',
  LogOutcome.degraded,
  category: LogCategory.api,
);

/// A preview failed because of transport, server, or malformed data.
const apiHermesPreviewOutcomeFailed = LogEvent(
  LogSubsystem.api,
  'hermes_preview_outcome',
  LogOutcome.failed,
  category: LogCategory.api,
);

/// A native preview request timed out with an unknown result.
const apiHermesPreviewOutcomeTimedOut = LogEvent(
  LogSubsystem.api,
  'hermes_preview_outcome',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

/// A remote MCP connection probe failed with a known error.
const apiMcpConnectionTestDegraded = LogEvent(
  LogSubsystem.api,
  'mcp_connection_test',
  LogOutcome.degraded,
  category: LogCategory.api,
);

/// The remote MCP probe timed out, leaving its outcome unknown.
const apiMcpConnectionTestTimedOut = LogEvent(
  LogSubsystem.api,
  'mcp_connection_test',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiHistoryImportDegraded = LogEvent(
  LogSubsystem.api,
  'history_import',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiHistoryImportStarted = LogEvent(
  LogSubsystem.api,
  'history_import',
  LogOutcome.started,
  category: LogCategory.api,
);

const apiHistoryImportOk = LogEvent(
  LogSubsystem.api,
  'history_import',
  LogOutcome.ok,
  category: LogCategory.api,
);

const apiHistoryImportFailed = LogEvent(
  LogSubsystem.api,
  'history_import',
  LogOutcome.failed,
  category: LogCategory.api,
);

const apiHistoryImportCancelled = LogEvent(
  LogSubsystem.api,
  'history_import',
  LogOutcome.cancelled,
  category: LogCategory.api,
);

const apiHistoryImportTimedOut = LogEvent(
  LogSubsystem.api,
  'history_import',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiHistoryImportBlocked = LogEvent(
  LogSubsystem.api,
  'history_import',
  LogOutcome.blocked,
  category: LogCategory.api,
);

/// Cause recorded on the `socket_retire` observation.
enum HermesSocketRetireCause {
  lifecycle,
  syncCycle,
  networkChange,
  error,
  other,
}

const apiHermesLiveSocketObserved = LogEvent(
  LogSubsystem.api,
  'hermes_live_socket',
  LogOutcome.observed,
  category: LogCategory.api,
);

/// Every event declared in this library, in declaration order.
const apiHermesPushStarted = LogEvent(
  LogSubsystem.api,
  'hermes_push',
  LogOutcome.started,
  category: LogCategory.api,
);

const apiHermesPushOk = LogEvent(
  LogSubsystem.api,
  'hermes_push',
  LogOutcome.ok,
  category: LogCategory.api,
);

const apiHermesPushFailed = LogEvent(
  LogSubsystem.api,
  'hermes_push',
  LogOutcome.failed,
  category: LogCategory.api,
);

const apiHermesPushDegraded = LogEvent(
  LogSubsystem.api,
  'hermes_push',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiHermesPushTimedOut = LogEvent(
  LogSubsystem.api,
  'hermes_push',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiServerAlertStarted = LogEvent(
  LogSubsystem.api,
  'server_alert',
  LogOutcome.started,
  category: LogCategory.api,
);

const apiServerAlertOk = LogEvent(
  LogSubsystem.api,
  'server_alert',
  LogOutcome.ok,
  category: LogCategory.api,
);

const apiServerAlertFailed = LogEvent(
  LogSubsystem.api,
  'server_alert',
  LogOutcome.failed,
  category: LogCategory.api,
);

const apiServerAlertTimedOut = LogEvent(
  LogSubsystem.api,
  'server_alert',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiServerAlertBlocked = LogEvent(
  LogSubsystem.api,
  'server_alert',
  LogOutcome.blocked,
  category: LogCategory.api,
);

const apiHermesCrashDiscardStarted = LogEvent(
  LogSubsystem.api,
  'hermes_crash_discard',
  LogOutcome.started,
  category: LogCategory.api,
);

const apiHermesCrashDiscardOk = LogEvent(
  LogSubsystem.api,
  'hermes_crash_discard',
  LogOutcome.ok,
  category: LogCategory.api,
);

const apiHermesCrashDiscardDegraded = LogEvent(
  LogSubsystem.api,
  'hermes_crash_discard',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiHermesCrashDiscardTimedOut = LogEvent(
  LogSubsystem.api,
  'hermes_crash_discard',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiEvents = <LogEvent>[
  apiHermesPromptAnswerProgress,
  apiProviderBlocked,
  apiProviderCancelled,
  apiProviderTimedOut,
  apiHermesCrashDiscardStarted,
  apiHermesCrashDiscardOk,
  apiHermesCrashDiscardDegraded,
  apiHermesCrashDiscardTimedOut,
  apiHermesRootBootstrapStarted,
  apiHermesRootBootstrapOk,
  apiHermesRootBootstrapFailed,
  apiHermesRootBootstrapTimedOut,
  apiHermesAuthorityBlocked,
  apiHermesWaitDegraded,
  apiHermesReconciliationObserved,
  apiHermesReconciliationDegraded,
  apiHermesPairingStarted,
  apiManualPairCommandDegraded,
  apiHermesPairingOk,
  apiHermesPairingFailed,
  apiHermesPairingTimedOut,
  apiHermesPairingCancelled,
  apiHermesLiveSocketObserved,

  apiHermesPushStarted,
  apiHermesPushOk,
  apiHermesPushFailed,
  apiHermesPushDegraded,
  apiHermesPushTimedOut,
  apiHermesPathObserved,
  apiHermesStartupStarted,
  apiHermesStartupOk,
  apiHermesStartupFailed,
  apiHermesStartupTimedOut,

  apiHermesConnectTimedOut,
  apiHermesConnectDegraded,
  apiHermesNotificationLookupDegraded,
  apiHermesPreviewDegraded,
  apiHermesPreviewTimedOut,
  apiConnectivityOfflineDegraded,
  apiConnectivityOfflineOk,
  apiConnectivityProbeFailed,
  apiConnectivityStreamFailed,
  apiModelCatalogOk,
  apiConnectionTestOk,
  apiMessageStreamTrace,
  apiModelNameResolveTrace,
  apiMessageSerializeObserved,
  apiMessageSerializeTrace,
  apiZdrCatalogTrace,
  apiZdrCatalogDecodeTrace,
  apiZdrCatalogOk,
  apiZdrCatalogTimedOut,
  apiZdrCatalogCancelled,
  apiModelCatalogEnrichOk,
  apiJsonMessageDecodeTrace,
  apiWebSearchStarted,
  apiWebSearchOk,
  apiMessageStreamObserved,
  apiMessageStreamChunkTrace,
  apiGenerationCostTrace,
  apiMessageStreamRequestShapeTrace,
  apiSpeechStreamStarted,
  apiSpeechStreamConnectionOk,
  apiSpeechStreamOk,
  apiSpeechStreamChunkTrace,
  apiSpeechStreamChunkObserved,
  apiSpeechGenerationOk,
  apiSpeechRequestTimedOut,
  apiSpeechRequestCancelled,
  apiSseParseTrace,
  apiStreamDecodeTrace,
  apiToolCallDecodeTrace,
  apiToolCallDecodeOk,
  apiImageResponseDecodeTrace,
  apiWebSearchDecodeTrace,
  apiWebSearchDecodeObserved,
  apiUsageDecodeTrace,
  apiRequestBuildTrace,
  apiHttpRequestTimedOut,
  apiHttpRequestCancelled,
  apiErrorBodyReadTrace,
  apiProviderFailed,
  apiProviderDegraded,
  apiHermesLiveTransientDegraded,
  apiHermesLiveFrameBlocked,
  apiHermesLiveSocketOk,
  apiHermesLiveSocketDegraded,
  apiHermesLiveSocketTimedOut,
  apiHermesLiveTransientOk,
  apiHermesRelayReachabilityDegraded,
  apiHermesRelayReachabilityOk,
  apiHermesPreviewOutcomeOk,
  apiHermesPreviewOutcomeDegraded,
  apiHermesPreviewOutcomeFailed,
  apiHermesPreviewOutcomeTimedOut,
  apiMcpConnectionTestDegraded,
  apiMcpConnectionTestTimedOut,
  apiHistoryImportDegraded,
  apiHistoryImportStarted,
  apiHistoryImportOk,
  apiHistoryImportFailed,
  apiHistoryImportCancelled,
  apiHistoryImportTimedOut,
  apiHistoryImportBlocked,
  apiServerAlertStarted,
  apiServerAlertOk,
  apiServerAlertFailed,
  apiServerAlertTimedOut,
  apiServerAlertBlocked,
];
