// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const chatCapabilityExecuteStarted = LogEvent(
  LogSubsystem.chat,
  'capability_execute',
  LogOutcome.started,
  category: LogCategory.tools,
);
const chatCapabilityExecuteOk = LogEvent(
  LogSubsystem.chat,
  'capability_execute',
  LogOutcome.ok,
  category: LogCategory.tools,
);
const chatCapabilityExecuteFailed = LogEvent(
  LogSubsystem.chat,
  'capability_execute',
  LogOutcome.failed,
  category: LogCategory.tools,
);
const chatCapabilityRunOk = LogEvent(
  LogSubsystem.chat,
  'capability_run',
  LogOutcome.ok,
  category: LogCategory.tools,
);
const chatStreamSubscriptionCancelDegraded = LogEvent(
  LogSubsystem.chat,
  'stream_subscription_cancel',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const chatApiKeyHashDegraded = LogEvent(
  LogSubsystem.chat,
  'api_key_hash',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatStreamSessionStarted = LogEvent(
  LogSubsystem.chat,
  'stream_session',
  LogOutcome.started,
  category: LogCategory.general,
);
const chatBackgroundProtectionDegraded = LogEvent(
  LogSubsystem.chat,
  'background_protection',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatSystemPromptPreservationObserved = LogEvent(
  LogSubsystem.chat,
  'system_prompt_preservation',
  LogOutcome.observed,
  category: LogCategory.general,
);
const chatApiRequestStarted = LogEvent(
  LogSubsystem.chat,
  'api_request',
  LogOutcome.started,
  category: LogCategory.api,
);
const chatApiRequestCancelled = LogEvent(
  LogSubsystem.chat,
  'api_request',
  LogOutcome.cancelled,
  category: LogCategory.api,
);
const chatApiRequestTimedOut = LogEvent(
  LogSubsystem.chat,
  'api_request',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const chatApiRequestFailed = LogEvent(
  LogSubsystem.chat,
  'api_request',
  LogOutcome.failed,
  category: LogCategory.api,
);
const chatApiStreamStarted = LogEvent(
  LogSubsystem.chat,
  'api_stream',
  LogOutcome.started,
  category: LogCategory.api,
);
const chatApiStreamOk = LogEvent(
  LogSubsystem.chat,
  'api_stream',
  LogOutcome.ok,
  category: LogCategory.api,
);
const chatStreamStatusOk = LogEvent(
  LogSubsystem.chat,
  'stream_status',
  LogOutcome.ok,
  category: LogCategory.chat,
);
const chatStreamStatusCancelled = LogEvent(
  LogSubsystem.chat,
  'stream_status',
  LogOutcome.cancelled,
  category: LogCategory.chat,
);
const chatStreamStatusTimedOut = LogEvent(
  LogSubsystem.chat,
  'stream_status',
  LogOutcome.timedOut,
  category: LogCategory.chat,
);
const chatStreamStatusFailed = LogEvent(
  LogSubsystem.chat,
  'stream_status',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatStreamDurationStarted = LogEvent(
  LogSubsystem.chat,
  'stream_duration',
  LogOutcome.started,
  category: LogCategory.performance,
);
const chatStreamDurationOk = LogEvent(
  LogSubsystem.chat,
  'stream_duration',
  LogOutcome.ok,
  category: LogCategory.performance,
);
const chatStreamDurationCancelled = LogEvent(
  LogSubsystem.chat,
  'stream_duration',
  LogOutcome.cancelled,
  category: LogCategory.performance,
);
const chatStreamDurationTimedOut = LogEvent(
  LogSubsystem.chat,
  'stream_duration',
  LogOutcome.timedOut,
  category: LogCategory.performance,
);
const chatStreamDurationFailed = LogEvent(
  LogSubsystem.chat,
  'stream_duration',
  LogOutcome.failed,
  category: LogCategory.performance,
);
const chatMessagePersistenceBlocked = LogEvent(
  LogSubsystem.chat,
  'message_persistence',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const chatGenerationCostPollDegraded = LogEvent(
  LogSubsystem.chat,
  'generation_cost_poll',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatGenerationCostPollOk = LogEvent(
  LogSubsystem.chat,
  'generation_cost_poll',
  LogOutcome.ok,
  category: LogCategory.general,
);
const chatGenerationCostFetchStarted = LogEvent(
  LogSubsystem.chat,
  'generation_cost_fetch',
  LogOutcome.started,
  category: LogCategory.general,
);
const chatGenerationCostFetchBlocked = LogEvent(
  LogSubsystem.chat,
  'generation_cost_fetch',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const chatGenerationCostFetchObserved = LogEvent(
  LogSubsystem.chat,
  'generation_cost_fetch',
  LogOutcome.observed,
  category: LogCategory.general,
);
const chatGenerationCostFetchDegraded = LogEvent(
  LogSubsystem.chat,
  'generation_cost_fetch',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatGenerationCostFetchTimedOut = LogEvent(
  LogSubsystem.chat,
  'generation_cost_fetch',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const chatGenerationCostFetchFailed = LogEvent(
  LogSubsystem.chat,
  'generation_cost_fetch',
  LogOutcome.failed,
  category: LogCategory.general,
);
const chatGenerationCostRecordOk = LogEvent(
  LogSubsystem.chat,
  'generation_cost_record',
  LogOutcome.ok,
  category: LogCategory.general,
);
const chatGenerationCostRecordObserved = LogEvent(
  LogSubsystem.chat,
  'generation_cost_record',
  LogOutcome.observed,
  category: LogCategory.general,
);
const chatGenerationCostRecordDegraded = LogEvent(
  LogSubsystem.chat,
  'generation_cost_record',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatSearchCostRecordOk = LogEvent(
  LogSubsystem.chat,
  'search_cost_record',
  LogOutcome.ok,
  category: LogCategory.general,
);
const chatSearchCostRecordDegraded = LogEvent(
  LogSubsystem.chat,
  'search_cost_record',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatBudgetCostRecordOk = LogEvent(
  LogSubsystem.chat,
  'budget_cost_record',
  LogOutcome.ok,
  category: LogCategory.general,
);
const chatTitleGenerationStarted = LogEvent(
  LogSubsystem.chat,
  'title_generation',
  LogOutcome.started,
  category: LogCategory.general,
);
const chatTitleGenerationOk = LogEvent(
  LogSubsystem.chat,
  'title_generation',
  LogOutcome.ok,
  category: LogCategory.general,
);
const chatTitleGenerationObserved = LogEvent(
  LogSubsystem.chat,
  'title_generation',
  LogOutcome.observed,
  category: LogCategory.general,
);
const chatTitleGenerationDegraded = LogEvent(
  LogSubsystem.chat,
  'title_generation',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatTitleGenerationFailed = LogEvent(
  LogSubsystem.chat,
  'title_generation',
  LogOutcome.failed,
  category: LogCategory.general,
);
const chatTitleGenerationTrace = LogEvent(
  LogSubsystem.chat,
  'title_generation',
  LogOutcome.trace,
  category: LogCategory.general,
);
const chatRetryToolsObserved = LogEvent(
  LogSubsystem.chat,
  'retry_tools',
  LogOutcome.observed,
  category: LogCategory.general,
);
const chatContextTrimObserved = LogEvent(
  LogSubsystem.chat,
  'context_trim',
  LogOutcome.observed,
  category: LogCategory.general,
);
const chatGeneratedImageExternalizeDegraded = LogEvent(
  LogSubsystem.chat,
  'generated_image_externalize',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatGeneratedImageMigrationOk = LogEvent(
  LogSubsystem.chat,
  'generated_image_migration',
  LogOutcome.ok,
  category: LogCategory.general,
);
const chatGeneratedImageRollbackDegraded = LogEvent(
  LogSubsystem.chat,
  'generated_image_rollback',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatCostSettlementObserved = LogEvent(
  LogSubsystem.chat,
  'cost_settlement',
  LogOutcome.observed,
  category: LogCategory.general,
);
const chatCostSettlementDegraded = LogEvent(
  LogSubsystem.chat,
  'cost_settlement',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatCostSettlementBlocked = LogEvent(
  LogSubsystem.chat,
  'cost_settlement',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const chatCredentialBlocked = LogEvent(
  LogSubsystem.chat,
  'credential',
  LogOutcome.blocked,
  category: LogCategory.auth,
);
const chatProviderDispatchBlocked = LogEvent(
  LogSubsystem.chat,
  'provider_dispatch',
  LogOutcome.blocked,
  category: LogCategory.api,
);

/// A Gemini-direct send Google refused as overloaded is re-sent once to the
/// same model through OpenRouter.
const chatProviderFailoverStarted = LogEvent(
  LogSubsystem.chat,
  'provider_failover',
  LogOutcome.started,
  category: LogCategory.api,
);

/// A failover reply streamed but its notice could not be saved on the message.
const chatProviderFailoverDegraded = LogEvent(
  LogSubsystem.chat,
  'provider_failover',
  LogOutcome.degraded,
  category: LogCategory.api,
);

/// A same-model failover was considered but not performed; `reason` says why.
const chatProviderFailoverBlocked = LogEvent(
  LogSubsystem.chat,
  'provider_failover',
  LogOutcome.blocked,
  category: LogCategory.api,
);
const chatPrivacyModeObserved = LogEvent(
  LogSubsystem.chat,
  'privacy_mode',
  LogOutcome.observed,
  category: LogCategory.general,
);
const chatWebSearchRequestObserved = LogEvent(
  LogSubsystem.chat,
  'web_search_request',
  LogOutcome.observed,
  category: LogCategory.general,
);
const chatGenerationCaptureObserved = LogEvent(
  LogSubsystem.chat,
  'generation_capture',
  LogOutcome.observed,
  category: LogCategory.general,
);
const chatToolLoopStarted = LogEvent(
  LogSubsystem.chat,
  'tool_loop',
  LogOutcome.started,
  category: LogCategory.general,
);
const chatToolLoopObserved = LogEvent(
  LogSubsystem.chat,
  'tool_loop',
  LogOutcome.observed,
  category: LogCategory.general,
);
const chatToolLoopTrace = LogEvent(
  LogSubsystem.chat,
  'tool_loop',
  LogOutcome.trace,
  category: LogCategory.general,
);
const chatToolLoopDegraded = LogEvent(
  LogSubsystem.chat,
  'tool_loop',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatToolLoopBlocked = LogEvent(
  LogSubsystem.chat,
  'tool_loop',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const chatToolLoopFailed = LogEvent(
  LogSubsystem.chat,
  'tool_loop',
  LogOutcome.failed,
  category: LogCategory.general,
);
const chatRepetitionGuardDegraded = LogEvent(
  LogSubsystem.chat,
  'repetition_guard',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatEmptyResponseDegraded = LogEvent(
  LogSubsystem.chat,
  'empty_response',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatFreeTierRefreshObserved = LogEvent(
  LogSubsystem.chat,
  'free_tier_refresh',
  LogOutcome.observed,
  category: LogCategory.general,
);
const chatWebSearchResponseObserved = LogEvent(
  LogSubsystem.chat,
  'web_search_response',
  LogOutcome.observed,
  category: LogCategory.general,
);
const chatWebSearchResponseDegraded = LogEvent(
  LogSubsystem.chat,
  'web_search_response',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatToolPersistenceStarted = LogEvent(
  LogSubsystem.chat,
  'tool_persistence',
  LogOutcome.started,
  category: LogCategory.general,
);
const chatWebSearchPersistenceStarted = LogEvent(
  LogSubsystem.chat,
  'web_search_persistence',
  LogOutcome.started,
  category: LogCategory.general,
);
const chatWebSearchPersistenceOk = LogEvent(
  LogSubsystem.chat,
  'web_search_persistence',
  LogOutcome.ok,
  category: LogCategory.general,
);
const chatMessageHistoryRebuildObserved = LogEvent(
  LogSubsystem.chat,
  'message_history_rebuild',
  LogOutcome.observed,
  category: LogCategory.general,
);
const chatMessageHistoryRebuildDegraded = LogEvent(
  LogSubsystem.chat,
  'message_history_rebuild',
  LogOutcome.degraded,
  category: LogCategory.general,
);

/// Runaway-stream cutoff could not cancel and finalize the trimmed response.
const chatRepetitionCutoffFailed = LogEvent(
  LogSubsystem.chat,
  'repetition_cutoff',
  LogOutcome.failed,
  category: LogCategory.general,
);

/// Every chat-service event declared in this library, in declaration order.
const chatServiceEvents = <LogEvent>[
  chatCapabilityExecuteStarted,
  chatCapabilityExecuteOk,
  chatCapabilityExecuteFailed,
  chatCapabilityRunOk,
  chatStreamSubscriptionCancelDegraded,
  chatApiKeyHashDegraded,
  chatStreamSessionStarted,
  chatBackgroundProtectionDegraded,
  chatSystemPromptPreservationObserved,
  chatApiRequestStarted,
  chatApiRequestCancelled,
  chatApiRequestTimedOut,
  chatApiRequestFailed,
  chatApiStreamStarted,
  chatApiStreamOk,
  chatStreamStatusOk,
  chatStreamStatusCancelled,
  chatStreamStatusTimedOut,
  chatStreamStatusFailed,
  chatStreamDurationStarted,
  chatStreamDurationOk,
  chatStreamDurationCancelled,
  chatStreamDurationTimedOut,
  chatStreamDurationFailed,
  chatMessagePersistenceBlocked,
  chatGenerationCostPollDegraded,
  chatGenerationCostPollOk,
  chatGenerationCostFetchStarted,
  chatGenerationCostFetchBlocked,
  chatGenerationCostFetchObserved,
  chatGenerationCostFetchDegraded,
  chatGenerationCostFetchTimedOut,
  chatGenerationCostFetchFailed,
  chatGenerationCostRecordOk,
  chatGenerationCostRecordObserved,
  chatGenerationCostRecordDegraded,
  chatSearchCostRecordOk,
  chatSearchCostRecordDegraded,
  chatBudgetCostRecordOk,
  chatTitleGenerationStarted,
  chatTitleGenerationOk,
  chatTitleGenerationObserved,
  chatTitleGenerationDegraded,
  chatTitleGenerationFailed,
  chatTitleGenerationTrace,
  chatRetryToolsObserved,
  chatContextTrimObserved,
  chatGeneratedImageExternalizeDegraded,
  chatGeneratedImageMigrationOk,
  chatGeneratedImageRollbackDegraded,
  chatCostSettlementObserved,
  chatCostSettlementDegraded,
  chatCostSettlementBlocked,
  chatCredentialBlocked,
  chatProviderDispatchBlocked,
  chatProviderFailoverStarted,
  chatProviderFailoverDegraded,
  chatProviderFailoverBlocked,
  chatPrivacyModeObserved,
  chatWebSearchRequestObserved,
  chatGenerationCaptureObserved,
  chatToolLoopStarted,
  chatToolLoopObserved,
  chatToolLoopTrace,
  chatToolLoopDegraded,
  chatToolLoopBlocked,
  chatToolLoopFailed,
  chatRepetitionGuardDegraded,
  chatEmptyResponseDegraded,
  chatFreeTierRefreshObserved,
  chatWebSearchResponseObserved,
  chatWebSearchResponseDegraded,
  chatToolPersistenceStarted,
  chatWebSearchPersistenceStarted,
  chatWebSearchPersistenceOk,
  chatMessageHistoryRebuildObserved,
  chatMessageHistoryRebuildDegraded,
  chatRepetitionCutoffFailed,
];
