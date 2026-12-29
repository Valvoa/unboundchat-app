// SPDX-License-Identifier: MIT
import '../notifications/notification_content_settings.dart';
import 'task_reminder_binding.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Locale;

import '../../l10n/app_localizations.dart';

import 'package:crypto/crypto.dart' show sha256;
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image/image.dart' as image;

import '../../core/database/database.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/identity_pinned_reader.dart';
import '../../core/database/tables.dart';
import '../../core/errors/exceptions.dart';
import '../privacy/ai_transfer_client_admission.dart';
import '../../core/utils/sensitive_data_redactor.dart';
import '../../features/agent/data/repositories/agent_run_repository.dart';
import '../../features/agent/data/repositories/agent_workspace_repository.dart';
import '../../features/agent/domain/agent_agenda_summary.dart';
import '../../features/agent/domain/agent_calendar_availability.dart';
import '../../features/agent/domain/agent_calendar_event_draft.dart';
import '../../features/agent/domain/agent_calendar_event_provider_action.dart';
import '../../features/agent/domain/agent_capability.dart';
import '../../features/agent/domain/agent_capability_audit.dart';
import '../../features/agent/domain/agent_connector_auth_recovery.dart';
import '../../features/agent/domain/agent_email_draft.dart';
import '../../features/agent/domain/agent_email_draft_provider_action.dart';
import '../../features/agent/domain/agent_email_follow_up_suggestions.dart';
import '../../features/agent/domain/agent_external_action_draft.dart';
import '../../features/agent/domain/agent_failure_taxonomy.dart';
import '../../features/agent/domain/agent_permission.dart';
import '../../features/agent/domain/agent_private_context.dart';
import '../../features/connectors/data/content/connector_content_fetch_models.dart';
import '../../features/connectors/data/content/connector_content_fetch_service.dart';
import '../../features/connectors/data/google/google_contact_recipient_resolver.dart';
import '../../features/connectors/data/google/google_connector_calendar_read_client.dart';
import '../../features/connectors/data/google/google_connector_contacts_search_client.dart';
import '../../features/connectors/data/google/google_connector_calendar_write_client.dart';
import '../../features/connectors/data/google/google_connector_drive_write_client.dart';
import '../../features/connectors/data/google/google_connector_gmail_draft_client.dart';
import '../../features/connectors/data/google/google_connector_gmail_search_client.dart';
import '../../features/connectors/data/google/google_connector_gmail_message.dart';
import '../../features/connectors/data/google/google_connector_gmail_send_client.dart';
import '../../features/connectors/data/repositories/connector_metadata_repository.dart';
import '../../features/connectors/data/repositories/connector_repository.dart'
    show connectorRepositoryProvider;
import '../../features/connectors/data/sync/connector_metadata_item_upserter.dart';
import '../../features/connectors/data/sync/connector_metadata_sync_models.dart';
import '../../features/connectors/data/mcp_server_repository.dart';
import '../mcp/mcp_http_client.dart';
import '../../features/connectors/domain/models/connector_models.dart';
import '../../features/connectors/domain/repositories/connector_repository.dart'
    as connector_domain;
import '../../features/models/data/repositories/model_repository.dart';
import '../../features/projects/data/repositories/project_repository.dart';
import '../../features/workspace/data/workspace_providers.dart';
import 'runtime/contracts/run_context_registry.dart';
import 'trace/agent_fault_classifier.dart';
import 'trace/agent_tool_fault.dart';
import '../../features/ssh/data/ssh_authority_service.dart';
import '../../features/ssh/data/ssh_control_service.dart';
import '../../shared/providers/app_localizations_provider.dart';
import '../document/agent_document_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../logging/log_events/agent_tool_argument_events.dart';
import '../cost/generation_cost_recorder.dart';
import '../api/openrouter_service.dart';
import '../helpers/helper_model_notifier.dart';
import 'agent_permission_service.dart';
import 'agent_reminder_service.dart';
import 'agent_run_notification_settings.dart';
import 'agent_json_schema_validator.dart';
import 'agent_table_profile.dart';
import 'agent_table_transform.dart';
import 'browser/agent_browser_v2_capabilities.dart';
import 'browser/agent_browser_session_service.dart';
import 'ocr/agent_ocr_capabilities.dart';
import 'ocr/agent_ocr_engine.dart';
import 'runtime/tools/runtime_v2_executors.dart';

import 'capabilities/src/content_artifact_helpers.dart';
import 'capabilities/src/connector_action_helpers.dart';
import 'capabilities/src/connector_read_import_helpers.dart';
import 'capabilities/src/workspace_capability.dart';
part 'capabilities/ask_user_capabilities.dart';
part 'capabilities/workspace_file_capabilities.dart';
part 'capabilities/workspace_document_capabilities.dart';
part 'capabilities/workspace_table_capabilities.dart';
part 'capabilities/artifact_capabilities.dart';
part 'capabilities/draft_capabilities.dart';
part 'capabilities/project_capabilities.dart';
part 'capabilities/connector_metadata_capabilities.dart';
part 'capabilities/connector_calendar_action_capabilities.dart';
part 'capabilities/connector_content_drive_capabilities.dart';
part 'capabilities/connector_gmail_action_capabilities.dart';
part 'capabilities/ssh_capabilities.dart';
part 'capabilities/reminder_capabilities.dart';
part 'capabilities/media_capabilities.dart';
part 'capabilities/mcp_capabilities.dart';

final agentCapabilityKernelProvider = Provider<AgentCapabilityKernel>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  final liveRef = ref.read(identityPinnedReaderProvider(identity));
  final runRepository = ref.watch(agentRunRepositoryProvider);
  final permissionService = ref.watch(agentPermissionServiceProvider);
  final workspaceRepository = ref.watch(agentWorkspaceRepositoryProvider);
  final projectRepository = ref.watch(projectRepositoryProvider);
  final connectorContentFetchService = ref.watch(
    connectorContentFetchServiceProvider,
  );
  final connectorMetadataRepository = ref.watch(
    connectorMetadataRepositoryProvider,
  );
  final connectorMetadataItemUpserter = ref.watch(
    connectorMetadataItemUpserterProvider,
  );
  final connectorRepository = ref.watch(connectorRepositoryProvider);
  final mcpRepository = ref.watch(mcpServerRepositoryProvider);
  final driveWriteClient = ref.watch(googleDriveWriteClientProvider);
  final calendarReadClient = ref.watch(googleCalendarReadClientProvider);
  final calendarWriteClient = ref.watch(googleCalendarWriteClientProvider);
  final gmailSearchClient = ref.watch(googleGmailSearchClientProvider);
  final contactRecipientResolver = ref.watch(
    googleContactRecipientResolverProvider,
  );
  final gmailDraftCreateClient = ref.watch(
    googleGmailDraftCreateClientProvider,
  );
  final gmailSendClient = ref.watch(googleGmailSendClientProvider);
  final browserSessionService = ref.watch(agentBrowserSessionServiceProvider);
  const documentService = AgentDocumentService();
  // Service availability can change after login or quota refresh. Tool calls
  // read it when invoked; watching it would replace the whole runtime graph.
  // During a refresh they wait for the new client. The reader rechecks the
  // account after the wait, so a client that loads after a switch is refused.
  Future<OpenRouterService?> currentOpenRouterService() =>
      liveRef.readFuture(asyncOpenRouterServiceProvider);

  final ocrEngine = OpenRouterAgentOcrEngine(
    null,
    serviceResolver: currentOpenRouterService,
    costRecorder: liveRef.read(generationCostRecorderProvider),
  );
  final reminderService = AgentReminderService(
    channelName: () => liveRef
        .read(appLocalizationsProvider)
        .agentPermissionCategoryDeviceNotification,
    channelDescription: () => liveRef
        .read(appLocalizationsProvider)
        .agentPermissionDescriptionDeviceNotification,
    owner: () =>
        TaskReminderBinding.ownerFor(liveRef.read(localDataIdentityProvider)),
    contentVisibility: () =>
        liveRef.read(notificationContentVisibilityProvider.notifier).current(),
    genericCopy: () => (
      title: liveRef.read(appLocalizationsProvider).notificationGenericTitle,
      body: liveRef.read(appLocalizationsProvider).notificationGenericBody,
    ),
    enabled: () => liveRef.read(agentRunNotificationsEnabledProvider),
  );
  final costRecorder = liveRef.read(generationCostRecorderProvider);
  // Helper settings and the model catalog are values, not account ownership.
  // Their tools resolve the latest value for each call.
  String? currentAudioModelKey() =>
      liveRef.read(helperModelSettingsProvider).audioPlaybackModelKey;
  List<UnifiedModel> currentModels() => liveRef.read(allModelsProvider);

  return AgentCapabilityKernel(
    [
      for (final action in McpCapabilityAction.values)
        AgentMcpCapability(action, mcpRepository, permissionService),
      AgentAskUserCapability(runRepository),
      for (final action in SshCapabilityAction.values)
        AgentSshCapability(
          action,
          () => liveRef.read(sshAuthorityServiceProvider),
          () => liveRef.read(sshControlServiceProvider),
          workspaceRepository,
          runRepository,
        ),
      AgentListWorkspaceFilesCapability(workspaceRepository),
      AgentReadWorkspaceFileCapability(workspaceRepository),
      AgentEditWorkspaceFileCapability(workspaceRepository),
      AgentViewWorkspaceImageCapability(workspaceRepository),
      AgentGenerateImageCapability(
        workspaceRepository,
        null,
        costRecorder,
        const [],
        serviceResolver: currentOpenRouterService,
        modelsResolver: currentModels,
      ),
      AgentTextToSpeechCapability(
        workspaceRepository,
        null,
        costRecorder,
        null,
        serviceResolver: currentOpenRouterService,
        audioModelKeyResolver: currentAudioModelKey,
        modelsResolver: currentModels,
      ),
      AgentRenameWorkspaceFileCapability(workspaceRepository),
      AgentCopyWorkspaceFileCapability(workspaceRepository),
      AgentMoveWorkspaceFileCapability(workspaceRepository),
      AgentExtractDocumentCapability(workspaceRepository),
      AgentWorkspaceExtractOcrCapability(workspaceRepository, ocrEngine),
      AgentWorkspaceAnnotateUiScreenshotCapability(
        workspaceRepository,
        ocrEngine,
      ),
      AgentSummarizeDocumentCapability(workspaceRepository),
      AgentParseCsvCapability(workspaceRepository),
      AgentProfileTableCapability(workspaceRepository),
      AgentQueryTableCapability(workspaceRepository, documentService),
      AgentTransformTableCapability(workspaceRepository, documentService),
      AgentParseJsonCapability(workspaceRepository),
      AgentCreateArtifactCapability(workspaceRepository),
      AgentWriteMarkdownArtifactCapability(workspaceRepository),
      AgentWriteTextArtifactCapability(workspaceRepository),
      AgentWriteJsonArtifactCapability(workspaceRepository),
      AgentWriteCsvArtifactCapability(workspaceRepository),
      AgentWriteDocxArtifactCapability(workspaceRepository, documentService),
      AgentWriteXlsxArtifactCapability(workspaceRepository, documentService),
      AgentWritePptxArtifactCapability(workspaceRepository, documentService),
      AgentWritePdfArtifactCapability(workspaceRepository, documentService),
      AgentWriteNoteCapability(workspaceRepository),
      AgentCreateEmailDraftCapability(workspaceRepository),
      AgentCreateCalendarEventDraftCapability(workspaceRepository),
      AgentCreateAgendaSummaryCapability(workspaceRepository),
      AgentCreateEmailFollowUpSuggestionsCapability(workspaceRepository),
      AgentListProjectFilesCapability(projectRepository),
      AgentReadProjectFileCapability(projectRepository),
      AgentEditProjectFileCapability(projectRepository),
      AgentViewProjectImageCapability(projectRepository),
      AgentProjectExtractOcrCapability(
        projectRepository,
        ocrEngine,
        workspaceFiles: () => liveRef.readFuture(workspaceFileStoreProvider),
        contexts: ref.watch(runtimeRunContextRegistryProvider),
      ),
      AgentProjectAnnotateUiScreenshotCapability(
        projectRepository,
        ocrEngine,
        workspaceFiles: () => liveRef.readFuture(workspaceFileStoreProvider),
        contexts: ref.watch(runtimeRunContextRegistryProvider),
      ),
      AgentWriteProjectTextFileCapability(projectRepository),
      AgentCopyProjectFileCapability(projectRepository),
      AgentProjectDocumentOutlineCapability(projectRepository, documentService),
      AgentProjectRewriteDocumentSectionCapability(
        projectRepository,
        documentService,
      ),
      AgentProjectCompareDocumentVersionsCapability(
        projectRepository,
        documentService,
      ),
      AgentRenameProjectFileCapability(projectRepository),
      AgentMoveProjectFileCapability(projectRepository),
      AgentDeleteProjectFileCapability(runRepository, projectRepository),
      AgentExecuteProjectFileDeleteCapability(runRepository, projectRepository),
      AgentSearchDriveMetadataCapability(connectorRepository),
      AgentListGmailInboxCapability(
        connectorRepository,
        connectorMetadataRepository,
      ),
      AgentSearchGmailCapability(
        metadataRepository: connectorMetadataRepository,
        metadataItemUpserter: connectorMetadataItemUpserter,
        gmailSearchClient: gmailSearchClient,
      ),
      AgentResolveContactRecipientsCapability(contactRecipientResolver),
      AgentListCalendarEventsCapability(
        metadataRepository: connectorMetadataRepository,
        metadataItemUpserter: connectorMetadataItemUpserter,
        calendarReadClient: calendarReadClient,
      ),
      AgentFindCalendarAvailabilityCapability(
        metadataRepository: connectorMetadataRepository,
        calendarReadClient: calendarReadClient,
      ),
      AgentDraftCalendarEventCreateCapability(
        runRepository,
        workspaceRepository,
        connectorMetadataRepository,
      ),
      AgentExecuteCalendarEventCreateCapability(
        runRepository,
        workspaceRepository,
        connectorMetadataRepository,
        calendarWriteClient,
      ),
      AgentDraftCalendarEventUpdateCapability(
        runRepository,
        workspaceRepository,
        connectorMetadataRepository,
      ),
      AgentExecuteCalendarEventUpdateCapability(
        runRepository,
        workspaceRepository,
        connectorMetadataRepository,
        calendarWriteClient,
      ),
      AgentDraftCalendarEventDeleteCapability(
        runRepository,
        connectorMetadataRepository,
      ),
      AgentExecuteCalendarEventDeleteCapability(
        runRepository,
        connectorMetadataRepository,
        calendarWriteClient,
      ),
      AgentFetchConnectorContentCapability(connectorContentFetchService),
      AgentImportDriveFileToWorkspaceCapability(
        connectorContentFetchService,
        workspaceRepository,
      ),
      AgentImportDriveFileToProjectCapability(
        connectorContentFetchService,
        projectRepository,
      ),
      AgentDraftDriveUploadCapability(
        runRepository,
        workspaceRepository,
        driveWriteClient,
      ),
      AgentExecuteDriveUploadCapability(
        runRepository,
        workspaceRepository,
        driveWriteClient,
      ),
      AgentDraftDriveShareCapability(runRepository, driveWriteClient),
      AgentExecuteDriveShareCapability(runRepository, driveWriteClient),
      AgentDraftDriveMoveCapability(runRepository, driveWriteClient),
      AgentExecuteDriveMoveCapability(runRepository, driveWriteClient),
      AgentDraftDriveDeleteCapability(runRepository, driveWriteClient),
      AgentExecuteDriveDeleteCapability(runRepository, driveWriteClient),
      AgentDraftGmailDraftCreateCapability(
        runRepository,
        workspaceRepository,
        gmailDraftCreateClient,
      ),
      AgentExecuteGmailDraftCreateCapability(
        runRepository,
        workspaceRepository,
        gmailDraftCreateClient,
      ),
      AgentDraftGmailSendCapability(
        runRepository,
        workspaceRepository,
        gmailSendClient,
      ),
      AgentExecuteGmailSendCapability(
        runRepository,
        workspaceRepository,
        gmailSendClient,
      ),
      for (final name in browserV2ToolNames)
        AgentBrowserV2Capability(
          name,
          browserSessionService,
          runRepository,
          permissionService,
        ),
      AgentCurrentTimeCapability(),
      AgentScheduleReminderCapability(reminderService),
      AgentListRemindersCapability(reminderService),
      AgentCancelReminderCapability(reminderService),
      AgentNotifyCapability(reminderService),
      ...buildRuntimeV2Executors(ref, liveRef: liveRef),
    ],
    runRepository: runRepository,
    permissionService: permissionService,
    localizations: () => liveRef.read(appLocalizationsProvider),
  );
});

/// Dispatches registered agent capabilities after enforcing tier and permission rules.
class AgentCapabilityKernel {
  AgentCapabilityKernel(
    List<AgentCapabilityExecutor> executors, {
    required AgentRunRepository runRepository,
    required AgentPermissionService permissionService,
    AppLocalizations Function()? localizations,
  }) : _localizations =
           localizations ?? (() => lookupAppLocalizations(const Locale('en'))),
       _runRepository = runRepository,
       _permissionService = permissionService,
       _executors = {
         for (final executor in executors) executor.definition.name: executor,
       } {
    _validateChatTierPermissionsSafe();
  }

  /// Tier/permission invariant: every chat-tier (or shared `both`) capability
  /// must only require permission categories that are allowed by default (see
  /// [AgentPermissionCategoryJson.allowsByDefault]). A mis-tiered capability
  /// that needed an ask-first category could otherwise stall a normal chat
  /// turn on a confirmation prompt the chat UI never surfaces.
  ///
  /// This is a runtime validation rather than an assertion: release builds
  /// must fail closed on an unsafe registry too.
  void _validateChatTierPermissionsSafe() {
    for (final executor in _executors.values) {
      final definition = executor.definition;
      if (definition.tier == AgentCapabilityTier.agent) continue;
      for (final category in definition.requiredPermissionCategories) {
        if (!category.allowsByDefault) {
          throw StateError(
            'Chat-tier capability "${definition.name}" requires permission '
            'category "${category.jsonName}", which is not allowed by default '
            'and would stall a chat turn on a confirmation prompt.',
          );
        }
      }
    }
  }

  final AppLocalizations Function() _localizations;
  final Map<String, AgentCapabilityExecutor> _executors;
  final AgentRunRepository _runRepository;
  final AgentPermissionService _permissionService;
  final _logger = AppLogger.instance;

  List<AgentCapabilityDefinition> get definitions =>
      _executors.values.map((e) => e.definition).toList(growable: false);

  List<Map<String, dynamic>> get toolDefinitions =>
      definitions.map((d) => d.toToolJson()).toList(growable: false);

  /// Definitions whose [AgentCapabilityDefinition.tier] serves [tier] — i.e.
  /// an exact tier match or [AgentCapabilityTier.both]. Lets callers advertise
  /// only the tools appropriate for the current runtime (agentic run vs normal
  /// chat) from the single shared kernel.
  List<AgentCapabilityDefinition> definitionsForTier(AgentCapabilityTier tier) {
    return definitions
        .where((d) => d.tier == tier || d.tier == AgentCapabilityTier.both)
        .toList(growable: false);
  }

  /// Tier-filtered OpenAI function-tool JSON, mirroring [toolDefinitions] but
  /// scoped to [tier] (plus [AgentCapabilityTier.both]).
  List<Map<String, dynamic>> toolDefinitionsForTier(AgentCapabilityTier tier) {
    return definitionsForTier(
      tier,
    ).map((d) => d.toToolJson()).toList(growable: false);
  }

  /// Capability names advertised for [tier] (plus [AgentCapabilityTier.both]).
  List<String> capabilityNamesForTier(AgentCapabilityTier tier) {
    return definitionsForTier(tier).map((d) => d.name).toList(growable: false);
  }

  /// Immutable authority snapshot containing every capability this kernel may
  /// advertise to [tier]. Per-run agent callers use a narrower snapshot.
  AgentCapabilityExecutionScope executionScopeForTier(
    AgentCapabilityTier tier,
  ) {
    return AgentCapabilityExecutionScope(
      runtimeTier: tier,
      advertisedCapabilityNames: capabilityNamesForTier(tier),
    );
  }

  /// Non-mutating external-action draft guard lookup. Kept as the public
  /// verification API (covered by kernel tests); executors use the atomic
  /// consume path in [_consumeConfirmedDraft] instead.
  Future<AgentExternalActionDraftGuardResult> verifyExternalActionDraft({
    required AgentRun run,
    required String draftId,
    required String confirmationToken,
    required AgentExternalActionType actionType,
    required String provider,
    String? requiredOperationBindingHash,
    DateTime? now,
  }) async {
    final result = await _runRepository.lookupConfirmedExternalActionDraft(
      runId: run.id,
      draftId: draftId,
      confirmationToken: confirmationToken,
      actionType: actionType,
      provider: provider,
      requiredOperationBindingHash: requiredOperationBindingHash,
      now: now,
    );
    _logger.event(
      LogEvents.agentExternalActionGuardObserved,
      fields: {
        'action': LogValue.token(actionType.jsonName),
        'status': LogValue.name(result.status),
        'bindingRequired': LogValue.flag(requiredOperationBindingHash != null),
      },
    );
    return result;
  }

  /// Attaches the unified failure taxonomy to failed capability results so
  /// run steps and recovery UI can categorize any failure consistently.
  /// Classification prefers the machine `error_type` token and falls back
  /// to bounded message heuristics for token-less failures.
  AgentCapabilityResult _withFailureClassification(
    AgentCapabilityResult result,
  ) {
    if (!result.hasError ||
        result.data.containsKey(agentFailureCategoryResultKey)) {
      return result;
    }
    final category =
        AgentFaultClassifier.tokenCode(result.data['error_type']) ==
            AppErrorCode.agentBrowserHostBlockedOrUnresolved
        ? AgentFailureCategory.permissionDenied
        : classifyAgentFailureToken(result.data['error_type']) ??
              classifyAgentFailureMessage(result.error);
    if (category == null) return result;
    return AgentCapabilityResult(
      data: {
        ...result.data,
        agentFailureCategoryResultKey: category.jsonName,
        if (!isUnsettledDispatch(result))
          agentFailureRecoveryActionResultKey: category.recoveryAction.jsonName,
      },
      error: result.error,
      imageAttachments: result.imageAttachments,
      admissionFailure: result.admissionFailure,
      faultCode: result.faultCode,
      faultStage: result.faultStage,
      errorCause: result.errorCause,
      errorOrigin: result.errorOrigin,
      policyDenied: result.policyDenied,
      unknownEffect: result.unknownEffect,
      attempt: result.attempt,
    );
  }

  bool _servesRuntimeTier(
    AgentCapabilityDefinition definition,
    AgentCapabilityTier runtimeTier,
  ) {
    return definition.tier == runtimeTier ||
        definition.tier == AgentCapabilityTier.both;
  }

  AgentCapabilityResult _executionScopeFailure(String errorType) {
    return AgentCapabilityResult(
      data: {
        'error': 'Capability is not available for this execution.',
        'error_type': errorType,
      },
      error: 'Capability is not available for this execution.',
    );
  }

  /// Returns a safe rejection when [capabilityName] is outside the caller's
  /// immutable execution authority, otherwise `null`.
  ///
  /// The orchestrator uses this before any progress or audit persistence; the
  /// kernel repeats it in [execute] so direct callers cannot bypass the
  /// boundary.
  AgentCapabilityResult? executionBoundaryRejection({
    required String capabilityName,
    required AgentCapabilityExecutionScope? executionScope,
  }) {
    if (executionScope == null) {
      return _executionScopeFailure(
        agentCapabilityExecutionScopeMissingErrorType,
      );
    }
    if (!executionScope.advertises(capabilityName)) {
      return _executionScopeFailure(agentCapabilityNotAdvertisedErrorType);
    }
    final definition = _executors[capabilityName]?.definition;
    if (definition == null) {
      return _executionScopeFailure(agentCapabilityNotAdvertisedErrorType);
    }
    if (!_servesRuntimeTier(definition, executionScope.runtimeTier)) {
      return _executionScopeFailure(agentCapabilityTierMismatchErrorType);
    }
    return null;
  }

  /// Records structured search sources before a later page-read permission check.
  Future<void> recordSearchSourceUrls({
    required int runId,
    required Iterable<String> urls,
    void Function()? requireCurrent,
  }) async {
    requireCurrent?.call();
    final observed = urls
        .take(200)
        .map(agentObservedUrlDigest)
        .whereType<String>();
    final digests = observed.toList();
    if (digests.isEmpty) return;
    await _runRepository.updateMetadata(
      id: runId,
      update: (metadata) {
        requireCurrent?.call();
        metadata[agentObservedUrlDigestsMetadataKey] =
            mergeAgentObservedUrlDigests(
              metadata[agentObservedUrlDigestsMetadataKey],
              digests,
            );
        return metadata;
      },
    );
  }

  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final clock = Stopwatch()..start();
    AgentCapabilityResult result;
    AgentCapabilityResult? unsettled;
    Object? persistenceError;
    try {
      result = await _execute(call, (value) => unsettled = value);
      // The terminal event below reports escaped storage failures; other
      // errors propagate to the turn owner.
    } catch (error) {
      final fault = AgentFaultClassifier.exception(
        error,
        origin: 'kernel.persistence',
      );
      if (fault.code != AgentFaultCode.storageFailed) rethrow;
      persistenceError = error;
      // Audit persistence can fail after an executor has already mutated data.
      // No successful audit or retry is implied when its settlement is lost.
      result = _withFault(
        AgentCapabilityResult(
          data: {'error_code': fault.code, 'outcome_unknown': true},
          error: _storageRecovery(fault),
        ),
        AgentFault(
          fault.code,
          fault.stage,
          fault.origin,
          fault.message,
          unknownEffect: true,
        ),
      );
    }
    // A failed step audit must not replace the warning about the action itself.
    result = unsettled ?? result;
    final terminalFault = AgentFaultClassifier.capability(result, call.name);
    if (terminalFault != null) {
      result = _withFault(result, terminalFault, attempt: result.attempt);
    }
    if (result.faultCode != null) {
      _logger.event(
        result.unknownEffect && result.faultStage == 'timeout'
            ? LogEvents.agentCapabilityExecutionTimedOut
            : result.faultStage == 'permission'
            ? LogEvents.agentCapabilityExecutionBlocked
            : result.faultCode == AgentFaultCode.cancelled
            ? LogEvents.agentCapabilityExecutionCancelled
            : LogEvents.agentCapabilityExecutionFailed,
        fields: {
          'name': LogValue.token(
            _executors[call.name]?.definition.name ??
                AgentToolLabel.unknown.value,
          ),
          'reason': LogValue.token(result.faultCode!),
          'errorCode': LogValue.errorCode(result.faultCode!),
          if (persistenceError case final error?)
            'errorRuntimeType': LogValue.errorType(error),
          'phase': LogValue.token(result.faultStage ?? 'result'),
          'origin': LogValue.token(result.errorOrigin ?? 'kernel.result'),
          'durationMs': LogValue.elapsed(clock.elapsed),
          'attempt': LogValue.count(result.attempt),
        },
      );
      AgentToolCapture.current?.kernelReported(
        AgentFaultClassifier.capability(result, call.name)!,
        durationMs: clock.elapsedMilliseconds,
        attempt: result.attempt,
      );
    }
    return result;
  }

  AgentCapabilityResult _withFault(
    AgentCapabilityResult result,
    AgentFault fault, {
    int? attempt,
  }) => AgentCapabilityResult(
    data: {
      ...result.data,
      if (fault.timedOut) 'outcome_unknown': true,
      if (fault.code == AgentFaultCode.storageFailed) ...{
        if (!isUnsettledDispatch(result)) 'hint': _storageRecovery(fault),
        if (AgentFaultClassifier.storageReason(fault.origin) == 'disk_full')
          'recovery_action': 'free_device_storage',
      },
    },
    error: result.error,
    imageAttachments: result.imageAttachments,
    admissionFailure: result.admissionFailure,
    faultCode: fault.code,
    faultStage: fault.stage.name,
    errorCause: fault.message,
    errorOrigin: fault.origin,
    policyDenied: fault.policyDenied,
    unknownEffect: fault.unknownEffect,
    attempt: attempt ?? result.attempt,
  );

  String _storageRecovery(AgentFault fault) {
    final strings = _localizations();
    return switch (AgentFaultClassifier.storageReason(fault.origin)) {
      'disk_full' => strings.backupFailureReasonStorage,
      'revision_conflict' ||
      'skill_revision_conflict' ||
      'source_changed' => strings.agentFailureRecoveryReloadAndRetry,
      'missing_path' => strings.agentFileOperationRecoveryMissingFile,
      'access_denied' => strings.agentFileOperationRecoveryPermissionDenied,
      'cache_unavailable' => strings.agentFailureRecoveryTryDifferentApproach,
      _ => strings.agentFailureRecoveryRetryLater,
    };
  }

  Future<AgentCapabilityResult> _execute(
    AgentCapabilityCall call,
    void Function(AgentCapabilityResult) onUnsettled,
  ) async {
    final boundaryRejection = executionBoundaryRejection(
      capabilityName: call.name,
      executionScope: call.executionScope,
    );
    if (boundaryRejection != null) {
      return _withFault(
        boundaryRejection,
        AgentFault(
          AgentFaultCode.permissionDenied,
          AgentFaultStage.permission,
          'kernel.execution_scope',
          boundaryRejection.error!,
          policyDenied: true,
        ),
      );
    }
    final executor = _executors[call.name]!;
    final definition = executor.definition;
    final argumentProblems = validateAgentArguments(
      definition.parameters,
      call.arguments,
    );
    if (argumentProblems.isNotEmpty) {
      ToolArgumentLogScope.rejected(
        toolName: call.name,
        arguments: call.arguments,
        schema: definition.parameters,
        code: 'invalid_arguments',
        logger: _logger,
      );
      final error = _boundedAgentToolError(argumentProblems.join('; '));
      return _withFault(
        AgentCapabilityResult(
          data: {
            'error_code': 'invalid_arguments',
            'hint': 'Fix the listed arguments and retry.',
            'problems': argumentProblems,
          },
          error: error,
        ),
        AgentFaultClassifier.arguments(argumentProblems),
      );
    }
    call.throwIfCancelled();
    var run = await _runRepository.getRun(call.run.id);
    call.throwIfCancelled();
    final draftId = sanitizeAgentExternalActionIdentifier(
      (call.arguments['draft_id'] ?? call.arguments['confirmation_draft_id'])
          ?.toString(),
    );
    final confirmationToken = sanitizeAgentExternalActionIdentifier(
      call.arguments['confirmation_token']?.toString(),
    );
    if (draftId.isNotEmpty && confirmationToken.isNotEmpty) {
      final decoded = _runRepository.decodeMetadataWithValidity(run.metadata);
      if (!decoded.isMalformed) {
        final draft = AgentExternalActionDraftState.fromRunMetadata(
          decoded.metadata,
        ).draftById(draftId);
        if (draft?.confirmationToken == confirmationToken &&
            draft?.effectiveAt(DateTime.now()).status ==
                AgentExternalActionDraftStatus.pending) {
          // A pending action cannot execute, so do not request payload approval
          // or inspect a browser target before reporting its draft status.
          return const AgentCapabilityResult(
            data: {
              'status': 'failed',
              'error_type': 'external_action_invalidStatus',
            },
            error: 'External action is not confirmed.',
          );
        }
      }
    }
    final preparedEgressBytes = <String, List<int>>{};
    final resolvedContent = <String, AgentResolvedEgressContent>{};
    final permissionArguments = Map<String, dynamic>.of(call.arguments);
    if (executor is WorkspaceCapability &&
        definition.egress.any((field) => field.argument == 'file_id')) {
      final resolved = await executor.resolveFile(call);
      final file = resolved.file;
      if (file != null) {
        final isUpload = definition.egress.any(
          (field) =>
              field.argument == 'file_id' &&
              field.kind == AgentEgressKind.upload,
        );
        List<int>? bytes;
        List<int>? outgoingBytes;
        if (isUpload) {
          bytes = await executor.workspaceRepository.readStoredFileBytes(
            runId: run.id,
            fileId: file.id,
          );
        } else if (file.extractedText != null) {
          final text = file.extractedText!;
          try {
            if (definition.name.contains('gmail')) {
              final draft = AgentEmailDraft.fromJson(text).normalizedForSave();
              bytes = utf8.encode(draft.toJsonString());
              final encoded = rawGmailMimeMessage(draft);
              outgoingBytes = base64Url.decode(
                encoded.padRight((encoded.length + 3) ~/ 4 * 4, '='),
              );
            } else if (definition.name.contains('calendar_event')) {
              final draft = AgentCalendarEventDraft.fromJson(
                text,
              ).normalizedForSave();
              bytes = utf8.encode(draft.toJsonString());
              outgoingBytes = utf8.encode(
                jsonEncode(googleCalendarEventPayload(draft)),
              );
            } else {
              bytes = utf8.encode(text);
            }
            // log-hygiene: ignore the tool result reports the invalid local draft artifact
          } on FormatException {
            return AgentCapabilityResult.failure(
              'Invalid local draft artifact.',
            );
          }
        }
        if (bytes != null) {
          preparedEgressBytes['file_id'] = List<int>.unmodifiable(bytes);
          resolvedContent['file_id'] = AgentResolvedEgressContent(
            name: file.fileName,
            bytes: List<int>.unmodifiable(outgoingBytes ?? bytes),
          );
        }
      }
    }
    run = await _permissionService.refreshForAdmission(run);
    call.throwIfCancelled();
    AgentPermissionCheckResult? contentAdmission;
    if (executor is AgentOcrEgressPreparation) {
      final preparation = executor as AgentOcrEgressPreparation;
      final decoded = _runRepository.decodeMetadataWithValidity(run.metadata);
      final permissions = decoded.isMalformed
          ? AgentPermissionState.failClosed()
          : AgentPermissionState.fromRunMetadata(decoded.metadata);
      final category = preparation.readPermissionCategory;
      final decision = permissions.decisionFor(category);
      if (decision != AgentPermissionDecision.allow) {
        contentAdmission = AgentPermissionCheckResult(
          capabilityName: definition.name,
          category: category,
          decision: decision,
          pendingRequest: permissions.pendingFor(category),
        );
      }
    }
    if (executor is AgentOcrEgressPreparation && contentAdmission == null) {
      final prepared = await (executor as AgentOcrEgressPreparation)
          .prepareEgress(call);
      if (prepared != null) {
        final handle = ocrEgressHandle(call);
        preparedEgressBytes[handle] = prepared.$2;
        resolvedContent[handle] = AgentResolvedEgressContent(
          name: prepared.$1,
          bytes: prepared.$2,
        );
      }
    }
    if (executor is AgentOcrEgressPreparation && contentAdmission == null) {
      run = await _permissionService.refreshForAdmission(run);
    }
    call.throwIfCancelled();
    final permission =
        contentAdmission ??
        (definition.name == agentAskUserCapabilityName
            ? AgentPermissionCheckResult(
                capabilityName: definition.name,
                category: AgentPermissionCategory.workspaceMetadataList,
                decision: AgentPermissionDecision.allow,
              )
            : _permissionService.check(
                run: run,
                capability: definition,
                arguments: permissionArguments,
                resolvedContent: resolvedContent,
                trustedUrlFetchHosts: call.trustedUrlFetchHosts,
                observedUrlDigests: {
                  for (final digest
                      in (_runRepository.decodeMetadata(
                                run.metadata,
                              )[agentObservedUrlDigestsMetadataKey]
                              as List? ??
                          const []))
                    if (digest is String) digest,
                },
              ));
    final requiredCategories = definition.requiredPermissionCategories;
    final categoryDetail = permissionCategoryDetail(requiredCategories);
    final inputAudit = AgentCapabilityAudit.inputSummary(
      capabilityName: definition.name,
      category: permission.category,
      permissionDecision: permission.decision,
      arguments: call.arguments,
      categories: requiredCategories,
    );

    final properties = definition.parameters['properties'];
    _logger.event(
      LogEvents.agentCapabilityExecutionStarted,
      fields: {
        'name': LogValue.token(call.name),
        'blockingCategory': LogValue.name(permission.category),
        'decision': LogValue.name(permission.decision),
        for (final entry in call.arguments.keys.indexed)
          'argKey${entry.$1}': LogValue.token(
            properties is Map && properties.containsKey(entry.$2)
                ? entry.$2
                : 'other',
          ),
      },
    );

    if (permission.needsConfirmation) {
      await _permissionService.requestConfirmation(
        run: run,
        capability: definition,
        category: permission.category,
        scope: permission.scope,
      );
      final message = _needsConfirmationMessage(permission.category);
      _logger.event(
        LogEvents.agentCapabilityPermissionObserved,
        fields: {
          'name': LogValue.token(call.name),
          'category': LogValue.name(permission.category),
          'state': LogValue.token('waiting_confirmation'),
        },
      );
      return _withFault(
        AgentCapabilityResult.failure(message),
        AgentFault(
          AgentFaultCode.permissionDenied,
          AgentFaultStage.permission,
          'kernel.user_confirmation',
          message,
        ),
      );
    }

    if (permission.isDenied) {
      final message = _deniedMessage(permission.category);
      await _recordSkippedAudit(
        runId: run.id,
        definition: definition,
        category: permission.category,
        permissionDecision: permission.decision,
        inputAudit: inputAudit,
        errorType: 'permission_denied',
        errorMessage: message,
      );
      _logger.event(
        LogEvents.agentCapabilityPermissionObserved,
        fields: {
          'name': LogValue.token(call.name),
          'category': LogValue.name(permission.category),
          'state': LogValue.token('denied'),
        },
      );
      return AgentCapabilityResult.failure(message);
    }

    final step = await _runRepository.createNextStep(
      runId: run.id,
      title: 'Agent capability',
      detail: categoryDetail,
      capability: definition.name,
      status: AgentRunStepStatus.running,
      input: inputAudit,
      markStarted: true,
    );
    final effectiveCall = AgentCapabilityCall(
      run: run,
      name: call.name,
      arguments: call.arguments,
      executionScope: call.executionScope,
      toolCallId: call.toolCallId,
      resumesPausedCall: call.resumesPausedCall,
      modelId: call.modelId,
      modelSupportsVision: call.modelSupportsVision,
      modelSupportsFiles: call.modelSupportsFiles,
      modelSupportsZdr: call.modelSupportsZdr,
      zdrEnabled: call.zdrEnabled,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
      requestIsCurrent: call.requestIsCurrent,
      requireRequestCurrent: call.requireRequestCurrent,
      transferOperation: call.transferOperation,
      trustedUrlFetchHosts: call.trustedUrlFetchHosts,
      onStepStarted: call.onStepStarted,
      onStepFinished: call.onStepFinished,
      delegateTask: call.delegateTask,
      budgetParent: call.budgetParent,
      preparedEgressBytes: preparedEgressBytes,
    );
    call.onStepStarted?.call(step.id);

    final stopwatch = Stopwatch()..start();
    var attempt = 1;
    try {
      call.throwIfCancelled();
      AgentCapabilityResult result;
      while (true) {
        try {
          result = _withFailureClassification(
            await executor.execute(effectiveCall),
          );
          break;
        } catch (error) {
          if (attempt >= 2 ||
              definition.purity != AgentCapabilityPurity.pureRead ||
              !_isTransientAgentToolError(error)) {
            rethrow;
          }
          attempt += 1;
          await Future<void>.delayed(const Duration(seconds: 1));
          call.throwIfCancelled();
        }
      }
      AgentToolCapture.current?.recordAttempt(attempt);
      final fault = AgentFaultClassifier.capability(result, call.name);
      if (fault != null) result = _withFault(result, fault, attempt: attempt);
      if (isUnsettledDispatch(result)) onUnsettled(result);
      final unknownOutcome =
          result.data['outcome_unknown'] == true ||
          const {
            'timed_out',
            'outcome_unknown',
            'timeout',
          }.contains(result.data['error_type']);
      if (!unknownOutcome &&
          (result.hasError ||
              (result.data['error'] != null &&
                  result.data['error'] != false))) {
        // Legacy decoders return ordinary tool errors. Preserve their input
        // shape without guessing an argument verdict from error prose.
        ToolArgumentLogScope.rejected(
          toolName: call.name,
          arguments: call.arguments,
          schema: definition.parameters,
          code: 'tool_result_error',
          logger: _logger,
        );
      }
      call.throwIfCancelled();
      final status = result.hasError
          ? AgentRunStepStatus.failed
          : AgentRunStepStatus.completed;
      await _runRepository.updateStep(
        id: step.id,
        status: status,
        output: AgentCapabilityAudit.outputSummary(
          capabilityName: definition.name,
          category: permission.category,
          permissionDecision: permission.decision,
          status: status,
          result: result.data,
          errorType: result.hasError
              ? _savedToolErrorType(result.data['error_type'], fault)
              : null,
          categories: requiredCategories,
        )..addAll({if (fault != null) 'errorCode': fault.code}),
        errorMessage: result.hasError ? 'Capability returned an error.' : null,
        markCompleted: true,
      );
      stopwatch.stop();
      if (fault == null) {
        _logger.event(
          LogEvents.agentCapabilityExecutionOk,
          fields: {
            'name': LogValue.token(call.name),
            'durationMs': LogValue.elapsed(stopwatch.elapsed),
          },
        );
      }
      if (!result.hasError) {
        // Search snippets are untrusted prose. Only explicit result URLs
        // establish sources; a link buried in a title grants no authority.
        final searchResults = result.data['results'];
        final observed = definition.name == 'v2_web_search'
            ? <String>[
                if (searchResults is List)
                  for (final source in searchResults.take(200))
                    if (source is Map) ?agentObservedUrlDigest(source['url']),
              ]
            : agentObservedUrlDigestsInPayload(result.data);
        if (observed.isNotEmpty) {
          await _runRepository.updateMetadata(
            id: run.id,
            update: (metadata) {
              final prior = metadata[agentObservedUrlDigestsMetadataKey];
              metadata[agentObservedUrlDigestsMetadataKey] =
                  mergeAgentObservedUrlDigests(prior, observed);
              return metadata;
            },
          );
        }
        final sources = agentPrivateContextSourcesForPermissions(
          requiredCategories,
        );
        if (sources.isNotEmpty) {
          try {
            await _runRepository.recordPrivateContextTaint(
              id: run.id,
              sources: sources,
              sinceStepIndex: step.stepIndex,
            );
          } catch (error) {
            _logger.event(
              LogEvents.agentPrivateContextWriteDegraded,
              fields: {
                'trigger': LogValue.token('capability'),
                'runId': LogValue.number(run.id),
                'stepId': LogValue.number(step.id),
                ...failureReasonFields(
                  error,
                  fallbackCode: AppErrorCode.agentPrivateContextWriteFailed,
                ),
              },
              releaseVisible: true,
            );
          }
        }
      }
      return result;
    } on AgentCapabilityCancelledException {
      await _runRepository.updateStepIfActive(
        id: step.id,
        status: AgentRunStepStatus.failed,
        output: AgentCapabilityAudit.outputSummary(
          capabilityName: definition.name,
          category: permission.category,
          permissionDecision: permission.decision,
          status: AgentRunStepStatus.failed,
          errorType: 'agent_run_cancelled',
          categories: requiredCategories,
        ),
        errorMessage: 'Agent run cancelled.',
        markCompleted: true,
      );
      rethrow;
      // log-hygiene: ignore execute logs this classified failure before returning it
    } catch (e) {
      if (e is FormatException || e is ArgumentError || e is TypeError) {
        ToolArgumentLogScope.rejected(
          toolName: call.name,
          arguments: call.arguments,
          schema: definition.parameters,
          code: 'tool_argument_decode_failed',
          logger: _logger,
        );
      }
      final fault = AgentFaultClassifier.exception(
        e,
        origin: 'kernel.executor',
      );
      final errorType = fault.code;
      final errorCode = e is LoggableError ? e.errorCode : fault.code;
      await _runRepository.updateStep(
        id: step.id,
        status: AgentRunStepStatus.failed,
        output: {
          ...AgentCapabilityAudit.outputSummary(
            capabilityName: definition.name,
            category: permission.category,
            permissionDecision: permission.decision,
            status: AgentRunStepStatus.failed,
            errorType: errorType,
            categories: requiredCategories,
          ),
          'errorCode': errorCode,
        },
        errorMessage: 'Capability failed: $errorType',
        markCompleted: true,
      );
      stopwatch.stop();
      final message = fault.code == AgentFaultCode.storageFailed
          ? _storageRecovery(fault)
          : _agentToolExceptionMessage(e, errorType);
      final hint = _agentToolHint(e, message);
      return _withFault(
        AgentCapabilityResult(
          data: {'error_code': errorCode, 'hint': ?hint},
          error: message,
          admissionFailure: e is AiTransferAdmissionException
              ? e.reason
              : e is DioException && e.error is AiTransferAdmissionException
              ? (e.error as AiTransferAdmissionException).reason
              : null,
        ),
        fault,
        attempt: attempt,
      );
    } finally {
      call.onStepFinished?.call(step.id);
    }
  }

  Future<void> _recordSkippedAudit({
    required int runId,
    required AgentCapabilityDefinition definition,
    required AgentPermissionCategory category,
    required AgentPermissionDecision permissionDecision,
    required Map<String, dynamic> inputAudit,
    required String errorType,
    required String errorMessage,
  }) async {
    await _runRepository.createNextStep(
      runId: runId,
      title: 'Agent capability',
      detail: permissionCategoryDetail(definition.requiredPermissionCategories),
      capability: definition.name,
      status: AgentRunStepStatus.skipped,
      input: inputAudit,
      output: AgentCapabilityAudit.outputSummary(
        capabilityName: definition.name,
        category: category,
        permissionDecision: permissionDecision,
        status: AgentRunStepStatus.skipped,
        errorType: errorType,
        categories: definition.requiredPermissionCategories,
      ),
      errorMessage: errorMessage,
      markCompleted: true,
    );
  }

  String _needsConfirmationMessage(AgentPermissionCategory category) {
    return 'Capability requires user confirmation for ${category.jsonName}.';
  }

  String _deniedMessage(AgentPermissionCategory category) {
    return 'Permission denied for ${category.jsonName}.';
  }
}

String _boundedAgentToolError(String value) {
  final redacted = SensitiveDataRedactor.redactBounded(
    value,
    maxChars: 700,
  ).replaceAll(RegExp(r'\s+'), ' ').trim();
  return redacted.length <= 600 ? redacted : '${redacted.substring(0, 597)}...';
}

// Preserve specific tool reasons even when the fault taxonomy groups them.
// Only fixed vocabulary may reach the audit: external_action_* is a prefix
// match in the recovery classifier and cannot admit arbitrary suffixes here.
String _savedToolErrorType(Object? token, AgentFault? fault) {
  if (token is String &&
      (AgentFaultClassifier.tokenCode(token) != AgentFaultCode.unknown ||
          (RegExp(r'^[a-z][a-z0-9_]{0,63}$').hasMatch(token) &&
              !token.startsWith('external_action_') &&
              classifyAgentFailureToken(token) != null))) {
    return token;
  }
  return fault?.code ?? AgentFaultCode.unknown;
}

String _agentToolExceptionMessage(Object error, String errorType) {
  final message = switch (error) {
    ArgumentError e =>
      e.name == null ? e.message?.toString() : '${e.name}: ${e.message}',
    FormatException e => e.message,
    StateError e => e.message,
    LoggableError _ => error.toString(),
    _ => null,
  };
  if (message == null || message.isEmpty) {
    return 'Capability failed: $errorType';
  }
  return _boundedAgentToolError(message);
}

String? _agentToolHint(Object error, String message) {
  if (error is ArgumentError &&
      error.name != null &&
      RegExp(r'^[A-Za-z_][A-Za-z0-9_]{0,63}$').hasMatch(error.name!)) {
    return 'Check the ${error.name} argument and retry.';
  }
  final lower = message.toLowerCase();
  if (lower.contains('revision') || lower.contains('stale')) {
    return 'Re-read the current item, then retry with its new revision.';
  }
  if (lower.contains('not found') || lower.contains('unknown id')) {
    return 'List items first, then use an id from that list.';
  }
  if (lower.contains('argument') || lower.contains('required')) {
    return 'Check the tool schema and supply the named argument.';
  }
  return null;
}

bool _isTransientAgentToolError(Object error) {
  if (error is SocketException ||
      error is HttpException ||
      error is TimeoutException) {
    return true;
  }
  if (error is DioException) {
    if (error.type == DioExceptionType.connectionTimeout ||
        error.type == DioExceptionType.receiveTimeout ||
        error.type == DioExceptionType.connectionError) {
      return true;
    }
    return const {
      408,
      429,
      500,
      502,
      503,
      504,
    }.contains(error.response?.statusCode);
  }
  return false;
}
