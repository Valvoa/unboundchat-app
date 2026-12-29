// SPDX-License-Identifier: MIT
part of '../agent_capability_kernel.dart';

/// Creates a confirmation-bound draft for a calendar event creation.
class AgentDraftCalendarEventCreateCapability extends WorkspaceCapability {
  const AgentDraftCalendarEventCreateCapability(
    this.runRepository,
    super.workspaceRepository,
    this.metadataRepository,
  );

  final AgentRunRepository runRepository;
  final ConnectorMetadataRepository metadataRepository;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_draft_calendar_event_create',
    description:
        'Prepare creating a Google Calendar event from a reviewed local '
        'calendar event draft artifact. This creates a sanitized external '
        'action draft only; it never calls Calendar APIs, creates events, '
        'sends invites, or requests Calendar write scope.',
    requiredPermissionCategory: AgentPermissionCategory.connectorExternalWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    requiredPermissionCategories: [
      AgentPermissionCategory.workspaceContentRead,
      AgentPermissionCategory.connectorMetadataRead,
      AgentPermissionCategory.connectorExternalWrite,
    ],
    parameters: {
      'type': 'object',
      'required': ['account_id', 'file_id'],
      'properties': {
        'account_id': {'type': 'integer', 'minimum': 1},
        'file_id': {'type': 'string', 'maxLength': 80},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final request = await calendarCreateRequest(call, this, metadataRepository);
    if (request.error != null) return request.error!;
    final draft = await runRepository.createExternalActionDraft(
      runId: call.run.id,
      provider: agentCalendarProviderActionProvider,
      actionType: AgentExternalActionType.calendarCreate,
      targetSummary: request.targetSummary!,
      riskLevel: AgentExternalActionRiskLevel.high,
      sanitizedPayloadSummary: request.payloadSummary!,
      expiresAt: DateTime.now().toUtc().add(calendarDraftTtl),
      context: request.context!,
      operationBindingHash: request.operationBindingHash,
    );
    await updateCalendarActionArtifactMetadata(
      workspaceRepository: workspaceRepository,
      call: call,
      file: request.file!,
      draft: request.eventDraft!,
      accountId: request.request!.accountId,
      actionDraftId: draft.id,
      operationBindingHash: request.operationBindingHash!,
      actionType: AgentExternalActionType.calendarCreate,
    );
    return AgentCapabilityResult.ok(
      calendarDraftActionResult(
        draft,
        operationBindingHash: request.operationBindingHash!,
      ),
    );
  }
}

/// Creates a calendar event only from a matching confirmed action draft.
class AgentExecuteCalendarEventCreateCapability extends WorkspaceCapability {
  const AgentExecuteCalendarEventCreateCapability(
    this.runRepository,
    super.workspaceRepository,
    this.metadataRepository,
    this.calendarWriteClient,
  );

  final AgentRunRepository runRepository;
  final ConnectorMetadataRepository metadataRepository;
  final CalendarWriteClient calendarWriteClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_execute_calendar_event_create',
    egress: [
      AgentEgressField(
        argument: 'file_id',
        kind: AgentEgressKind.connectorWrite,
      ),
    ],
    description:
        'Create a Google Calendar event from a previously confirmed local '
        'calendar draft. The provider, account, artifact, and reviewed event '
        'content must match the confirmed action binding before Calendar is '
        'called. The app does not send invite emails.',
    requiredPermissionCategory: AgentPermissionCategory.connectorExternalWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.expensive,
    requiredPermissionCategories: [
      AgentPermissionCategory.workspaceContentRead,
      AgentPermissionCategory.connectorMetadataRead,
      AgentPermissionCategory.connectorExternalWrite,
    ],
    parameters: {
      'type': 'object',
      'required': ['draft_id', 'confirmation_token', 'account_id', 'file_id'],
      'properties': {
        'draft_id': {'type': 'string', 'maxLength': 120},
        'confirmation_token': {'type': 'string', 'maxLength': 120},
        'account_id': {'type': 'integer', 'minimum': 1},
        'file_id': {'type': 'string', 'maxLength': 80},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final request = await calendarCreateRequest(call, this, metadataRepository);
    if (request.error != null) return request.error!;
    late DateTime executionStartedAt;
    final started = await beginConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.calendarCreate,
      operationBindingHash: request.operationBindingHash!,
      provider: agentCalendarProviderActionProvider,
      failurePrefix: 'Calendar event create',
      onStarted: (value) => executionStartedAt = value,
    );
    if (started != null) return started;
    final result = await calendarWriteClient.createEvent(
      request.request!,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
    );
    if (!result.ok) {
      await _recoverCalendarPreDispatchRefusal(
        runRepository: runRepository,
        call: call,
        result: result,
        actionType: AgentExternalActionType.calendarCreate,
        operationBindingHash: request.operationBindingHash!,
        executionStartedAt: executionStartedAt,
      );
      call.throwIfCancelled();
      return calendarWriteResult(result);
    }
    final completion = await completeConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.calendarCreate,
      operationBindingHash: request.operationBindingHash!,
      provider: agentCalendarProviderActionProvider,
      failurePrefix: 'Calendar event create',
    );
    if (completion != null) return completion;
    call.throwIfCancelled();

    final providerDraft = request.eventDraft!.copyWith(
      status: AgentCalendarEventDraftStatus.providerEventCreated,
    );
    await updateCalendarActionArtifactMetadata(
      workspaceRepository: workspaceRepository,
      call: call,
      file: request.file!,
      draft: providerDraft,
      accountId: request.request!.accountId,
      actionDraftId: call.arguments['draft_id']!.toString(),
      operationBindingHash: request.operationBindingHash!,
      actionType: AgentExternalActionType.calendarCreate,
      eventItemUuid: result.data['event_item_uuid']?.toString(),
    );
    return calendarWriteResult(result);
  }
}

/// Creates a confirmation-bound draft for updating a calendar event.
class AgentDraftCalendarEventUpdateCapability extends WorkspaceCapability {
  const AgentDraftCalendarEventUpdateCapability(
    this.runRepository,
    super.workspaceRepository,
    this.metadataRepository,
  );

  final AgentRunRepository runRepository;
  final ConnectorMetadataRepository metadataRepository;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_draft_calendar_event_update',
    description:
        'Prepare updating a selected Google Calendar event from a reviewed '
        'local calendar event draft artifact. This creates a sanitized '
        'external action draft only and never calls Calendar APIs.',
    requiredPermissionCategory: AgentPermissionCategory.connectorExternalWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    requiredPermissionCategories: [
      AgentPermissionCategory.workspaceContentRead,
      AgentPermissionCategory.connectorMetadataRead,
      AgentPermissionCategory.connectorExternalWrite,
    ],
    parameters: {
      'type': 'object',
      'required': ['account_id', 'file_id', 'event_item_uuid'],
      'properties': {
        'account_id': {'type': 'integer', 'minimum': 1},
        'file_id': {'type': 'string', 'maxLength': 80},
        'event_item_uuid': {'type': 'string', 'maxLength': 64},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final request = await calendarUpdateRequest(call, this, metadataRepository);
    if (request.error != null) return request.error!;
    final draft = await runRepository.createExternalActionDraft(
      runId: call.run.id,
      provider: agentCalendarProviderActionProvider,
      actionType: AgentExternalActionType.calendarUpdate,
      targetSummary: request.targetSummary!,
      riskLevel: AgentExternalActionRiskLevel.high,
      sanitizedPayloadSummary: request.payloadSummary!,
      expiresAt: DateTime.now().toUtc().add(calendarDraftTtl),
      context: request.context!,
      operationBindingHash: request.operationBindingHash,
    );
    await updateCalendarActionArtifactMetadata(
      workspaceRepository: workspaceRepository,
      call: call,
      file: request.file!,
      draft: request.eventDraft!,
      accountId: request.request!.accountId,
      actionDraftId: draft.id,
      operationBindingHash: request.operationBindingHash!,
      actionType: AgentExternalActionType.calendarUpdate,
      eventItemUuid: request.request!.eventItemUuid,
    );
    return AgentCapabilityResult.ok(
      calendarDraftActionResult(
        draft,
        operationBindingHash: request.operationBindingHash!,
      ),
    );
  }
}

/// Updates a calendar event only from a matching confirmed action draft.
class AgentExecuteCalendarEventUpdateCapability extends WorkspaceCapability {
  const AgentExecuteCalendarEventUpdateCapability(
    this.runRepository,
    super.workspaceRepository,
    this.metadataRepository,
    this.calendarWriteClient,
  );

  final AgentRunRepository runRepository;
  final ConnectorMetadataRepository metadataRepository;
  final CalendarWriteClient calendarWriteClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_execute_calendar_event_update',
    egress: [
      AgentEgressField(
        argument: 'file_id',
        kind: AgentEgressKind.connectorWrite,
      ),
      AgentEgressField(
        argument: 'event_item_uuid',
        kind: AgentEgressKind.connectorWrite,
      ),
    ],
    description:
        'Update a Google Calendar event from a previously confirmed local '
        'calendar draft. The provider, account, event handle, artifact, and '
        'reviewed event content must match the confirmed action binding before '
        'Calendar is called. The app does not send update emails.',
    requiredPermissionCategory: AgentPermissionCategory.connectorExternalWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.expensive,
    requiredPermissionCategories: [
      AgentPermissionCategory.workspaceContentRead,
      AgentPermissionCategory.connectorMetadataRead,
      AgentPermissionCategory.connectorExternalWrite,
    ],
    parameters: {
      'type': 'object',
      'required': [
        'draft_id',
        'confirmation_token',
        'account_id',
        'file_id',
        'event_item_uuid',
      ],
      'properties': {
        'draft_id': {'type': 'string', 'maxLength': 120},
        'confirmation_token': {'type': 'string', 'maxLength': 120},
        'account_id': {'type': 'integer', 'minimum': 1},
        'file_id': {'type': 'string', 'maxLength': 80},
        'event_item_uuid': {'type': 'string', 'maxLength': 64},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final request = await calendarUpdateRequest(call, this, metadataRepository);
    if (request.error != null) return request.error!;
    late DateTime executionStartedAt;
    final started = await beginConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.calendarUpdate,
      operationBindingHash: request.operationBindingHash!,
      provider: agentCalendarProviderActionProvider,
      failurePrefix: 'Calendar event update',
      onStarted: (value) => executionStartedAt = value,
    );
    if (started != null) return started;
    final result = await calendarWriteClient.updateEvent(
      request.request!,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
    );
    if (!result.ok) {
      await _recoverCalendarPreDispatchRefusal(
        runRepository: runRepository,
        call: call,
        result: result,
        actionType: AgentExternalActionType.calendarUpdate,
        operationBindingHash: request.operationBindingHash!,
        executionStartedAt: executionStartedAt,
      );
      call.throwIfCancelled();
      return calendarWriteResult(result);
    }
    final completion = await completeConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.calendarUpdate,
      operationBindingHash: request.operationBindingHash!,
      provider: agentCalendarProviderActionProvider,
      failurePrefix: 'Calendar event update',
    );
    if (completion != null) return completion;
    call.throwIfCancelled();

    final providerDraft = request.eventDraft!.copyWith(
      status: AgentCalendarEventDraftStatus.providerEventCreated,
    );
    await updateCalendarActionArtifactMetadata(
      workspaceRepository: workspaceRepository,
      call: call,
      file: request.file!,
      draft: providerDraft,
      accountId: request.request!.accountId,
      actionDraftId: call.arguments['draft_id']!.toString(),
      operationBindingHash: request.operationBindingHash!,
      actionType: AgentExternalActionType.calendarUpdate,
      eventItemUuid: request.request!.eventItemUuid,
    );
    return calendarWriteResult(result);
  }
}

/// Creates a confirmation-bound draft for deleting a calendar event.
class AgentDraftCalendarEventDeleteCapability
    implements AgentCapabilityExecutor {
  const AgentDraftCalendarEventDeleteCapability(
    this.runRepository,
    this.metadataRepository,
  );

  final AgentRunRepository runRepository;
  final ConnectorMetadataRepository metadataRepository;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_draft_calendar_event_delete',
    description:
        'Prepare deleting a selected Google Calendar event. This creates a '
        'sanitized critical-risk external action draft only and never calls '
        'Calendar APIs or sends cancellation emails.',
    requiredPermissionCategory: AgentPermissionCategory.connectorExternalWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    requiredPermissionCategories: [
      AgentPermissionCategory.connectorMetadataRead,
      AgentPermissionCategory.connectorExternalWrite,
    ],
    parameters: {
      'type': 'object',
      'required': ['account_id', 'event_item_uuid'],
      'properties': {
        'account_id': {'type': 'integer', 'minimum': 1},
        'event_item_uuid': {'type': 'string', 'maxLength': 64},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final request = await calendarDeleteRequest(call, metadataRepository);
    if (request.error != null) return request.error!;
    final draft = await runRepository.createExternalActionDraft(
      runId: call.run.id,
      provider: agentCalendarProviderActionProvider,
      actionType: AgentExternalActionType.calendarDelete,
      targetSummary: request.targetSummary!,
      riskLevel: AgentExternalActionRiskLevel.critical,
      sanitizedPayloadSummary: request.payloadSummary!,
      expiresAt: DateTime.now().toUtc().add(calendarDraftTtl),
      context: request.context!,
      operationBindingHash: request.operationBindingHash,
    );
    return AgentCapabilityResult.ok(
      calendarDraftActionResult(
        draft,
        operationBindingHash: request.operationBindingHash!,
      ),
    );
  }
}

/// Deletes a calendar event only from a matching confirmed action draft.
class AgentExecuteCalendarEventDeleteCapability
    implements AgentCapabilityExecutor {
  const AgentExecuteCalendarEventDeleteCapability(
    this.runRepository,
    this.metadataRepository,
    this.calendarWriteClient,
  );

  final AgentRunRepository runRepository;
  final ConnectorMetadataRepository metadataRepository;
  final CalendarWriteClient calendarWriteClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_execute_calendar_event_delete',
    egress: [
      AgentEgressField(
        argument: 'event_item_uuid',
        kind: AgentEgressKind.connectorWrite,
      ),
    ],
    description:
        'Delete a Google Calendar event from a previously confirmed external '
        'action draft. The provider, account, event handle, and event version '
        'must match before Calendar is called. The app does not send '
        'cancellation emails.',
    requiredPermissionCategory: AgentPermissionCategory.connectorExternalWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.expensive,
    requiredPermissionCategories: [
      AgentPermissionCategory.connectorMetadataRead,
      AgentPermissionCategory.connectorExternalWrite,
    ],
    parameters: {
      'type': 'object',
      'required': [
        'draft_id',
        'confirmation_token',
        'account_id',
        'event_item_uuid',
      ],
      'properties': {
        'draft_id': {'type': 'string', 'maxLength': 120},
        'confirmation_token': {'type': 'string', 'maxLength': 120},
        'account_id': {'type': 'integer', 'minimum': 1},
        'event_item_uuid': {'type': 'string', 'maxLength': 64},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final request = await calendarDeleteRequest(call, metadataRepository);
    if (request.error != null) return request.error!;
    late DateTime executionStartedAt;
    final started = await beginConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.calendarDelete,
      operationBindingHash: request.operationBindingHash!,
      provider: agentCalendarProviderActionProvider,
      failurePrefix: 'Calendar event delete',
      onStarted: (value) => executionStartedAt = value,
    );
    if (started != null) return started;
    final result = await calendarWriteClient.deleteEvent(
      request.request!,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
    );
    if (!result.ok) {
      await _recoverCalendarPreDispatchRefusal(
        runRepository: runRepository,
        call: call,
        result: result,
        actionType: AgentExternalActionType.calendarDelete,
        operationBindingHash: request.operationBindingHash!,
        executionStartedAt: executionStartedAt,
      );
      call.throwIfCancelled();
      return calendarWriteResult(result);
    }
    final completion = await completeConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.calendarDelete,
      operationBindingHash: request.operationBindingHash!,
      provider: agentCalendarProviderActionProvider,
      failurePrefix: 'Calendar event delete',
    );
    if (completion != null) return completion;
    call.throwIfCancelled();
    return calendarWriteResult(result);
  }
}

Future<void> _recoverCalendarPreDispatchRefusal({
  required AgentRunRepository runRepository,
  required AgentCapabilityCall call,
  required CalendarWriteResult result,
  required AgentExternalActionType actionType,
  required String operationBindingHash,
  required DateTime executionStartedAt,
}) async {
  final receipt = result.preDispatchRefusal;
  if (receipt == null) return;
  final restored = await runRepository
      .restoreCalendarActionAfterPreDispatchRefusal(
        runId: call.run.id,
        draftId: call.arguments['draft_id']!.toString(),
        confirmationToken: call.arguments['confirmation_token']!.toString(),
        actionType: actionType,
        operationBindingHash: operationBindingHash,
        executionStartedAt: executionStartedAt,
        receipt: receipt,
      );
  AppLogger.instance.event(
    LogEvents.agentCalendarPreDispatchBlocked,
    fields: {
      'runId': LogValue.count(call.run.id),
      'action': LogValue.token(actionType.jsonName),
      'state': LogValue.token(restored.applied ? 'confirmed' : 'consumed'),
      'errorCode': LogValue.errorCode(AppErrorCode.operationInvalidState),
      'reason': LogValue.token(result.errorType!.storageValue),
      'errorRuntimeType': LogValue.errorType(result.errorType!),
    },
  );
}
