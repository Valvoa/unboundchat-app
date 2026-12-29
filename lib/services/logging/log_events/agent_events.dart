// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const agentOrchestratorRunTimedOut = LogEvent(
  LogSubsystem.agent,
  'orchestrator_run',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

const agentOrchestratorRunBlocked = LogEvent(
  LogSubsystem.agent,
  'orchestrator_run',
  LogOutcome.blocked,
  category: LogCategory.agent,
);

const agentOrchestratorRunCancelled = LogEvent(
  LogSubsystem.agent,
  'orchestrator_run',
  LogOutcome.cancelled,
  category: LogCategory.agent,
);

const agentCodeSandboxRunOk = LogEvent(
  LogSubsystem.agent,
  'code_sandbox_run',
  LogOutcome.ok,
  category: LogCategory.agent,
);
const agentCodeSandboxRunFailed = LogEvent(
  LogSubsystem.agent,
  'code_sandbox_run',
  LogOutcome.failed,
  category: LogCategory.agent,
);
const agentCodeSandboxRunTimedOut = LogEvent(
  LogSubsystem.agent,
  'code_sandbox_run',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

const agentMemorySaveDegraded = LogEvent(
  LogSubsystem.agent,
  'memory_save',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentMemoryDeleteDegraded = LogEvent(
  LogSubsystem.agent,
  'memory_delete',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentMemoryExportDegraded = LogEvent(
  LogSubsystem.agent,
  'memory_export',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentArtifactExportFailed = LogEvent(
  LogSubsystem.agent,
  'artifact_export',
  LogOutcome.failed,
  category: LogCategory.agent,
);
const agentRecipeEntriesLoadFailed = LogEvent(
  LogSubsystem.agent,
  'recipe_entries_load',
  LogOutcome.failed,
  category: LogCategory.agent,
);
const agentArtifactExportDegraded = LogEvent(
  LogSubsystem.agent,
  'artifact_export',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentArtifactDraftSaveDegraded = LogEvent(
  LogSubsystem.agent,
  'artifact_draft_save',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentArtifactTransferDegraded = LogEvent(
  LogSubsystem.agent,
  'artifact_transfer',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentChatSettingsLoadDegraded = LogEvent(
  LogSubsystem.agent,
  'chat_settings_load',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const agentChatSettingsMigrationOk = LogEvent(
  LogSubsystem.agent,
  'chat_settings_migration',
  LogOutcome.ok,
  category: LogCategory.general,
);
const agentChatSettingsMigrationDegraded = LogEvent(
  LogSubsystem.agent,
  'chat_settings_migration',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const agentOrchestratorStartDegraded = LogEvent(
  LogSubsystem.agent,
  'orchestrator_start',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentWorkspaceFileMutationDegraded = LogEvent(
  LogSubsystem.agent,
  'workspace_file_mutation',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentDraftContactPickerDegraded = LogEvent(
  LogSubsystem.agent,
  'draft_contact_picker',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentContactRecipientResolutionDegraded = LogEvent(
  LogSubsystem.agent,
  'contact_recipient_resolution',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentRunFeedbackSubmissionDegraded = LogEvent(
  LogSubsystem.agent,
  'run_feedback_submission',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentContextCompactionDegraded = LogEvent(
  LogSubsystem.agent,
  'context_compaction',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentMemoryHydrationDegraded = LogEvent(
  LogSubsystem.agent,
  'memory_hydration',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentConversationHistoryDegraded = LogEvent(
  LogSubsystem.agent,
  'conversation_history',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentContinuationLookupDegraded = LogEvent(
  LogSubsystem.agent,
  'continuation_lookup',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentMaintenanceStreamDegraded = LogEvent(
  LogSubsystem.agent,
  'maintenance_stream',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentMaintenanceUsageDegraded = LogEvent(
  LogSubsystem.agent,
  'maintenance_usage',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentLearnedSkillOutcomeDegraded = LogEvent(
  LogSubsystem.agent,
  'learned_skill_outcome',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentProfileMetadataDegraded = LogEvent(
  LogSubsystem.agent,
  'profile_metadata',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentProfileRefreshDegraded = LogEvent(
  LogSubsystem.agent,
  'profile_refresh',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentDigestMetadataDegraded = LogEvent(
  LogSubsystem.agent,
  'digest_metadata',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentDigestConsolidationDegraded = LogEvent(
  LogSubsystem.agent,
  'digest_consolidation',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentDigestRefreshDegraded = LogEvent(
  LogSubsystem.agent,
  'digest_refresh',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentLearnedSkillMetadataDegraded = LogEvent(
  LogSubsystem.agent,
  'learned_skill_metadata',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentLearnedSkillStepLookupDegraded = LogEvent(
  LogSubsystem.agent,
  'learned_skill_step_lookup',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentLearnedSkillDraftDegraded = LogEvent(
  LogSubsystem.agent,
  'learned_skill_draft',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentModelTierLookupDegraded = LogEvent(
  LogSubsystem.agent,
  'model_tier_lookup',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentModelTierFallbackTrace = LogEvent(
  LogSubsystem.agent,
  'model_tier_fallback',
  LogOutcome.trace,
  category: LogCategory.agent,
);
const agentGenerationCostPollDegraded = LogEvent(
  LogSubsystem.agent,
  'generation_cost_poll',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentConnectorAccountLookupDegraded = LogEvent(
  LogSubsystem.agent,
  'connector_account_lookup',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentCostAttributionDegraded = LogEvent(
  LogSubsystem.agent,
  'cost_attribution',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentExternalActionGuardObserved = LogEvent(
  LogSubsystem.agent,
  'external_action_guard',
  LogOutcome.observed,
  category: LogCategory.agent,
);
const agentCapabilityExecutionStarted = LogEvent(
  LogSubsystem.agent,
  'capability_execution',
  LogOutcome.started,
  category: LogCategory.agent,
);
const agentCapabilityExecutionOk = LogEvent(
  LogSubsystem.agent,
  'capability_execution',
  LogOutcome.ok,
  category: LogCategory.agent,
);
const agentCapabilityExecutionTimedOut = LogEvent(
  LogSubsystem.agent,
  'capability_execution',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);
const agentCapabilityExecutionBlocked = LogEvent(
  LogSubsystem.agent,
  'capability_execution',
  LogOutcome.blocked,
  category: LogCategory.agent,
);
const agentCapabilityExecutionCancelled = LogEvent(
  LogSubsystem.agent,
  'capability_execution',
  LogOutcome.cancelled,
  category: LogCategory.agent,
);
const agentCapabilityExecutionFailed = LogEvent(
  LogSubsystem.agent,
  'capability_execution',
  LogOutcome.failed,
  category: LogCategory.agent,
);
const agentSshExecutionTimedOut = LogEvent(
  LogSubsystem.agent,
  'ssh_execution',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);
const agentCapabilityPermissionObserved = LogEvent(
  LogSubsystem.agent,
  'capability_permission',
  LogOutcome.observed,
  category: LogCategory.agent,
);
const agentRunNotificationFailed = LogEvent(
  LogSubsystem.agent,
  'run_notification',
  LogOutcome.failed,
  category: LogCategory.agent,
);
const agentOrchestratorStartObserved = LogEvent(
  LogSubsystem.agent,
  'orchestrator_start',
  LogOutcome.observed,
  category: LogCategory.agent,
);
const agentToolSetObserved = LogEvent(
  LogSubsystem.agent,
  'tool_set',
  LogOutcome.observed,
  category: LogCategory.agent,
);
const agentConversationHistoryObserved = LogEvent(
  LogSubsystem.agent,
  'conversation_history',
  LogOutcome.observed,
  category: LogCategory.agent,
);
const agentOrchestratorRunStarted = LogEvent(
  LogSubsystem.agent,
  'orchestrator_run',
  LogOutcome.started,
  category: LogCategory.agent,
);
const agentOrchestratorRunObserved = LogEvent(
  LogSubsystem.agent,
  'orchestrator_run',
  LogOutcome.observed,
  category: LogCategory.agent,
);
const agentOrchestratorRunOk = LogEvent(
  LogSubsystem.agent,
  'orchestrator_run',
  LogOutcome.ok,
  category: LogCategory.agent,
);
const agentOrchestratorRunDegraded = LogEvent(
  LogSubsystem.agent,
  'orchestrator_run',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentOrchestratorRunFailed = LogEvent(
  LogSubsystem.agent,
  'orchestrator_run',
  LogOutcome.failed,
  category: LogCategory.agent,
);
const agentSelfCheckDegraded = LogEvent(
  LogSubsystem.agent,
  'self_check',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentBrowserErasePendingObserved = LogEvent(
  LogSubsystem.agent,
  'browser_erase_pending',
  LogOutcome.observed,
  category: LogCategory.agent,
  remote: true,
);
const agentBrowserEraseClearedOk = LogEvent(
  LogSubsystem.agent,
  'browser_erase_cleared',
  LogOutcome.ok,
  category: LogCategory.agent,
  remote: true,
);
const agentBrowserEraseFailed = LogEvent(
  LogSubsystem.agent,
  'browser_erase',
  LogOutcome.failed,
  category: LogCategory.agent,
  remote: true,
);
const agentBrowserEraseTimedOut = LogEvent(
  LogSubsystem.agent,
  'browser_erase',
  LogOutcome.timedOut,
  category: LogCategory.agent,
  remote: true,
);
const agentBrowserNativeCallStarted = LogEvent(
  LogSubsystem.agent,
  'browser_native_call',
  LogOutcome.started,
  category: LogCategory.agent,
);
const agentBrowserNativeCallOk = LogEvent(
  LogSubsystem.agent,
  'browser_native_call',
  LogOutcome.ok,
  category: LogCategory.agent,
);
const agentBrowserNativeCallFailed = LogEvent(
  LogSubsystem.agent,
  'browser_native_call',
  LogOutcome.failed,
  category: LogCategory.agent,
);
const agentBrowserNativeCallTimedOut = LogEvent(
  LogSubsystem.agent,
  'browser_native_call',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);
const agentBrowserNativeCallCancelled = LogEvent(
  LogSubsystem.agent,
  'browser_native_call',
  LogOutcome.cancelled,
  category: LogCategory.agent,
);
const agentBrowserNativeBindingDegraded = LogEvent(
  LogSubsystem.agent,
  'browser_native_binding',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentBrowserSessionCleanupOk = LogEvent(
  LogSubsystem.agent,
  'browser_session_cleanup',
  LogOutcome.ok,
  category: LogCategory.agent,
);
const agentBrowserSessionCleanupTimedOut = LogEvent(
  LogSubsystem.agent,
  'browser_session_cleanup',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);
const agentBrowserSessionCleanupDegraded = LogEvent(
  LogSubsystem.agent,
  'browser_session_cleanup',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentSourceRollupFailed = LogEvent(
  LogSubsystem.agent,
  'source_rollup',
  LogOutcome.failed,
  category: LogCategory.agent,
);
const agentConnectorAuthObserved = LogEvent(
  LogSubsystem.agent,
  'connector_auth',
  LogOutcome.observed,
  category: LogCategory.agent,
);
const agentOrchestratorRetryDegraded = LogEvent(
  LogSubsystem.agent,
  'orchestrator_retry',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentPlanningDegraded = LogEvent(
  LogSubsystem.agent,
  'planning',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentWorkspaceAttachmentCopyDegraded = LogEvent(
  LogSubsystem.agent,
  'workspace_attachment_copy',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentCostReconciliationOk = LogEvent(
  LogSubsystem.agent,
  'cost_reconciliation',
  LogOutcome.ok,
  category: LogCategory.general,
);
const agentBackgroundProtectionDegraded = LogEvent(
  LogSubsystem.agent,
  'background_protection',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentRunReconciliationOk = LogEvent(
  LogSubsystem.agent,
  'run_reconciliation',
  LogOutcome.ok,
  category: LogCategory.general,
);
const agentRunReconciliationFailed = LogEvent(
  LogSubsystem.agent,
  'run_reconciliation',
  LogOutcome.failed,
  category: LogCategory.general,
);
const agentRunNotificationInitializationStarted = LogEvent(
  LogSubsystem.agent,
  'run_notification_initialization',
  LogOutcome.started,
  category: LogCategory.agent,
);
const agentRunNotificationInitializationOk = LogEvent(
  LogSubsystem.agent,
  'run_notification_initialization',
  LogOutcome.ok,
  category: LogCategory.agent,
);
const agentRunNotificationInitializationCancelled = LogEvent(
  LogSubsystem.agent,
  'run_notification_initialization',
  LogOutcome.cancelled,
  category: LogCategory.agent,
);
const agentRunNotificationInitializationTimedOut = LogEvent(
  LogSubsystem.agent,
  'run_notification_initialization',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);
const agentRunNotificationInitializationDegraded = LogEvent(
  LogSubsystem.agent,
  'run_notification_initialization',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentRunNotificationInitializationFailed = LogEvent(
  LogSubsystem.agent,
  'run_notification_initialization',
  LogOutcome.failed,
  category: LogCategory.general,
);
const agentRunNotificationRouteFailed = LogEvent(
  LogSubsystem.agent,
  'run_notification_route',
  LogOutcome.failed,
  category: LogCategory.general,
);

/// Stored calendar draft JSON was malformed and the draft is unavailable.
const agentCalendarDraftDecodeDegraded = LogEvent(
  LogSubsystem.agent,
  'calendar_draft_decode',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Malformed calendar artifact content made its provider action preview
/// unavailable.
const agentCalendarProviderPreviewDegraded = LogEvent(
  LogSubsystem.agent,
  'calendar_provider_preview',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Malformed conversation overrides were replaced with empty settings.
const agentChatSettingsOverrideDecodeDegraded = LogEvent(
  LogSubsystem.agent,
  'chat_settings_override_decode',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Stored email draft JSON was malformed and the draft is unavailable.
const agentEmailDraftDecodeDegraded = LogEvent(
  LogSubsystem.agent,
  'email_draft_decode',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Malformed email artifact content made its provider confirmation preview
/// unavailable.
const agentEmailProviderPreviewDegraded = LogEvent(
  LogSubsystem.agent,
  'email_provider_preview',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Live-trace metadata could not be decoded for display.
const agentLiveTraceMetadataTrace = LogEvent(
  LogSubsystem.agent,
  'live_trace_metadata',
  LogOutcome.trace,
  category: LogCategory.agent,
);

/// Expired live-trace snapshot or controller cleanup did not complete.
const agentLiveTraceCleanupDegraded = LogEvent(
  LogSubsystem.agent,
  'live_trace_cleanup',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Malformed persisted provenance was replaced with an empty map, losing
/// source/run attribution.
const agentMemoryProvenanceDecodeDegraded = LogEvent(
  LogSubsystem.agent,
  'memory_provenance_decode',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Malformed memory task details could not be decoded.
const agentMemoryTaskDetailsDecodeDegraded = LogEvent(
  LogSubsystem.agent,
  'memory_task_details_decode',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// An agent model stream subscription could not be cancelled cleanly.
const agentModelStreamCleanupDegraded = LogEvent(
  LogSubsystem.agent,
  'model_stream_cleanup',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Plan checklist content could not be parsed for display.
const agentPlanChecklistTrace = LogEvent(
  LogSubsystem.agent,
  'plan_checklist',
  LogOutcome.trace,
  category: LogCategory.agent,
);

/// Malformed run post-mortem metadata could not be decoded.
const agentPostMortemMetadataDegraded = LogEvent(
  LogSubsystem.agent,
  'post_mortem_metadata',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// A user-requested run cancellation failed.
const agentRunCancellationFailed = LogEvent(
  LogSubsystem.agent,
  'run_cancellation',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// A user-requested run retry, continuation, extension, stop, or feedback
/// control failed.
const agentRunControlFailed = LogEvent(
  LogSubsystem.agent,
  'run_control',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// Native browser allocation or bootstrap failed before navigation.
const agentBrowserStartupFailed = LogEvent(
  LogSubsystem.agent,
  'browser_startup',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// Startup or its read-only fallback needs release-visible diagnostics.
const agentBrowserStartupDegraded = LogEvent(
  LogSubsystem.agent,
  'browser_startup',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Startup did not settle within its deadline; its outcome is unknown.
const agentBrowserStartupTimedOut = LogEvent(
  LogSubsystem.agent,
  'browser_startup',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

/// A native dialog answer did not settle; its effect remains unknown.
const agentBrowserDialogAnswerTimedOut = LogEvent(
  LogSubsystem.agent,
  'browser_dialog_answer',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

/// A live agent browser control (take control, give back, navigation, or
/// forwarded page input) failed.
const agentBrowserLiveControlFailed = LogEvent(
  LogSubsystem.agent,
  'browser_live_control',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// Listing or forgetting the agent browser's signed-in sites failed.
const agentBrowserSitesFailed = LogEvent(
  LogSubsystem.agent,
  'browser_sites',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// Agent run detail lookup or presentation could not be opened.
const agentRunDetailOpenFailed = LogEvent(
  LogSubsystem.agent,
  'run_detail_open',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// Run feedback resources could not be released.
const agentRunFeedbackReleaseDegraded = LogEvent(
  LogSubsystem.agent,
  'run_feedback_release',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// A terminal agent run could not complete lifecycle unregister/release
/// cleanup.
const agentRunLifecycleCleanupDegraded = LogEvent(
  LogSubsystem.agent,
  'run_lifecycle_cleanup',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Malformed persisted run metadata could not be decoded.
const agentRunMetadataDecodeDegraded = LogEvent(
  LogSubsystem.agent,
  'run_metadata_decode',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Run-notification subscriptions or service teardown did not complete.
const agentRunNotificationCleanupDegraded = LogEvent(
  LogSubsystem.agent,
  'run_notification_cleanup',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Stale "Needs your input" notifications were withdrawn; fields carry only
/// the reason and how many.
const agentRunNotificationRetractOk = LogEvent(
  LogSubsystem.agent,
  'run_notification_retract',
  LogOutcome.ok,
  category: LogCategory.agent,
);

/// A run or step stream subscription could not be cancelled during replacement
/// or disposal.
const agentRunSubscriptionCleanupDegraded = LogEvent(
  LogSubsystem.agent,
  'run_subscription_cleanup',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Run vitals metadata could not be decoded for display.
const agentRunVitalsMetadataTrace = LogEvent(
  LogSubsystem.agent,
  'run_vitals_metadata',
  LogOutcome.trace,
  category: LogCategory.agent,
);

/// Malformed recipe metadata silently dropped skill configuration.
const agentSkillMetadataDecodeDegraded = LogEvent(
  LogSubsystem.agent,
  'skill_metadata_decode',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// An orchestrator timeline step could not be rendered from its stored form.
const agentTimelineOrchestratorStepTrace = LogEvent(
  LogSubsystem.agent,
  'timeline_orchestrator_step',
  LogOutcome.trace,
  category: LogCategory.agent,
);

/// A research timeline step could not be rendered from its stored form.
const agentTimelineResearchStepTrace = LogEvent(
  LogSubsystem.agent,
  'timeline_research_step',
  LogOutcome.trace,
  category: LogCategory.agent,
);

/// Timeline step metadata could not be decoded for display.
const agentTimelineStepMetadataTrace = LogEvent(
  LogSubsystem.agent,
  'timeline_step_metadata',
  LogOutcome.trace,
  category: LogCategory.agent,
);

/// Malformed workspace metadata lost extraction state and artifact attributes.
const agentWorkspaceMetadataDecodeDegraded = LogEvent(
  LogSubsystem.agent,
  'workspace_metadata_decode',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// A private-context bookkeeping write could not be persisted.
const agentPrivateContextWriteDegraded = LogEvent(
  LogSubsystem.agent,
  'private_context_write',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

const agentTurnCostSettlementTimedOut = LogEvent(
  LogSubsystem.agent,
  'turn_cost_settlement',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

/// A remote MCP tool returned a known failure to the agent.
const agentMcpToolCallDegraded = LogEvent(
  LogSubsystem.agent,
  'mcp_tool_call',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// A remote MCP call timed out, so its result is unknown.
const agentMcpToolCallTimedOut = LogEvent(
  LogSubsystem.agent,
  'mcp_tool_call',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

const agentCodeSandboxStartupTimedOut = LogEvent(
  LogSubsystem.agent,
  'code_sandbox_startup',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

const agentCodeSandboxCleanupJoinTimedOut = LogEvent(
  LogSubsystem.agent,
  'code_sandbox_cleanup_join',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

const agentCodeSandboxCleanupDegraded = LogEvent(
  LogSubsystem.agent,
  'code_sandbox_cleanup',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

const agentCodeSandboxRetirementStarted = LogEvent(
  LogSubsystem.agent,
  'code_sandbox_retirement',
  LogOutcome.started,
  category: LogCategory.agent,
);
const agentCodeSandboxRetirementOk = LogEvent(
  LogSubsystem.agent,
  'code_sandbox_retirement',
  LogOutcome.ok,
  category: LogCategory.agent,
);
const agentCodeSandboxRetirementTimedOut = LogEvent(
  LogSubsystem.agent,
  'code_sandbox_retirement',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);
const agentCodeSandboxRetirementFailed = LogEvent(
  LogSubsystem.agent,
  'code_sandbox_retirement',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentRunDetailLoadFailed = LogEvent(
  LogSubsystem.agent,
  'run_detail_load',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentRunTimelineLoadFailed = LogEvent(
  LogSubsystem.agent,
  'run_timeline_load',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentRuntimeObservationDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_observation',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentRuntimeObservationTimedOut = LogEvent(
  LogSubsystem.agent,
  'runtime_observation',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

const agentBrowserObservationDegraded = LogEvent(
  LogSubsystem.agent,
  'browser_observation',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentBrowserObservationTimedOut = LogEvent(
  LogSubsystem.agent,
  'browser_observation',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

const agentCodeObservationDegraded = LogEvent(
  LogSubsystem.agent,
  'code_observation',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentCodeObservationTimedOut = LogEvent(
  LogSubsystem.agent,
  'code_observation',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

const agentImageReadDegraded = LogEvent(
  LogSubsystem.agent,
  'image_read',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentImageReadTimedOut = LogEvent(
  LogSubsystem.agent,
  'image_read',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

const agentDocumentWorkerDegraded = LogEvent(
  LogSubsystem.agent,
  'document_worker',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentDocumentWorkerTimedOut = LogEvent(
  LogSubsystem.agent,
  'document_worker',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

/// Every event declared in this library, in declaration order.
const agentArtifactDraftSaveStarted = LogEvent(
  LogSubsystem.agent,
  'artifact_draft_save',
  LogOutcome.started,
  category: LogCategory.agent,
);

const agentArtifactDraftSaveOk = LogEvent(
  LogSubsystem.agent,
  'artifact_draft_save',
  LogOutcome.ok,
  category: LogCategory.agent,
);

const agentArtifactDraftSaveFailed = LogEvent(
  LogSubsystem.agent,
  'artifact_draft_save',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentArtifactDraftSaveTimedOut = LogEvent(
  LogSubsystem.agent,
  'artifact_draft_save',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

const agentContactRecipientResolutionStarted = LogEvent(
  LogSubsystem.agent,
  'contact_recipient_resolution',
  LogOutcome.started,
  category: LogCategory.agent,
);

const agentContactRecipientResolutionOk = LogEvent(
  LogSubsystem.agent,
  'contact_recipient_resolution',
  LogOutcome.ok,
  category: LogCategory.agent,
);

const agentContactRecipientResolutionCancelled = LogEvent(
  LogSubsystem.agent,
  'contact_recipient_resolution',
  LogOutcome.cancelled,
  category: LogCategory.agent,
);

const agentContactRecipientResolutionFailed = LogEvent(
  LogSubsystem.agent,
  'contact_recipient_resolution',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentReminderPrivacyStarted = LogEvent(
  LogSubsystem.agent,
  'reminder_privacy',
  LogOutcome.started,
  category: LogCategory.agent,
);
const agentReminderPrivacyOk = LogEvent(
  LogSubsystem.agent,
  'reminder_privacy',
  LogOutcome.ok,
  category: LogCategory.agent,
);
const agentReminderPrivacyFailed = LogEvent(
  LogSubsystem.agent,
  'reminder_privacy',
  LogOutcome.failed,
  category: LogCategory.agent,
);
const agentReminderOwnershipBlocked = LogEvent(
  LogSubsystem.agent,
  'reminder_ownership',
  LogOutcome.blocked,
  category: LogCategory.agent,
);
const agentReminderPrivacyObserved = LogEvent(
  LogSubsystem.agent,
  'reminder_privacy',
  LogOutcome.observed,
  category: LogCategory.agent,
);
const agentCalendarMutationBlocked = LogEvent(
  LogSubsystem.agent,
  'calendar_mutation',
  LogOutcome.blocked,
  category: LogCategory.agent,
);

const agentCalendarPreDispatchBlocked = LogEvent(
  LogSubsystem.agent,
  'calendar_pre_dispatch',
  LogOutcome.blocked,
  category: LogCategory.agent,
);

const agentEvents = <LogEvent>[
  agentCalendarMutationBlocked,
  agentCalendarPreDispatchBlocked,
  agentReminderPrivacyObserved,
  agentReminderPrivacyStarted,
  agentReminderPrivacyOk,
  agentReminderPrivacyFailed,
  agentReminderOwnershipBlocked,

  agentArtifactDraftSaveStarted,
  agentArtifactDraftSaveOk,
  agentArtifactDraftSaveFailed,
  agentArtifactDraftSaveTimedOut,
  agentContactRecipientResolutionStarted,
  agentContactRecipientResolutionOk,
  agentContactRecipientResolutionCancelled,
  agentContactRecipientResolutionFailed,
  agentOrchestratorRunTimedOut,
  agentOrchestratorRunBlocked,
  agentOrchestratorRunCancelled,
  agentDocumentWorkerDegraded,
  agentDocumentWorkerTimedOut,
  agentImageReadDegraded,
  agentImageReadTimedOut,
  agentCodeObservationDegraded,
  agentCodeObservationTimedOut,
  agentBrowserObservationDegraded,
  agentBrowserObservationTimedOut,
  agentRuntimeObservationDegraded,
  agentRuntimeObservationTimedOut,
  agentCodeSandboxRunOk,
  agentCodeSandboxRunFailed,
  agentCodeSandboxRunTimedOut,
  agentPrivateContextWriteDegraded,
  agentMemorySaveDegraded,
  agentMemoryDeleteDegraded,
  agentMemoryExportDegraded,
  agentArtifactExportFailed,
  agentRecipeEntriesLoadFailed,
  agentArtifactExportDegraded,
  agentArtifactDraftSaveDegraded,
  agentArtifactTransferDegraded,
  agentChatSettingsLoadDegraded,
  agentChatSettingsMigrationOk,
  agentChatSettingsMigrationDegraded,
  agentOrchestratorStartDegraded,
  agentWorkspaceFileMutationDegraded,
  agentDraftContactPickerDegraded,
  agentContactRecipientResolutionDegraded,
  agentRunFeedbackSubmissionDegraded,
  agentContextCompactionDegraded,
  agentMemoryHydrationDegraded,
  agentConversationHistoryDegraded,
  agentContinuationLookupDegraded,
  agentMaintenanceStreamDegraded,
  agentMaintenanceUsageDegraded,
  agentLearnedSkillOutcomeDegraded,
  agentProfileMetadataDegraded,
  agentProfileRefreshDegraded,
  agentDigestMetadataDegraded,
  agentDigestConsolidationDegraded,
  agentDigestRefreshDegraded,
  agentLearnedSkillMetadataDegraded,
  agentLearnedSkillStepLookupDegraded,
  agentLearnedSkillDraftDegraded,
  agentModelTierLookupDegraded,
  agentModelTierFallbackTrace,
  agentGenerationCostPollDegraded,
  agentConnectorAccountLookupDegraded,
  agentCostAttributionDegraded,
  agentExternalActionGuardObserved,
  agentCapabilityExecutionStarted,
  agentCapabilityExecutionOk,
  agentCapabilityExecutionBlocked,
  agentCapabilityExecutionCancelled,
  agentCapabilityExecutionFailed,
  agentCapabilityExecutionTimedOut,
  agentSshExecutionTimedOut,
  agentCapabilityPermissionObserved,
  agentRunNotificationFailed,
  agentOrchestratorStartObserved,
  agentToolSetObserved,
  agentConversationHistoryObserved,
  agentOrchestratorRunStarted,
  agentOrchestratorRunObserved,
  agentOrchestratorRunOk,
  agentOrchestratorRunDegraded,
  agentOrchestratorRunFailed,
  agentSelfCheckDegraded,
  agentBrowserErasePendingObserved,
  agentBrowserEraseClearedOk,
  agentBrowserEraseFailed,
  agentBrowserEraseTimedOut,
  agentBrowserNativeCallStarted,
  agentBrowserNativeCallOk,
  agentBrowserNativeCallFailed,
  agentBrowserNativeCallTimedOut,
  agentBrowserNativeCallCancelled,
  agentBrowserNativeBindingDegraded,
  agentBrowserSessionCleanupDegraded,
  agentBrowserSessionCleanupTimedOut,
  agentBrowserSessionCleanupOk,
  agentSourceRollupFailed,
  agentConnectorAuthObserved,
  agentOrchestratorRetryDegraded,
  agentPlanningDegraded,
  agentWorkspaceAttachmentCopyDegraded,
  agentCostReconciliationOk,
  agentBackgroundProtectionDegraded,
  agentRunReconciliationOk,
  agentRunReconciliationFailed,
  agentRunNotificationInitializationStarted,
  agentRunNotificationInitializationOk,
  agentRunNotificationInitializationCancelled,
  agentRunNotificationInitializationTimedOut,
  agentRunNotificationInitializationDegraded,
  agentRunNotificationInitializationFailed,
  agentRunNotificationRouteFailed,
  agentCalendarDraftDecodeDegraded,
  agentCalendarProviderPreviewDegraded,
  agentChatSettingsOverrideDecodeDegraded,
  agentEmailDraftDecodeDegraded,
  agentEmailProviderPreviewDegraded,
  agentLiveTraceMetadataTrace,
  agentLiveTraceCleanupDegraded,
  agentMemoryProvenanceDecodeDegraded,
  agentMemoryTaskDetailsDecodeDegraded,
  agentModelStreamCleanupDegraded,
  agentPlanChecklistTrace,
  agentPostMortemMetadataDegraded,
  agentRunCancellationFailed,
  agentRunControlFailed,
  agentBrowserStartupFailed,
  agentBrowserStartupDegraded,
  agentBrowserStartupTimedOut,
  agentBrowserDialogAnswerTimedOut,
  agentBrowserLiveControlFailed,
  agentBrowserSitesFailed,
  agentRunDetailOpenFailed,
  agentRunFeedbackReleaseDegraded,
  agentRunLifecycleCleanupDegraded,
  agentRunMetadataDecodeDegraded,
  agentRunNotificationCleanupDegraded,
  agentRunSubscriptionCleanupDegraded,
  agentRunVitalsMetadataTrace,
  agentSkillMetadataDecodeDegraded,
  agentTimelineOrchestratorStepTrace,
  agentTimelineResearchStepTrace,
  agentTimelineStepMetadataTrace,
  agentWorkspaceMetadataDecodeDegraded,
  agentTurnCostSettlementTimedOut,
  agentMcpToolCallDegraded,
  agentMcpToolCallTimedOut,
  agentCodeSandboxStartupTimedOut,
  agentCodeSandboxCleanupJoinTimedOut,
  agentCodeSandboxCleanupDegraded,
  agentCodeSandboxRetirementStarted,
  agentCodeSandboxRetirementOk,
  agentCodeSandboxRetirementTimedOut,
  agentCodeSandboxRetirementFailed,
  agentRunNotificationRetractOk,
  agentRunDetailLoadFailed,
  agentRunTimelineLoadFailed,
];
