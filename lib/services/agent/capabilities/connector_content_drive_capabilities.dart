// SPDX-License-Identifier: MIT
part of '../agent_capability_kernel.dart';

/// Fetches bounded connector item content after metadata-only selection.
class AgentFetchConnectorContentCapability implements AgentCapabilityExecutor {
  const AgentFetchConnectorContentCapability(this.contentFetchService);

  final ConnectorContentFetchService contentFetchService;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_fetch_content',
    egress: [
      AgentEgressField(argument: 'item_uuid', kind: AgentEgressKind.url),
    ],
    description:
        'Fetch bounded full content for a connector item during the active '
        'agent run, including selected Gmail message/thread body text and '
        'attachment metadata only. Arguments must use local connector account '
        'and item IDs; raw provider IDs, URLs, OAuth headers, and response '
        'bodies are never accepted as arguments.',
    requiredPermissionCategory: AgentPermissionCategory.connectorContentRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.expensive,
    parameters: {
      'type': 'object',
      'required': ['account_id', 'item_uuid'],
      'properties': {
        'account_id': {'type': 'integer', 'minimum': 1},
        'item_uuid': {'type': 'string', 'maxLength': 64},
        'max_chars': {'type': 'integer', 'minimum': 1, 'maximum': 6000},
        'max_bytes': {'type': 'integer', 'minimum': 1, 'maximum': 262144},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final accountId = positiveIntArgument(call.arguments['account_id']);
    final itemUuid = safeConnectorItemUuid(call.arguments['item_uuid']);
    if (accountId == null || itemUuid == null) {
      return AgentCapabilityResult.failure(
        'Missing or invalid connector content target.',
      );
    }

    try {
      final result = await contentFetchService.fetchContent(
        ConnectorContentFetchRequest(
          accountId: accountId,
          itemUuid: itemUuid,
          // The kernel checked connector_content_read before dispatching
          // this capability; see AgentCapabilityKernel.execute.
          connectorContentReadGranted: true,
          maxChars: positiveIntArgument(call.arguments['max_chars']),
          maxBytes: positiveIntArgument(call.arguments['max_bytes']),
          isCancelled: call.isCancelled,
        ),
      );
      call.throwIfCancelled();
      return AgentCapabilityResult.ok(result.toAgentData());
    } on ConnectorContentFetchException catch (error) {
      if (error.type == ConnectorContentFetchErrorType.cancelled) {
        throw const AgentCapabilityCancelledException();
      }
      final errorType = error.type.storageValue;
      final family = connectorFamilyForProviderStorageValue(error.provider);
      var data = <String, dynamic>{
        'status': 'failed',
        'error_type': errorType,
        'error': 'Connector content fetch failed.',
      };
      if (family != null) {
        data = withConnectorAuthFamilyFields(
          data,
          family: family,
          scopeClass: AgentConnectorScopeClass.read,
        );
      }
      return AgentCapabilityResult(
        data: data,
        error: 'Connector content fetch failed: $errorType.',
      );
    }
  }
}

/// Imports a selected Drive file into app-owned run workspace storage.
class AgentImportDriveFileToWorkspaceCapability extends WorkspaceCapability {
  const AgentImportDriveFileToWorkspaceCapability(
    this.contentFetchService,
    super.workspaceRepository,
  );

  final ConnectorContentFetchService contentFetchService;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_import_drive_file_to_workspace',
    egress: [
      AgentEgressField(argument: 'item_uuid', kind: AgentEgressKind.url),
    ],
    description:
        'Fetch a selected Google Drive file using local connector IDs and '
        'import it as a normal app-owned file in the current agent workspace. '
        'This rejects unsupported MIME types, unsafe names, and truncated '
        'content.',
    requiredPermissionCategory: AgentPermissionCategory.connectorContentRead,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.expensive,
    requiredPermissionCategories: [
      AgentPermissionCategory.connectorContentRead,
      AgentPermissionCategory.workspaceArtifactWrite,
    ],
    parameters: {
      'type': 'object',
      'required': ['account_id', 'item_uuid'],
      'properties': {
        'account_id': {'type': 'integer', 'minimum': 1},
        'item_uuid': {'type': 'string', 'maxLength': 64},
        'file_name': {'type': 'string', 'maxLength': 120},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final target = driveImportTargetFromArguments(call.arguments);
    if (target == null) {
      return driveImportFailure(
        'invalid_target',
        'Missing or invalid Drive import target.',
      );
    }
    final requestedFileName = driveImportRequestedFileName(
      call.arguments['file_name'],
      requireValidWhenPresent: call.arguments.containsKey('file_name'),
    );
    if (call.arguments.containsKey('file_name') && requestedFileName == null) {
      return driveImportFailure(
        'invalid_file_name',
        'Invalid Drive import file name.',
      );
    }

    final payload = await fetchDriveImportPayload(
      call: call,
      contentFetchService: contentFetchService,
      target: target,
    );
    if (payload.error != null) return payload.error!;

    final importPayload = payload.payload!;
    final fileName = driveImportFileName(
      requestedFileName: requestedFileName,
      providerFileName: importPayload.fileName,
      mimeType: importPayload.mimeType,
    );
    if (fileName == null) {
      return driveImportFailure(
        'invalid_file_name',
        'Invalid Drive import file name.',
      );
    }

    final file = await workspaceRepository.addFileFromBytes(
      run: call.run,
      fileName: fileName,
      bytes: importPayload.bytes,
      mimeType: importPayload.mimeType,
      metadata: driveImportProvenance(
        call: call,
        target: target,
        payload: importPayload,
      ),
    );
    call.throwIfCancelled();

    return AgentCapabilityResult.ok({
      'provider': ConnectorProviderType.googleDrive.storageValue,
      'destination': 'workspace',
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'kind': file.kind.name,
      'mime_type': file.mimeType,
      'size_bytes': file.fileSize,
      'byte_count': file.fileSize,
      'content_kind': importPayload.contentKind.storageValue,
      'truncated': false,
    });
  }
}

/// Imports a selected Drive file into app-owned project storage.
class AgentImportDriveFileToProjectCapability extends _ProjectCapability {
  const AgentImportDriveFileToProjectCapability(
    this.contentFetchService,
    super.projectRepository,
  );

  final ConnectorContentFetchService contentFetchService;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_import_drive_file_to_project',
    egress: [
      AgentEgressField(argument: 'item_uuid', kind: AgentEgressKind.url),
    ],
    description:
        'Fetch a selected Google Drive file using local connector IDs and '
        'import it as a normal app-owned file in the attached project vault. '
        'This rejects unsupported MIME types, unsafe names, and truncated '
        'content.',
    requiredPermissionCategory: AgentPermissionCategory.connectorContentRead,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.expensive,
    requiredPermissionCategories: [
      AgentPermissionCategory.connectorContentRead,
      AgentPermissionCategory.projectVaultWrite,
    ],
    parameters: {
      'type': 'object',
      'required': ['account_id', 'item_uuid'],
      'properties': {
        'account_id': {'type': 'integer', 'minimum': 1},
        'item_uuid': {'type': 'string', 'maxLength': 64},
        'file_name': {'type': 'string', 'maxLength': 120},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final projectResolution = await resolveProject(call);
    final project = projectResolution.project;
    if (project == null) {
      return driveImportFailure(
        'project_unavailable',
        projectResolution.error ?? 'Project vault unavailable.',
      );
    }
    final target = driveImportTargetFromArguments(call.arguments);
    if (target == null) {
      return driveImportFailure(
        'invalid_target',
        'Missing or invalid Drive import target.',
      );
    }
    final requestedFileName = driveImportRequestedFileName(
      call.arguments['file_name'],
      requireValidWhenPresent: call.arguments.containsKey('file_name'),
    );
    if (call.arguments.containsKey('file_name') && requestedFileName == null) {
      return driveImportFailure(
        'invalid_file_name',
        'Invalid Drive import file name.',
      );
    }

    final payload = await fetchDriveImportPayload(
      call: call,
      contentFetchService: contentFetchService,
      target: target,
    );
    if (payload.error != null) return payload.error!;

    final importPayload = payload.payload!;
    final fileName = driveImportFileName(
      requestedFileName: requestedFileName,
      providerFileName: importPayload.fileName,
      mimeType: importPayload.mimeType,
    );
    if (fileName == null) {
      return driveImportFailure(
        'invalid_file_name',
        'Invalid Drive import file name.',
      );
    }

    final file = await projectRepository.writeBinaryFile(
      projectId: project.id,
      fileName: fileName,
      bytes: importPayload.bytes,
      mimeType: importPayload.mimeType,
      createdBy: 'agent',
      agentRunId: call.run.id,
      metadata: driveImportProvenance(
        call: call,
        target: target,
        payload: importPayload,
      ),
    );
    call.throwIfCancelled();

    return AgentCapabilityResult.ok({
      'provider': ConnectorProviderType.googleDrive.storageValue,
      'destination': 'project',
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'kind': file.kind.name,
      'mime_type': file.mimeType,
      'size_bytes': file.fileSize,
      'byte_count': file.fileSize,
      'content_kind': importPayload.contentKind.storageValue,
      'current_revision': file.currentRevision,
      'truncated': false,
    });
  }
}

/// Creates a confirmation-bound draft for uploading a workspace file to Drive.
class AgentDraftDriveUploadCapability extends WorkspaceCapability {
  const AgentDraftDriveUploadCapability(
    this.runRepository,
    super.workspaceRepository,
    this.driveWriteClient,
  );

  final AgentRunRepository runRepository;
  final DriveWriteClient driveWriteClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_draft_drive_upload',
    description:
        'Prepare a Google Drive upload of an app-owned workspace file. This '
        'creates a sanitized external action draft and never writes to Drive. '
        'Use the returned draft_id and confirmation_token only with the '
        'matching execute capability after the user confirms the draft.',
    requiredPermissionCategory: AgentPermissionCategory.connectorExternalWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    requiredPermissionCategories: [
      AgentPermissionCategory.workspaceContentRead,
      AgentPermissionCategory.connectorExternalWrite,
    ],
    parameters: {
      'type': 'object',
      'required': ['account_id', 'file_id'],
      'properties': {
        'account_id': {'type': 'integer', 'minimum': 1},
        'file_id': {'type': 'string', 'maxLength': 80},
        'drive_file_name': {'type': 'string', 'maxLength': 120},
        'parent_folder_item_uuid': {'type': 'string', 'maxLength': 64},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final request = await driveUploadDraftRequest(call, this);
    if (request.error != null) return request.error!;
    final validation = await driveWriteClient.validateUpload(request.request!);
    if (!validation.ok) {
      return driveWriteFailure(validation.errorType!);
    }
    final binding = driveOperationBinding(
      AgentExternalActionType.driveUpload,
      request.bindingPayload!,
    );
    final draft = await runRepository.createExternalActionDraft(
      runId: call.run.id,
      provider: driveExternalActionProvider,
      actionType: AgentExternalActionType.driveUpload,
      targetSummary: request.targetSummary!,
      riskLevel: AgentExternalActionRiskLevel.high,
      sanitizedPayloadSummary: request.payloadSummary!,
      expiresAt: DateTime.now().toUtc().add(driveDraftTtl),
      operationBindingHash: binding,
    );
    return AgentCapabilityResult.ok(
      driveDraftResult(draft, operationBindingHash: binding),
    );
  }
}

/// Uploads to Drive only from a matching confirmed action draft.
class AgentExecuteDriveUploadCapability extends WorkspaceCapability {
  const AgentExecuteDriveUploadCapability(
    this.runRepository,
    super.workspaceRepository,
    this.driveWriteClient,
  );

  final AgentRunRepository runRepository;
  final DriveWriteClient driveWriteClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_execute_drive_upload',
    egress: [
      AgentEgressField(argument: 'file_id', kind: AgentEgressKind.upload),
      AgentEgressField(
        argument: 'drive_file_name',
        kind: AgentEgressKind.connectorWrite,
      ),
      AgentEgressField(
        argument: 'parent_folder_item_uuid',
        kind: AgentEgressKind.connectorWrite,
      ),
    ],
    description:
        'Execute a previously confirmed Google Drive upload draft. The '
        'provider, action, local target, and payload must match the confirmed '
        'draft binding exactly.',
    requiredPermissionCategory: AgentPermissionCategory.connectorExternalWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.expensive,
    requiredPermissionCategories: [
      AgentPermissionCategory.workspaceContentRead,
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
        'drive_file_name': {'type': 'string', 'maxLength': 120},
        'parent_folder_item_uuid': {'type': 'string', 'maxLength': 64},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final request = await driveUploadExecuteRequest(call, this);
    if (request.error != null) return request.error!;
    final validation = await driveWriteClient.validateUpload(request.request!);
    if (!validation.ok) {
      return driveWriteFailure(validation.errorType!);
    }
    final binding = driveOperationBinding(
      AgentExternalActionType.driveUpload,
      request.bindingPayload!,
    );
    final started = await beginConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.driveUpload,
      operationBindingHash: binding,
    );
    if (started != null) return started;
    final result = await driveWriteClient.upload(
      request.request!,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
    );
    if (!result.ok) {
      call.throwIfCancelled();
      return driveWriteResult(result);
    }
    final completion = await completeConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.driveUpload,
      operationBindingHash: binding,
    );
    if (completion != null) return completion;
    call.throwIfCancelled();
    return driveWriteResult(result);
  }
}

/// Creates a confirmation-bound draft for changing Drive sharing access.
class AgentDraftDriveShareCapability implements AgentCapabilityExecutor {
  const AgentDraftDriveShareCapability(
    this.runRepository,
    this.driveWriteClient,
  );

  final AgentRunRepository runRepository;
  final DriveWriteClient driveWriteClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_draft_drive_share',
    description:
        'Prepare sharing of a locally eligible Google Drive item. This creates '
        'a sanitized external action draft and never writes to Drive.',
    requiredPermissionCategory: AgentPermissionCategory.connectorExternalWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    requiredPermissionCategories: [
      AgentPermissionCategory.connectorMetadataRead,
      AgentPermissionCategory.connectorExternalWrite,
    ],
    parameters: {
      'type': 'object',
      'required': ['account_id', 'item_uuid', 'share_type', 'role'],
      'properties': {
        'account_id': {'type': 'integer', 'minimum': 1},
        'item_uuid': {'type': 'string', 'maxLength': 64},
        'share_type': {
          'type': 'string',
          'enum': ['user', 'group', 'domain', 'anyone'],
        },
        'role': {
          'type': 'string',
          'enum': ['reader', 'commenter', 'writer'],
        },
        'recipient_email': {'type': 'string', 'maxLength': 254},
        'domain': {'type': 'string', 'maxLength': 253},
        'allow_file_discovery': {'type': 'boolean'},
        'send_notification_email': {'type': 'boolean'},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final request = driveShareRequest(call.arguments);
    if (request == null) return invalidDriveWriteTarget();
    final validation = await driveWriteClient.validateShare(request);
    if (!validation.ok) return driveWriteFailure(validation.errorType!);
    final payload = driveShareBindingPayload(request);
    final binding = driveOperationBinding(
      AgentExternalActionType.driveShare,
      payload,
    );
    final draft = await runRepository.createExternalActionDraft(
      runId: call.run.id,
      provider: driveExternalActionProvider,
      actionType: AgentExternalActionType.driveShare,
      targetSummary: driveItemTargetSummary(validation.item),
      riskLevel: AgentExternalActionRiskLevel.high,
      sanitizedPayloadSummary: driveShareSummary(request),
      expiresAt: DateTime.now().toUtc().add(driveDraftTtl),
      operationBindingHash: binding,
    );
    return AgentCapabilityResult.ok(
      driveDraftResult(draft, operationBindingHash: binding),
    );
  }
}

/// Changes Drive sharing only from a matching confirmed action draft.
class AgentExecuteDriveShareCapability implements AgentCapabilityExecutor {
  const AgentExecuteDriveShareCapability(
    this.runRepository,
    this.driveWriteClient,
  );

  final AgentRunRepository runRepository;
  final DriveWriteClient driveWriteClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_execute_drive_share',
    egress: [
      AgentEgressField(
        argument: 'item_uuid',
        kind: AgentEgressKind.connectorWrite,
      ),
      AgentEgressField(
        argument: 'share_type',
        kind: AgentEgressKind.connectorWrite,
      ),
      AgentEgressField(argument: 'role', kind: AgentEgressKind.connectorWrite),
      AgentEgressField(
        argument: 'recipient_email',
        kind: AgentEgressKind.connectorWrite,
      ),
      AgentEgressField(
        argument: 'domain',
        kind: AgentEgressKind.connectorWrite,
      ),
      AgentEgressField(
        argument: 'allow_file_discovery',
        kind: AgentEgressKind.connectorWrite,
      ),
      AgentEgressField(
        argument: 'send_notification_email',
        kind: AgentEgressKind.connectorWrite,
      ),
    ],
    description:
        'Execute a previously confirmed Google Drive share draft. The confirmed '
        'draft binding must match exactly before any Drive mutation occurs.',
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
        'item_uuid',
        'share_type',
        'role',
      ],
      'properties': {
        'draft_id': {'type': 'string', 'maxLength': 120},
        'confirmation_token': {'type': 'string', 'maxLength': 120},
        'account_id': {'type': 'integer', 'minimum': 1},
        'item_uuid': {'type': 'string', 'maxLength': 64},
        'share_type': {
          'type': 'string',
          'enum': ['user', 'group', 'domain', 'anyone'],
        },
        'role': {
          'type': 'string',
          'enum': ['reader', 'commenter', 'writer'],
        },
        'recipient_email': {'type': 'string', 'maxLength': 254},
        'domain': {'type': 'string', 'maxLength': 253},
        'allow_file_discovery': {'type': 'boolean'},
        'send_notification_email': {'type': 'boolean'},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final request = driveShareRequest(call.arguments);
    if (request == null) return invalidDriveWriteTarget();
    final validation = await driveWriteClient.validateShare(request);
    if (!validation.ok) return driveWriteFailure(validation.errorType!);
    final binding = driveOperationBinding(
      AgentExternalActionType.driveShare,
      driveShareBindingPayload(request),
    );
    final started = await beginConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.driveShare,
      operationBindingHash: binding,
    );
    if (started != null) return started;
    final result = await driveWriteClient.share(
      request,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
    );
    if (!result.ok) {
      call.throwIfCancelled();
      return driveWriteResult(result);
    }
    final completion = await completeConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.driveShare,
      operationBindingHash: binding,
    );
    if (completion != null) return completion;
    call.throwIfCancelled();
    return driveWriteResult(result);
  }
}

/// Creates a confirmation-bound draft for moving a Drive item.
class AgentDraftDriveMoveCapability implements AgentCapabilityExecutor {
  const AgentDraftDriveMoveCapability(
    this.runRepository,
    this.driveWriteClient,
  );

  final AgentRunRepository runRepository;
  final DriveWriteClient driveWriteClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_draft_drive_move',
    description:
        'Prepare moving or renaming a locally eligible Google Drive item. This '
        'creates a sanitized external action draft and never writes to Drive.',
    requiredPermissionCategory: AgentPermissionCategory.connectorExternalWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    requiredPermissionCategories: [
      AgentPermissionCategory.connectorMetadataRead,
      AgentPermissionCategory.connectorExternalWrite,
    ],
    parameters: {
      'type': 'object',
      'required': ['account_id', 'item_uuid'],
      'properties': {
        'account_id': {'type': 'integer', 'minimum': 1},
        'item_uuid': {'type': 'string', 'maxLength': 64},
        'destination_folder_item_uuid': {'type': 'string', 'maxLength': 64},
        'new_name': {'type': 'string', 'maxLength': 120},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final request = driveMoveRequest(call.arguments);
    if (request == null) return invalidDriveWriteTarget();
    final validation = await driveWriteClient.validateMove(request);
    if (!validation.ok) return driveWriteFailure(validation.errorType!);
    final payload = driveMoveBindingPayload(request);
    final binding = driveOperationBinding(
      AgentExternalActionType.driveMove,
      payload,
    );
    final draft = await runRepository.createExternalActionDraft(
      runId: call.run.id,
      provider: driveExternalActionProvider,
      actionType: AgentExternalActionType.driveMove,
      targetSummary: driveItemTargetSummary(validation.item),
      riskLevel: AgentExternalActionRiskLevel.high,
      sanitizedPayloadSummary: driveMoveSummary(request),
      expiresAt: DateTime.now().toUtc().add(driveDraftTtl),
      operationBindingHash: binding,
    );
    return AgentCapabilityResult.ok(
      driveDraftResult(draft, operationBindingHash: binding),
    );
  }
}

/// Moves a Drive item only from a matching confirmed action draft.
class AgentExecuteDriveMoveCapability implements AgentCapabilityExecutor {
  const AgentExecuteDriveMoveCapability(
    this.runRepository,
    this.driveWriteClient,
  );

  final AgentRunRepository runRepository;
  final DriveWriteClient driveWriteClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_execute_drive_move',
    egress: [
      AgentEgressField(
        argument: 'item_uuid',
        kind: AgentEgressKind.connectorWrite,
      ),
      AgentEgressField(
        argument: 'destination_folder_item_uuid',
        kind: AgentEgressKind.connectorWrite,
      ),
      AgentEgressField(
        argument: 'new_name',
        kind: AgentEgressKind.connectorWrite,
      ),
    ],
    description:
        'Execute a previously confirmed Google Drive move or rename draft.',
    requiredPermissionCategory: AgentPermissionCategory.connectorExternalWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.expensive,
    requiredPermissionCategories: [
      AgentPermissionCategory.connectorMetadataRead,
      AgentPermissionCategory.connectorExternalWrite,
    ],
    parameters: {
      'type': 'object',
      'required': ['draft_id', 'confirmation_token', 'account_id', 'item_uuid'],
      'properties': {
        'draft_id': {'type': 'string', 'maxLength': 120},
        'confirmation_token': {'type': 'string', 'maxLength': 120},
        'account_id': {'type': 'integer', 'minimum': 1},
        'item_uuid': {'type': 'string', 'maxLength': 64},
        'destination_folder_item_uuid': {'type': 'string', 'maxLength': 64},
        'new_name': {'type': 'string', 'maxLength': 120},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final request = driveMoveRequest(call.arguments);
    if (request == null) return invalidDriveWriteTarget();
    final validation = await driveWriteClient.validateMove(request);
    if (!validation.ok) return driveWriteFailure(validation.errorType!);
    final binding = driveOperationBinding(
      AgentExternalActionType.driveMove,
      driveMoveBindingPayload(request),
    );
    final started = await beginConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.driveMove,
      operationBindingHash: binding,
    );
    if (started != null) return started;
    final result = await driveWriteClient.move(
      request,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
    );
    if (!result.ok) {
      call.throwIfCancelled();
      return driveWriteResult(result);
    }
    final completion = await completeConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.driveMove,
      operationBindingHash: binding,
    );
    if (completion != null) return completion;
    call.throwIfCancelled();
    return driveWriteResult(result);
  }
}

/// Creates a confirmation-bound draft for deleting a Drive item.
class AgentDraftDriveDeleteCapability implements AgentCapabilityExecutor {
  const AgentDraftDriveDeleteCapability(
    this.runRepository,
    this.driveWriteClient,
  );

  final AgentRunRepository runRepository;
  final DriveWriteClient driveWriteClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_draft_drive_delete',
    description:
        'Prepare trashing or deleting a locally eligible Google Drive item. '
        'This creates a sanitized external action draft and never writes to '
        'Drive.',
    requiredPermissionCategory: AgentPermissionCategory.connectorExternalWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    requiredPermissionCategories: [
      AgentPermissionCategory.connectorMetadataRead,
      AgentPermissionCategory.connectorExternalWrite,
    ],
    parameters: {
      'type': 'object',
      'required': ['account_id', 'item_uuid', 'delete_mode'],
      'properties': {
        'account_id': {'type': 'integer', 'minimum': 1},
        'item_uuid': {'type': 'string', 'maxLength': 64},
        'delete_mode': {
          'type': 'string',
          'enum': ['trash', 'delete'],
        },
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final request = driveDeleteRequest(call.arguments);
    if (request == null) return invalidDriveWriteTarget();
    final validation = await driveWriteClient.validateDelete(request);
    if (!validation.ok) return driveWriteFailure(validation.errorType!);
    final binding = driveOperationBinding(
      AgentExternalActionType.driveDelete,
      driveDeleteBindingPayload(request),
    );
    final draft = await runRepository.createExternalActionDraft(
      runId: call.run.id,
      provider: driveExternalActionProvider,
      actionType: AgentExternalActionType.driveDelete,
      targetSummary: driveItemTargetSummary(validation.item),
      riskLevel: request.deleteMode == 'delete'
          ? AgentExternalActionRiskLevel.critical
          : AgentExternalActionRiskLevel.high,
      sanitizedPayloadSummary: driveDeleteSummary(request),
      expiresAt: DateTime.now().toUtc().add(driveDraftTtl),
      operationBindingHash: binding,
    );
    return AgentCapabilityResult.ok(
      driveDraftResult(draft, operationBindingHash: binding),
    );
  }
}

/// Deletes a Drive item only from a matching confirmed action draft.
class AgentExecuteDriveDeleteCapability implements AgentCapabilityExecutor {
  const AgentExecuteDriveDeleteCapability(
    this.runRepository,
    this.driveWriteClient,
  );

  final AgentRunRepository runRepository;
  final DriveWriteClient driveWriteClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_execute_drive_delete',
    egress: [
      AgentEgressField(
        argument: 'item_uuid',
        kind: AgentEgressKind.connectorWrite,
      ),
      AgentEgressField(
        argument: 'delete_mode',
        kind: AgentEgressKind.connectorWrite,
      ),
    ],
    description:
        'Execute a previously confirmed Google Drive trash/delete draft.',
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
        'item_uuid',
        'delete_mode',
      ],
      'properties': {
        'draft_id': {'type': 'string', 'maxLength': 120},
        'confirmation_token': {'type': 'string', 'maxLength': 120},
        'account_id': {'type': 'integer', 'minimum': 1},
        'item_uuid': {'type': 'string', 'maxLength': 64},
        'delete_mode': {
          'type': 'string',
          'enum': ['trash', 'delete'],
        },
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final request = driveDeleteRequest(call.arguments);
    if (request == null) return invalidDriveWriteTarget();
    final validation = await driveWriteClient.validateDelete(request);
    if (!validation.ok) return driveWriteFailure(validation.errorType!);
    final binding = driveOperationBinding(
      AgentExternalActionType.driveDelete,
      driveDeleteBindingPayload(request),
    );
    final started = await beginConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.driveDelete,
      operationBindingHash: binding,
    );
    if (started != null) return started;
    final result = await driveWriteClient.delete(
      request,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
    );
    if (!result.ok) {
      call.throwIfCancelled();
      return driveWriteResult(result);
    }
    final completion = await completeConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.driveDelete,
      operationBindingHash: binding,
    );
    if (completion != null) return completion;
    call.throwIfCancelled();
    return driveWriteResult(result);
  }
}
