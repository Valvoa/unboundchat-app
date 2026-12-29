// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const modelSettingsSaveFailed = LogEvent(
  LogSubsystem.model,
  'settings_save',
  LogOutcome.failed,
  category: LogCategory.model,
);

const modelSettingsValidationBlocked = LogEvent(
  LogSubsystem.model,
  'settings_validation',
  LogOutcome.blocked,
  category: LogCategory.model,
);

const modelCapabilityOverridesSaveStarted = LogEvent(
  LogSubsystem.model,
  'capability_overrides_save',
  LogOutcome.started,
  category: LogCategory.model,
);

const modelCapabilityOverridesSaveOk = LogEvent(
  LogSubsystem.model,
  'capability_overrides_save',
  LogOutcome.ok,
  category: LogCategory.model,
);

const modelPresetSaveFailed = LogEvent(
  LogSubsystem.model,
  'preset_save',
  LogOutcome.failed,
  category: LogCategory.model,
);
const modelSelfHostedEndpointListLoadFailed = LogEvent(
  LogSubsystem.model,
  'self_hosted_endpoint_list_load',
  LogOutcome.failed,
  category: LogCategory.model,
);
const modelListLoadFailed = LogEvent(
  LogSubsystem.model,
  'list_load',
  LogOutcome.failed,
  category: LogCategory.model,
);
const modelSelfHostedEndpointTestFailed = LogEvent(
  LogSubsystem.model,
  'self_hosted_endpoint_test',
  LogOutcome.failed,
  category: LogCategory.model,
);
const modelSelfHostedEndpointSaveFailed = LogEvent(
  LogSubsystem.model,
  'self_hosted_endpoint_save',
  LogOutcome.failed,
  category: LogCategory.model,
);
const modelSettingsLoadDegraded = LogEvent(
  LogSubsystem.model,
  'settings_load',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const modelCatalogProviderObserved = LogEvent(
  LogSubsystem.model,
  'catalog_provider',
  LogOutcome.observed,
  category: LogCategory.general,
);
const modelCatalogProviderDegraded = LogEvent(
  LogSubsystem.model,
  'catalog_provider',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const modelCatalogProviderFailed = LogEvent(
  LogSubsystem.model,
  'catalog_provider',
  LogOutcome.failed,
  category: LogCategory.general,
);
const modelCatalogProviderTimedOut = LogEvent(
  LogSubsystem.model,
  'catalog_provider',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const modelCatalogLoadObserved = LogEvent(
  LogSubsystem.model,
  'catalog_load',
  LogOutcome.observed,
  category: LogCategory.general,
);
const modelZdrFilterTrace = LogEvent(
  LogSubsystem.model,
  'zdr_filter',
  LogOutcome.trace,
  category: LogCategory.general,
);
const modelSelectionResolutionTrace = LogEvent(
  LogSubsystem.model,
  'selection_resolution',
  LogOutcome.trace,
  category: LogCategory.general,
);
const modelSelectionResolutionObserved = LogEvent(
  LogSubsystem.model,
  'selection_resolution',
  LogOutcome.observed,
  category: LogCategory.general,
);
const modelSelectionResolutionDegraded = LogEvent(
  LogSubsystem.model,
  'selection_resolution',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const modelLastUsedLoadDegraded = LogEvent(
  LogSubsystem.model,
  'last_used_load',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const modelRecentLoadDegraded = LogEvent(
  LogSubsystem.model,
  'recent_load',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const modelFavoritesLoadDegraded = LogEvent(
  LogSubsystem.model,
  'favorites_load',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const modelSelfHostedEndpointLoadTrace = LogEvent(
  LogSubsystem.model,
  'self_hosted_endpoint_load',
  LogOutcome.trace,
  category: LogCategory.general,
);
const modelSelfHostedEndpointLoadFailed = LogEvent(
  LogSubsystem.model,
  'self_hosted_endpoint_load',
  LogOutcome.failed,
  category: LogCategory.general,
);
const modelSelfHostedEndpointAddOk = LogEvent(
  LogSubsystem.model,
  'self_hosted_endpoint_add',
  LogOutcome.ok,
  category: LogCategory.general,
);
const modelSelfHostedEndpointUpdateDegraded = LogEvent(
  LogSubsystem.model,
  'self_hosted_endpoint_update',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const modelSelfHostedEndpointUpdateOk = LogEvent(
  LogSubsystem.model,
  'self_hosted_endpoint_update',
  LogOutcome.ok,
  category: LogCategory.general,
);
const modelSelfHostedEndpointDeleteOk = LogEvent(
  LogSubsystem.model,
  'self_hosted_endpoint_delete',
  LogOutcome.ok,
  category: LogCategory.general,
);
const modelSelfHostedEndpointToggleTrace = LogEvent(
  LogSubsystem.model,
  'self_hosted_endpoint_toggle',
  LogOutcome.trace,
  category: LogCategory.general,
);
const modelCatalogRefreshFailed = LogEvent(
  LogSubsystem.model,
  'catalog_refresh',
  LogOutcome.failed,
  category: LogCategory.general,
);

/// Persisted model presets could not be decoded.
const modelPresetsLoadDegraded = LogEvent(
  LogSubsystem.model,
  'presets_load',
  LogOutcome.degraded,
  category: LogCategory.model,
);

/// Deleting a self-hosted endpoint credential did not complete.
const modelSelfHostedEndpointCredentialDeleteDegraded = LogEvent(
  LogSubsystem.model,
  'self_hosted_endpoint_credential_delete',
  LogOutcome.degraded,
  category: LogCategory.model,
);

/// One model's capability flags and the source that won each.
const modelCapabilityResolutionTrace = LogEvent(
  LogSubsystem.model,
  'capability_resolution',
  LogOutcome.trace,
  category: LogCategory.model,
);

/// Per-provider summary of which sources decided capabilities.
const modelCapabilityResolutionObserved = LogEvent(
  LogSubsystem.model,
  'capability_resolution',
  LogOutcome.observed,
  category: LogCategory.model,
);

/// A provider rejected an input capability; it is learned as off.
const modelCapabilityRejectionObserved = LogEvent(
  LogSubsystem.model,
  'capability_rejection',
  LogOutcome.observed,
  category: LogCategory.model,
);

/// A provider error body could not be read for capability classification.
const modelCapabilityRejectionDegraded = LogEvent(
  LogSubsystem.model,
  'capability_rejection',
  LogOutcome.degraded,
  category: LogCategory.model,
);

/// The user changed a model's capability overrides.
const modelCapabilityOverrideObserved = LogEvent(
  LogSubsystem.model,
  'capability_override',
  LogOutcome.observed,
  category: LogCategory.model,
);

/// Persisted capability overrides could not be read.
const modelCapabilityOverridesLoadDegraded = LogEvent(
  LogSubsystem.model,
  'capability_overrides_load',
  LogOutcome.degraded,
  category: LogCategory.model,
);

/// Capability overrides could not be persisted.
const modelCapabilityOverridesSaveDegraded = LogEvent(
  LogSubsystem.model,
  'capability_overrides_save',
  LogOutcome.degraded,
  category: LogCategory.model,
);

const modelEngineCatalogLoadFailed = LogEvent(
  LogSubsystem.model,
  'engine_catalog_load',
  LogOutcome.failed,
  category: LogCategory.model,
);

const modelQuotaNoticeLoadFailed = LogEvent(
  LogSubsystem.model,
  'quota_notice_load',
  LogOutcome.failed,
  category: LogCategory.model,
);

const modelCapabilityStreamDegraded = LogEvent(
  LogSubsystem.model,
  'capability_stream',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const modelCapabilityStreamTimedOut = LogEvent(
  LogSubsystem.model,
  'capability_stream',
  LogOutcome.timedOut,
  category: LogCategory.general,
);

const modelSpeechTransportDegraded = LogEvent(
  LogSubsystem.model,
  'speech_transport',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const modelSpeechTransportTimedOut = LogEvent(
  LogSubsystem.model,
  'speech_transport',
  LogOutcome.timedOut,
  category: LogCategory.general,
);

const modelEngineCatalogLoadStarted = LogEvent(
  LogSubsystem.model,
  'engine_catalog_load',
  LogOutcome.started,
  category: LogCategory.model,
);
const modelEngineCatalogLoadCancelled = LogEvent(
  LogSubsystem.model,
  'engine_catalog_load',
  LogOutcome.cancelled,
  category: LogCategory.model,
);
const modelEngineCatalogLoadOk = LogEvent(
  LogSubsystem.model,
  'engine_catalog_load',
  LogOutcome.ok,
  category: LogCategory.model,
);
const modelEngineCatalogLoadTimedOut = LogEvent(
  LogSubsystem.model,
  'engine_catalog_load',
  LogOutcome.timedOut,
  category: LogCategory.model,
);
const modelAgentSelectionStarted = LogEvent(
  LogSubsystem.model,
  'agent_selection',
  LogOutcome.started,
  category: LogCategory.model,
);
const modelAgentSelectionOk = LogEvent(
  LogSubsystem.model,
  'agent_selection',
  LogOutcome.ok,
  category: LogCategory.model,
);
const modelAgentSelectionBlocked = LogEvent(
  LogSubsystem.model,
  'agent_selection',
  LogOutcome.blocked,
  category: LogCategory.model,
);
const modelAgentSelectionFailed = LogEvent(
  LogSubsystem.model,
  'agent_selection',
  LogOutcome.failed,
  category: LogCategory.model,
);

const modelPickerLoadStarted = LogEvent(
  LogSubsystem.model,
  'picker_load',
  LogOutcome.started,
  category: LogCategory.model,
);
const modelPickerLoadBlocked = LogEvent(
  LogSubsystem.model,
  'picker_load',
  LogOutcome.blocked,
  category: LogCategory.model,
);
const modelPickerLoadOk = LogEvent(
  LogSubsystem.model,
  'picker_load',
  LogOutcome.ok,
  category: LogCategory.model,
);

const modelPickerFilterObserved = LogEvent(
  LogSubsystem.model,
  'picker_filter',
  LogOutcome.observed,
  category: LogCategory.model,
);

const modelEngineCatalogLoadDegraded = LogEvent(
  LogSubsystem.model,
  'engine_catalog_load',
  LogOutcome.degraded,
  category: LogCategory.model,
);

const modelAgentRenameStarted = LogEvent(
  LogSubsystem.model,
  'agent_rename',
  LogOutcome.started,
  category: LogCategory.model,
);

const modelAgentRenameOk = LogEvent(
  LogSubsystem.model,
  'agent_rename',
  LogOutcome.ok,
  category: LogCategory.model,
);

const modelAgentRenameFailed = LogEvent(
  LogSubsystem.model,
  'agent_rename',
  LogOutcome.failed,
  category: LogCategory.model,
);

const modelAgentRenameCancelled = LogEvent(
  LogSubsystem.model,
  'agent_rename',
  LogOutcome.cancelled,
  category: LogCategory.model,
);

const modelAgentPrefsStarted = LogEvent(
  LogSubsystem.model,
  'agent_preferences',
  LogOutcome.started,
  category: LogCategory.model,
);

const modelAgentPrefsOk = LogEvent(
  LogSubsystem.model,
  'agent_preferences',
  LogOutcome.ok,
  category: LogCategory.model,
);

const modelAgentPrefsFailed = LogEvent(
  LogSubsystem.model,
  'agent_preferences',
  LogOutcome.failed,
  category: LogCategory.model,
);

const modelAgentPrefsTimedOut = LogEvent(
  LogSubsystem.model,
  'agent_preferences',
  LogOutcome.timedOut,
  category: LogCategory.model,
);

const modelRecentLoadStarted = LogEvent(
  LogSubsystem.model,
  'recent_load',
  LogOutcome.started,
  category: LogCategory.model,
);

const modelRecentLoadOk = LogEvent(
  LogSubsystem.model,
  'recent_load',
  LogOutcome.ok,
  category: LogCategory.model,
);

const modelRefusalRefreshStarted = LogEvent(
  LogSubsystem.model,
  'refusal_refresh',
  LogOutcome.started,
  category: LogCategory.model,
);

const modelRefusalRefreshOk = LogEvent(
  LogSubsystem.model,
  'refusal_refresh',
  LogOutcome.ok,
  category: LogCategory.model,
);

const modelRefusalRefreshFailed = LogEvent(
  LogSubsystem.model,
  'refusal_refresh',
  LogOutcome.failed,
  category: LogCategory.model,
);

const modelRefusalRefreshTimedOut = LogEvent(
  LogSubsystem.model,
  'refusal_refresh',
  LogOutcome.timedOut,
  category: LogCategory.model,
);

const modelRefusalRefreshCancelled = LogEvent(
  LogSubsystem.model,
  'refusal_refresh',
  LogOutcome.cancelled,
  category: LogCategory.model,
);

/// Every event declared in this library.
const modelEvents = <LogEvent>[
  modelRefusalRefreshStarted,
  modelRefusalRefreshOk,
  modelRefusalRefreshFailed,
  modelRefusalRefreshTimedOut,
  modelRefusalRefreshCancelled,

  modelAgentRenameStarted,
  modelAgentRenameOk,
  modelAgentRenameFailed,
  modelAgentRenameCancelled,
  modelRecentLoadStarted,
  modelRecentLoadOk,

  modelAgentPrefsStarted,
  modelAgentPrefsOk,
  modelAgentPrefsFailed,
  modelAgentPrefsTimedOut,

  modelEngineCatalogLoadDegraded,
  modelPickerFilterObserved,
  modelPickerLoadStarted,
  modelPickerLoadOk,
  modelPickerLoadBlocked,
  modelEngineCatalogLoadStarted,
  modelEngineCatalogLoadCancelled,
  modelEngineCatalogLoadOk,
  modelEngineCatalogLoadTimedOut,
  modelAgentSelectionStarted,
  modelAgentSelectionOk,
  modelAgentSelectionBlocked,
  modelAgentSelectionFailed,

  modelSpeechTransportDegraded,
  modelSpeechTransportTimedOut,
  modelCapabilityStreamDegraded,
  modelCapabilityStreamTimedOut,
  modelSettingsSaveFailed,
  modelSettingsValidationBlocked,
  modelCapabilityOverridesSaveStarted,
  modelCapabilityOverridesSaveOk,
  modelPresetSaveFailed,
  modelSelfHostedEndpointListLoadFailed,
  modelListLoadFailed,
  modelSelfHostedEndpointTestFailed,
  modelSelfHostedEndpointSaveFailed,
  modelSettingsLoadDegraded,
  modelCatalogProviderObserved,
  modelCatalogProviderDegraded,
  modelCatalogProviderFailed,
  modelCatalogProviderTimedOut,
  modelCatalogLoadObserved,
  modelZdrFilterTrace,
  modelSelectionResolutionTrace,
  modelSelectionResolutionObserved,
  modelSelectionResolutionDegraded,
  modelLastUsedLoadDegraded,
  modelRecentLoadDegraded,
  modelFavoritesLoadDegraded,
  modelSelfHostedEndpointLoadTrace,
  modelSelfHostedEndpointLoadFailed,
  modelSelfHostedEndpointAddOk,
  modelSelfHostedEndpointUpdateDegraded,
  modelSelfHostedEndpointUpdateOk,
  modelSelfHostedEndpointDeleteOk,
  modelSelfHostedEndpointToggleTrace,
  modelCatalogRefreshFailed,
  modelPresetsLoadDegraded,
  modelSelfHostedEndpointCredentialDeleteDegraded,
  modelCapabilityResolutionTrace,
  modelCapabilityResolutionObserved,
  modelCapabilityRejectionObserved,
  modelCapabilityRejectionDegraded,
  modelCapabilityOverrideObserved,
  modelCapabilityOverridesLoadDegraded,
  modelCapabilityOverridesSaveDegraded,
  modelEngineCatalogLoadFailed,
  modelQuotaNoticeLoadFailed,
];
