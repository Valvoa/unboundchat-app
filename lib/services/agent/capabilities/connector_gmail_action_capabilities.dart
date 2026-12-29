// SPDX-License-Identifier: MIT
part of '../agent_capability_kernel.dart';

/// Creates a confirmation-bound action draft for saving a Gmail draft.
class AgentDraftGmailDraftCreateCapability extends WorkspaceCapability {
  const AgentDraftGmailDraftCreateCapability(
    this.runRepository,
    super.workspaceRepository,
    this.gmailDraftCreateClient,
  );

  final AgentRunRepository runRepository;
  final GmailDraftCreateClient gmailDraftCreateClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_draft_gmail_draft_create',
    description:
        'Prepare creation of a Gmail provider draft from a reviewed local '
        'email draft artifact. This creates a sanitized external action draft '
        'and never calls Gmail. Use the returned draft_id and '
        'confirmation_token only with the matching execute capability after '
        'the user confirms the preview.',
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
    final request = await gmailDraftCreateRequest(call, this);
    if (request.error != null) return request.error!;
    final validation = await gmailDraftCreateClient.validateCreateDraft(
      request.request!,
    );
    if (!validation.ok) {
      return gmailDraftCreateFailure(validation.errorType!);
    }
    final draft = await runRepository.createExternalActionDraft(
      runId: call.run.id,
      provider: agentEmailProviderDraftActionProvider,
      actionType: AgentExternalActionType.emailProviderDraftCreate,
      targetSummary: request.targetSummary!,
      riskLevel: AgentExternalActionRiskLevel.medium,
      sanitizedPayloadSummary: request.payloadSummary!,
      expiresAt: DateTime.now().toUtc().add(gmailDraftTtl),
      operationBindingHash: request.operationBindingHash,
    );
    await updateGmailDraftArtifactMetadata(
      workspaceRepository: workspaceRepository,
      call: call,
      file: request.file!,
      draft: request.emailDraft!,
      accountId: request.request!.accountId,
      actionDraftId: draft.id,
      operationBindingHash: request.operationBindingHash!,
    );
    return AgentCapabilityResult.ok(
      gmailDraftActionResult(
        draft,
        operationBindingHash: request.operationBindingHash!,
      ),
    );
  }
}

/// Saves a Gmail draft only when its reviewed local artifact binding matches.
class AgentExecuteGmailDraftCreateCapability extends WorkspaceCapability {
  const AgentExecuteGmailDraftCreateCapability(
    this.runRepository,
    super.workspaceRepository,
    this.gmailDraftCreateClient,
  );

  final AgentRunRepository runRepository;
  final GmailDraftCreateClient gmailDraftCreateClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_execute_gmail_draft_create',
    egress: [
      AgentEgressField(
        argument: 'file_id',
        kind: AgentEgressKind.connectorWrite,
      ),
    ],
    description:
        'Create a Gmail provider-side draft from a previously confirmed local '
        'email draft. The provider, account, local artifact, and reviewed '
        'draft content must match the confirmed action binding exactly before '
        'Gmail is called. This never sends email.',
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
    final request = await gmailDraftCreateRequest(call, this);
    if (request.error != null) return request.error!;
    final validation = await gmailDraftCreateClient.validateCreateDraft(
      request.request!,
    );
    if (!validation.ok) {
      return gmailDraftCreateFailure(validation.errorType!);
    }
    late final DateTime executionStartedAt;
    final started = await beginConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.emailProviderDraftCreate,
      operationBindingHash: request.operationBindingHash!,
      provider: agentEmailProviderDraftActionProvider,
      failurePrefix: 'Gmail draft creation',
      onStarted: (value) => executionStartedAt = value,
    );
    if (started != null) return started;
    Future<AgentFault?> settle(String errorType) =>
        settleConfirmedDraftAfterFailedDispatch(
          runRepository: runRepository,
          call: call,
          actionType: AgentExternalActionType.emailProviderDraftCreate,
          provider: agentEmailProviderDraftActionProvider,
          executionStartedAt: executionStartedAt,
          errorType: errorType,
        );
    final GmailDraftCreateResult result;
    try {
      result = await gmailDraftCreateClient.createDraft(
        request.request!,
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
      );
    } catch (error) {
      final unsaved = await settle(AgentFaultClassifier.exception(error).code);
      if (error is AgentCapabilityCancelledException) rethrow;
      call.throwIfCancelled();
      return _unsettledDispatchException(error, unsaved);
    }
    if (!result.ok) {
      final fault = await settle(result.errorType!.storageValue);
      call.throwIfCancelled();
      return withUnsettledDispatchFault(gmailDraftCreateResult(result), fault);
    }
    final completion = await completeConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.emailProviderDraftCreate,
      operationBindingHash: request.operationBindingHash!,
      provider: agentEmailProviderDraftActionProvider,
      failurePrefix: 'Gmail draft creation',
    );
    if (completion != null) return completion;
    call.throwIfCancelled();

    final providerDraft = request.emailDraft!.copyWith(
      status: AgentEmailDraftStatus.providerDraftCreated,
    );
    await updateGmailDraftArtifactMetadata(
      workspaceRepository: workspaceRepository,
      call: call,
      file: request.file!,
      draft: providerDraft,
      accountId: request.request!.accountId,
      actionDraftId: call.arguments['draft_id']!.toString(),
      operationBindingHash: request.operationBindingHash!,
    );
    return gmailDraftCreateResult(result);
  }
}

/// Creates a confirmation-bound action draft for sending a local email draft.
class AgentDraftGmailSendCapability extends WorkspaceCapability {
  const AgentDraftGmailSendCapability(
    this.runRepository,
    super.workspaceRepository,
    this.gmailSendClient,
  );

  final AgentRunRepository runRepository;
  final GmailSendClient gmailSendClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_draft_gmail_send',
    description:
        'Prepare sending a Gmail message from a reviewed local email draft '
        'artifact. This creates a sanitized high-risk external action draft '
        'and never calls Gmail. Use the returned draft_id and '
        'confirmation_token only with the matching execute capability after '
        'the user confirms the final preview.',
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
    final request = await gmailSendRequest(call, this);
    if (request.error != null) return request.error!;
    final validation = await gmailSendClient.validateSend(request.request!);
    if (!validation.ok) {
      return gmailSendFailure(validation.errorType!);
    }
    final matchKeys = agentEmailMatchKeys(request.emailDraft!);
    final repeats = await runRepository.hasUnsettledEmailSend(
      matchKeys: matchKeys,
      operationBindingHash: request.operationBindingHash!,
    );
    final draft = await runRepository.createExternalActionDraft(
      runId: call.run.id,
      provider: agentEmailProviderDraftActionProvider,
      actionType: AgentExternalActionType.emailSend,
      targetSummary: request.targetSummary!,
      // Critical actions wait for a person in every autonomy mode.
      riskLevel: repeats
          ? AgentExternalActionRiskLevel.critical
          : AgentExternalActionRiskLevel.high,
      sanitizedPayloadSummary: request.payloadSummary!,
      expiresAt: DateTime.now().toUtc().add(gmailSendTtl),
      operationBindingHash: request.operationBindingHash,
      context: {
        ...matchKeys,
        if (repeats) agentRepeatsUnknownEmailSendKey: true,
      },
    );
    if (repeats) logRepeatedEmailSend(call, 'repeat_needs_person');
    await updateGmailSendArtifactMetadata(
      workspaceRepository: workspaceRepository,
      call: call,
      file: request.file!,
      draft: request.emailDraft!,
      accountId: request.request!.accountId,
      actionDraftId: draft.id,
      operationBindingHash: request.operationBindingHash!,
    );
    return AgentCapabilityResult.ok(
      gmailDraftActionResult(
        draft,
        operationBindingHash: request.operationBindingHash!,
      ),
    );
  }
}

/// Sends Gmail only when the confirmed provider, account, and content still match.
class AgentExecuteGmailSendCapability extends WorkspaceCapability {
  const AgentExecuteGmailSendCapability(
    this.runRepository,
    super.workspaceRepository,
    this.gmailSendClient,
  );

  final AgentRunRepository runRepository;
  final GmailSendClient gmailSendClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_execute_gmail_send',
    egress: [
      AgentEgressField(
        argument: 'file_id',
        kind: AgentEgressKind.connectorWrite,
      ),
    ],
    description:
        'Send a Gmail message from a previously confirmed local email draft. '
        'The provider, account, local artifact, and reviewed draft content '
        'must match the confirmed action binding exactly before Gmail is '
        'called. Sending is irreversible.',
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
    final request = await gmailSendRequest(call, this);
    if (request.error != null) return request.error!;
    final validation = await gmailSendClient.validateSend(request.request!);
    if (!validation.ok) {
      return gmailSendFailure(validation.errorType!);
    }
    late final DateTime executionStartedAt;
    final started = await beginConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.emailSend,
      operationBindingHash: request.operationBindingHash!,
      provider: agentEmailProviderDraftActionProvider,
      failurePrefix: 'Gmail send',
      emailMatchKeys: agentEmailMatchKeys(request.emailDraft!),
      onStarted: (value) => executionStartedAt = value,
    );
    if (started != null) return started;
    var saved = false;
    Future<AgentFault?> settle(String errorType, {bool provenUnsent = false}) =>
        settleConfirmedDraftAfterFailedDispatch(
          runRepository: runRepository,
          call: call,
          actionType: AgentExternalActionType.emailSend,
          provider: agentEmailProviderDraftActionProvider,
          executionStartedAt: executionStartedAt,
          errorType: errorType,
          provenUnsent: provenUnsent,
          onSaved: () => saved = true,
        );
    final GmailSendResult result;
    try {
      result = await gmailSendClient.send(
        request.request!,
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
      );
    } catch (error) {
      final unsaved = await settle(AgentFaultClassifier.exception(error).code);
      if (error is AgentCapabilityCancelledException) rethrow;
      call.throwIfCancelled();
      return _unsettledDispatchException(error, unsaved);
    }
    if (!result.ok) {
      final errorType = result.errorType!;
      final fault = await settle(
        errorType.storageValue,
        provenUnsent: errorType.provesUnsent,
      );
      call.throwIfCancelled();
      if (errorType.provesUnsent && saved) return gmailSendResult(result);
      final category = classifyAgentFailureToken(errorType.storageValue);
      final failed =
          category?.recoveryAction ==
              AgentFailureRecoveryAction.reconnectAccount
          ? GmailSendResult(
              data: {
                ...result.data,
                agentFailureCategoryResultKey: category!.jsonName,
                agentFailureRecoveryActionResultKey:
                    category.recoveryAction.jsonName,
              },
              errorType: errorType,
            )
          : result;
      return withUnsettledDispatchFault(gmailSendResult(failed), fault);
    }
    final completion = await completeConfirmedDraftExecution(
      runRepository: runRepository,
      call: call,
      actionType: AgentExternalActionType.emailSend,
      operationBindingHash: request.operationBindingHash!,
      provider: agentEmailProviderDraftActionProvider,
      failurePrefix: 'Gmail send',
    );
    if (completion != null) return completion;
    call.throwIfCancelled();

    final sentDraft = request.emailDraft!.copyWith(
      status: AgentEmailDraftStatus.sent,
    );
    await updateGmailSendArtifactMetadata(
      workspaceRepository: workspaceRepository,
      call: call,
      file: request.file!,
      draft: sentDraft,
      accountId: request.request!.accountId,
      actionDraftId: call.arguments['draft_id']!.toString(),
      operationBindingHash: request.operationBindingHash!,
    );
    return gmailSendResult(result);
  }
}

/// Keeps the cause of a client exception, as the kernel would report it, and
/// marks its effect as uncertain. Rethrowing would lose that the provider may
/// already have acted. The exception's own text stays out of the error,
/// because it can advise a retry.
AgentCapabilityResult _unsettledDispatchException(
  Object error,
  AgentFault? unsaved,
) {
  final fault = AgentFaultClassifier.exception(
    error,
    origin: 'kernel.executor',
  );
  final cause = error is DioException ? error.error : error;
  return AgentCapabilityResult(
    data: {
      'error_type': fault.code,
      'error_code': error is LoggableError ? error.errorCode : fault.code,
      ...unsettledDispatchData(unsaved),
    },
    error:
        'Capability failed: ${fault.code}. '
        '${unsettledDispatchWarning(unsaved)}',
    admissionFailure: cause is AiTransferAdmissionException
        ? cause.reason
        : null,
    faultCode: fault.code,
    faultStage: fault.stage.name,
    errorCause: fault.message,
    errorOrigin: fault.origin,
    policyDenied: fault.policyDenied,
    unknownEffect: true,
  );
}
