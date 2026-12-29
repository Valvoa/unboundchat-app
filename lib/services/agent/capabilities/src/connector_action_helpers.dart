// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart' show sha256;
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../../../features/agent/data/repositories/agent_workspace_repository.dart';
import '../../../../features/agent/domain/agent_calendar_event_draft.dart';
import '../../../../features/agent/domain/agent_calendar_event_provider_action.dart';
import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/agent/domain/agent_connector_auth_recovery.dart';
import '../../../../features/agent/domain/agent_email_draft.dart';
import '../../../../features/agent/domain/agent_email_draft_provider_action.dart';
import '../../../../features/agent/domain/agent_external_action_draft.dart';
import '../../../../features/connectors/data/google/google_connector_calendar_read_client.dart';
import '../../../../features/connectors/data/google/google_connector_calendar_write_client.dart';
import '../../../../features/connectors/data/google/google_connector_drive_write_client.dart';
import '../../../../features/connectors/data/google/google_connector_gmail_draft_client.dart';
import '../../../../features/connectors/data/google/google_connector_gmail_send_client.dart';
import '../../../../features/connectors/data/repositories/connector_metadata_repository.dart';
import '../../../../features/connectors/domain/models/connector_models.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../../trace/agent_fault_classifier.dart';
import 'workspace_capability.dart';
import 'connector_read_import_helpers.dart';

const driveExternalActionProvider = 'google-drive';
const projectFileExternalActionProvider = 'project-vault';
const calendarDraftTtl = Duration(minutes: 10);
const driveDraftTtl = Duration(minutes: 10);
const gmailDraftTtl = Duration(minutes: 10);
const gmailSendTtl = Duration(minutes: 10);
const projectFileTombstoneTtl = Duration(minutes: 10);

String projectFileTombstoneBinding({
  required Project project,
  required ProjectFile file,
}) {
  return agentExternalActionOperationBindingHash(
    provider: projectFileExternalActionProvider,
    actionType: AgentExternalActionType.projectFileTombstone,
    payload: {
      'project_id': project.id,
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'current_revision': file.currentRevision,
    },
  );
}

Map<String, dynamic> projectFileTombstoneDraftResult(
  AgentExternalActionDraft draft, {
  required ProjectFile file,
  required String operationBindingHash,
}) {
  return {
    'status': 'pending_confirmation',
    'draft_status': draft.status.jsonName,
    'draft_id': draft.id,
    'confirmation_token': draft.confirmationToken,
    'provider': projectFileExternalActionProvider,
    'action_type': draft.actionType.jsonName,
    'risk_level': draft.riskLevel.jsonName,
    'file_id': file.syncId ?? file.id.toString(),
    'file_name': file.fileName,
    'current_revision': file.currentRevision,
    'mode': 'tombstone',
    'expires_in_seconds': draft.expiresAt
        .difference(DateTime.now().toUtc())
        .inSeconds
        .clamp(0, 86400),
    'operation_binding_hash': operationBindingHash,
  };
}

/// A Drive upload request with confirmation summaries or a validation error.
class DriveUploadBuildResult {
  const DriveUploadBuildResult({
    this.request,
    this.bindingPayload,
    this.targetSummary,
    this.payloadSummary,
    this.error,
  });

  final DriveUploadRequest? request;
  final Map<String, dynamic>? bindingPayload;
  final String? targetSummary;
  final String? payloadSummary;
  final AgentCapabilityResult? error;
}

Future<DriveUploadBuildResult> driveUploadDraftRequest(
  AgentCapabilityCall call,
  WorkspaceCapability capability, {
  bool execution = false,
}) async {
  final accountId = positiveIntArgument(call.arguments['account_id']);
  if (accountId == null) {
    return DriveUploadBuildResult(error: invalidDriveWriteTarget());
  }
  final resolved = await capability.resolveFile(call);
  final file = resolved.file;
  if (file == null) {
    return DriveUploadBuildResult(
      error: driveWriteFailure(DriveWriteErrorType.invalidTarget),
    );
  }
  final driveFileName = _driveWriteFileName(
    call.arguments['drive_file_name'],
    fallback: file.fileName,
  );
  if (driveFileName == null) {
    return DriveUploadBuildResult(
      error: driveWriteFailure(DriveWriteErrorType.invalidPayload),
    );
  }
  final folderUuid = _optionalConnectorItemUuid(
    call.arguments['parent_folder_item_uuid'],
  );
  if (call.arguments.containsKey('parent_folder_item_uuid') &&
      folderUuid == null) {
    return DriveUploadBuildResult(
      error: driveWriteFailure(DriveWriteErrorType.invalidTarget),
    );
  }
  if (file.fileSize <= 0 || file.fileSize > maxDriveWriteBytes) {
    return DriveUploadBuildResult(
      error: driveWriteFailure(DriveWriteErrorType.invalidPayload),
    );
  }
  final sourceBytes = execution
      ? call.preparedEgressBytes['file_id']
      : await capability.workspaceRepository.readStoredFileBytes(
          runId: call.run.id,
          fileId: file.id,
        );
  call.throwIfCancelled();
  if (sourceBytes == null) {
    return DriveUploadBuildResult(
      error: driveWriteFailure(DriveWriteErrorType.invalidTarget),
    );
  }
  // Approval commits to a revision and its exact bytes. During execution the
  // sealed copy is both hashed and sent; rereading storage would miss a change
  // to the already prepared egress payload.
  final bytes = List<int>.unmodifiable(sourceBytes);
  if (bytes.length != file.fileSize) {
    return DriveUploadBuildResult(
      error: driveWriteFailure(DriveWriteErrorType.invalidPayload),
    );
  }
  final mimeType = _safeDriveWriteMime(file.mimeType);
  final payload = {
    'account_id': accountId,
    'workspace_file_id': file.syncId ?? file.id.toString(),
    'drive_file_name': driveFileName,
    'mime_type': mimeType,
    'byte_count': bytes.length,
    'workspace_file_revision': file.localRevision,
    'content_sha256': sha256.convert(bytes).toString(),
    'parent_folder_item_uuid': ?folderUuid,
  };
  final request = DriveUploadRequest(
    accountId: accountId,
    fileName: driveFileName,
    mimeType: mimeType,
    declaredByteCount: bytes.length,
    bytes: execution ? bytes : const [],
    parentFolderItemUuid: folderUuid,
    idempotencyKey: driveOperationBinding(
      AgentExternalActionType.driveUpload,
      payload,
    ),
  );
  return DriveUploadBuildResult(
    request: request,
    bindingPayload: payload,
    targetSummary: 'Drive account $accountId, workspace file ${file.fileName}',
    payloadSummary:
        'Upload workspace file as $driveFileName; '
        'size ${file.fileSize} bytes; MIME $mimeType.',
  );
}

Future<DriveUploadBuildResult> driveUploadExecuteRequest(
  AgentCapabilityCall call,
  WorkspaceCapability capability,
) async {
  return driveUploadDraftRequest(call, capability, execution: true);
}

DriveShareRequest? driveShareRequest(Map<String, dynamic> arguments) {
  final accountId = positiveIntArgument(arguments['account_id']);
  final itemUuid = safeConnectorItemUuid(arguments['item_uuid']);
  final shareType = _safeDriveToken(arguments['share_type'], maxChars: 16);
  final role = _safeDriveToken(arguments['role'], maxChars: 16);
  if (accountId == null ||
      itemUuid == null ||
      shareType == null ||
      role == null) {
    return null;
  }
  return DriveShareRequest(
    accountId: accountId,
    itemUuid: itemUuid,
    shareType: shareType,
    role: role,
    recipientEmail: _safeDriveEmail(arguments['recipient_email']),
    domain: _safeDriveDomain(arguments['domain']),
    allowFileDiscovery: _boolArgument(arguments['allow_file_discovery']),
    sendNotificationEmail: _boolArgument(arguments['send_notification_email']),
  );
}

DriveMoveRequest? driveMoveRequest(Map<String, dynamic> arguments) {
  final accountId = positiveIntArgument(arguments['account_id']);
  final itemUuid = safeConnectorItemUuid(arguments['item_uuid']);
  if (accountId == null || itemUuid == null) return null;
  final destination = _optionalConnectorItemUuid(
    arguments['destination_folder_item_uuid'],
  );
  if (arguments.containsKey('destination_folder_item_uuid') &&
      destination == null) {
    return null;
  }
  final newName = _optionalDriveWriteFileName(arguments['new_name']);
  if (arguments.containsKey('new_name') &&
      (arguments['new_name']?.toString().trim().isNotEmpty == true) &&
      newName == null) {
    return null;
  }
  if (destination == null && newName == null) return null;
  return DriveMoveRequest(
    accountId: accountId,
    itemUuid: itemUuid,
    destinationFolderItemUuid: destination,
    newName: newName,
  );
}

DriveDeleteRequest? driveDeleteRequest(Map<String, dynamic> arguments) {
  final accountId = positiveIntArgument(arguments['account_id']);
  final itemUuid = safeConnectorItemUuid(arguments['item_uuid']);
  final mode = _safeDriveToken(arguments['delete_mode'], maxChars: 16);
  if (accountId == null || itemUuid == null || mode == null) return null;
  if (mode != 'trash' && mode != 'delete') return null;
  return DriveDeleteRequest(
    accountId: accountId,
    itemUuid: itemUuid,
    deleteMode: mode,
  );
}

Map<String, dynamic> driveShareBindingPayload(DriveShareRequest request) {
  return {
    'account_id': request.accountId,
    'item_uuid': request.itemUuid,
    'share_type': request.shareType,
    'role': request.role,
    if (request.recipientEmail != null)
      'recipient_email_hash': _sha256Hex(request.recipientEmail!),
    if (request.domain != null) 'domain': request.domain,
    'allow_file_discovery': request.allowFileDiscovery == true,
    'send_notification_email': request.sendNotificationEmail == true,
  };
}

Map<String, dynamic> driveMoveBindingPayload(DriveMoveRequest request) {
  return {
    'account_id': request.accountId,
    'item_uuid': request.itemUuid,
    if (request.destinationFolderItemUuid != null)
      'destination_folder_item_uuid': request.destinationFolderItemUuid,
    if (request.newName != null) 'new_name': request.newName,
  };
}

Map<String, dynamic> driveDeleteBindingPayload(DriveDeleteRequest request) {
  return {
    'account_id': request.accountId,
    'item_uuid': request.itemUuid,
    'delete_mode': request.deleteMode,
  };
}

String driveOperationBinding(
  AgentExternalActionType actionType,
  Map<String, dynamic> payload,
) {
  return agentExternalActionOperationBindingHash(
    provider: driveExternalActionProvider,
    actionType: actionType,
    payload: payload,
  );
}

/// A Calendar create request with its reviewed draft and confirmation context.
class CalendarCreateBuildResult {
  const CalendarCreateBuildResult({
    this.request,
    this.file,
    this.eventDraft,
    this.operationBindingHash,
    this.context,
    this.targetSummary,
    this.payloadSummary,
    this.error,
  });

  final CalendarEventCreateRequest? request;
  final AgentWorkspaceFile? file;
  final AgentCalendarEventDraft? eventDraft;
  final String? operationBindingHash;
  final Map<String, dynamic>? context;
  final String? targetSummary;
  final String? payloadSummary;
  final AgentCapabilityResult? error;
}

/// A Calendar update request with its reviewed draft and target event.
class CalendarUpdateBuildResult {
  const CalendarUpdateBuildResult({
    this.request,
    this.file,
    this.eventDraft,
    this.item,
    this.operationBindingHash,
    this.context,
    this.targetSummary,
    this.payloadSummary,
    this.error,
  });

  final CalendarEventUpdateRequest? request;
  final AgentWorkspaceFile? file;
  final AgentCalendarEventDraft? eventDraft;
  final ConnectorItem? item;
  final String? operationBindingHash;
  final Map<String, dynamic>? context;
  final String? targetSummary;
  final String? payloadSummary;
  final AgentCapabilityResult? error;
}

/// A Calendar delete request with its target event and confirmation context.
class CalendarDeleteBuildResult {
  const CalendarDeleteBuildResult({
    this.request,
    this.item,
    this.operationBindingHash,
    this.context,
    this.targetSummary,
    this.payloadSummary,
    this.error,
  });

  final CalendarEventDeleteRequest? request;
  final ConnectorItem? item;
  final String? operationBindingHash;
  final Map<String, dynamic>? context;
  final String? targetSummary;
  final String? payloadSummary;
  final AgentCapabilityResult? error;
}

Future<CalendarCreateBuildResult> calendarCreateRequest(
  AgentCapabilityCall call,
  WorkspaceCapability capability,
  ConnectorMetadataRepository metadataRepository,
) async {
  final accountId = positiveIntArgument(call.arguments['account_id']);
  if (accountId == null) {
    return CalendarCreateBuildResult(
      error: _calendarWriteFailure(CalendarWriteErrorType.invalidTarget),
    );
  }
  final account = await findCalendarAccount(metadataRepository, accountId);
  if (account == null || !isConnectedCalendarAccount(account)) {
    return CalendarCreateBuildResult(
      error: _calendarAccountUnavailable(account),
    );
  }
  final resolved = await capability.resolveFile(call);
  final file = resolved.file;
  if (file == null || file.kind != AgentWorkspaceFileKind.artifact) {
    return CalendarCreateBuildResult(
      error: _calendarWriteFailure(CalendarWriteErrorType.invalidTarget),
    );
  }
  final parsed = _calendarEventDraftFromFile(
    file,
    preparedBytes: call.preparedEgressBytes['file_id'],
  );
  if (parsed == null ||
      parsed.status != AgentCalendarEventDraftStatus.ready ||
      !parsed.validate().isValid) {
    return CalendarCreateBuildResult(
      error: _calendarWriteFailure(CalendarWriteErrorType.invalidPayload),
    );
  }
  final calendarAlias = normalizeGoogleCalendarAlias(
    parsed.calendarTargetAlias,
  );
  if (parsed.calendarTargetAlias != null && calendarAlias == null) {
    return CalendarCreateBuildResult(
      error: _calendarWriteFailure(CalendarWriteErrorType.invalidPayload),
    );
  }
  final artifactId = file.syncId ?? file.id.toString();
  final binding = agentCalendarEventCreateBindingHash(
    accountId: accountId,
    artifactId: artifactId,
    draft: parsed,
  );
  return CalendarCreateBuildResult(
    request: CalendarEventCreateRequest(
      accountId: accountId,
      accountRef: account.accountUuid,
      draft: parsed,
      calendarIdAlias: calendarAlias,
      idempotencyKey: binding,
    ),
    file: file,
    eventDraft: parsed,
    operationBindingHash: binding,
    context: agentCalendarActionContext(
      accountId: accountId,
      artifactId: artifactId,
    ),
    targetSummary: 'Calendar account $accountId, local event draft $artifactId',
    payloadSummary:
        'Create Calendar event from reviewed local draft; '
        'attendees ${parsed.attendeeCount}; '
        'duration ${parsed.durationMinutes ?? 0} minutes; '
        'provider notifications disabled.',
  );
}

Future<CalendarUpdateBuildResult> calendarUpdateRequest(
  AgentCapabilityCall call,
  WorkspaceCapability capability,
  ConnectorMetadataRepository metadataRepository,
) async {
  final accountId = positiveIntArgument(call.arguments['account_id']);
  final eventItemUuid = safeConnectorItemUuid(
    call.arguments['event_item_uuid'],
  );
  if (accountId == null || eventItemUuid == null) {
    return CalendarUpdateBuildResult(
      error: _calendarWriteFailure(CalendarWriteErrorType.invalidTarget),
    );
  }
  final account = await findCalendarAccount(metadataRepository, accountId);
  if (account == null || !isConnectedCalendarAccount(account)) {
    return CalendarUpdateBuildResult(
      error: _calendarAccountUnavailable(account),
    );
  }
  final item = await _calendarActionEventItem(
    metadataRepository,
    accountId: accountId,
    eventItemUuid: eventItemUuid,
  );
  if (item == null) {
    return CalendarUpdateBuildResult(
      error: _calendarWriteFailure(CalendarWriteErrorType.invalidTarget),
    );
  }
  final resolved = await capability.resolveFile(call);
  final file = resolved.file;
  if (file == null || file.kind != AgentWorkspaceFileKind.artifact) {
    return CalendarUpdateBuildResult(
      error: _calendarWriteFailure(CalendarWriteErrorType.invalidTarget),
    );
  }
  final parsed = _calendarEventDraftFromFile(
    file,
    preparedBytes: call.preparedEgressBytes['file_id'],
  );
  if (parsed == null ||
      parsed.status != AgentCalendarEventDraftStatus.ready ||
      !parsed.validate().isValid) {
    return CalendarUpdateBuildResult(
      error: _calendarWriteFailure(CalendarWriteErrorType.invalidPayload),
    );
  }
  final requestedAlias = normalizeGoogleCalendarAlias(
    parsed.calendarTargetAlias,
  );
  final itemAlias = normalizeGoogleCalendarAlias(
    decodeConnectorItemMetadata(item.metadata)['calendarIdAlias'],
  );
  if (parsed.calendarTargetAlias != null && requestedAlias == null) {
    return CalendarUpdateBuildResult(
      error: _calendarWriteFailure(CalendarWriteErrorType.invalidPayload),
    );
  }
  if (requestedAlias != null &&
      itemAlias != null &&
      requestedAlias != itemAlias) {
    return CalendarUpdateBuildResult(
      error: _calendarWriteFailure(CalendarWriteErrorType.invalidPayload),
    );
  }
  final artifactId = file.syncId ?? file.id.toString();
  final binding = agentCalendarEventUpdateBindingHash(
    accountId: accountId,
    artifactId: artifactId,
    eventItemUuid: eventItemUuid,
    eventVersionToken: item.versionToken,
    draft: parsed,
  );
  return CalendarUpdateBuildResult(
    request: CalendarEventUpdateRequest(
      accountId: accountId,
      accountRef: account.accountUuid,
      eventItemUuid: eventItemUuid,
      reviewedEtag: item.versionToken,
      draft: parsed,
    ),
    file: file,
    eventDraft: parsed,
    item: item,
    operationBindingHash: binding,
    context: agentCalendarActionContext(
      accountId: accountId,
      artifactId: artifactId,
      eventItemUuid: eventItemUuid,
    ),
    targetSummary:
        'Calendar account $accountId, event $eventItemUuid, '
        'local event draft $artifactId',
    payloadSummary:
        'Update selected Calendar event from reviewed local draft; '
        'attendees ${parsed.attendeeCount}; '
        'duration ${parsed.durationMinutes ?? 0} minutes; '
        'provider notifications disabled.',
  );
}

Future<CalendarDeleteBuildResult> calendarDeleteRequest(
  AgentCapabilityCall call,
  ConnectorMetadataRepository metadataRepository,
) async {
  final accountId = positiveIntArgument(call.arguments['account_id']);
  final eventItemUuid = safeConnectorItemUuid(
    call.arguments['event_item_uuid'],
  );
  if (accountId == null || eventItemUuid == null) {
    return CalendarDeleteBuildResult(
      error: _calendarWriteFailure(CalendarWriteErrorType.invalidTarget),
    );
  }
  final account = await findCalendarAccount(metadataRepository, accountId);
  if (account == null || !isConnectedCalendarAccount(account)) {
    return CalendarDeleteBuildResult(
      error: _calendarAccountUnavailable(account),
    );
  }
  final item = await _calendarActionEventItem(
    metadataRepository,
    accountId: accountId,
    eventItemUuid: eventItemUuid,
  );
  if (item == null) {
    return CalendarDeleteBuildResult(
      error: _calendarWriteFailure(CalendarWriteErrorType.invalidTarget),
    );
  }
  final binding = agentCalendarEventDeleteBindingHash(
    accountId: accountId,
    eventItemUuid: eventItemUuid,
    eventVersionToken: item.versionToken,
  );
  return CalendarDeleteBuildResult(
    request: CalendarEventDeleteRequest(
      accountId: accountId,
      accountRef: account.accountUuid,
      eventItemUuid: eventItemUuid,
      reviewedEtag: item.versionToken,
    ),
    item: item,
    operationBindingHash: binding,
    context: agentCalendarActionContext(
      accountId: accountId,
      eventItemUuid: eventItemUuid,
    ),
    targetSummary: 'Calendar account $accountId, event $eventItemUuid',
    payloadSummary:
        'Delete the selected Calendar event; provider cancellation '
        'notifications disabled.',
  );
}

AgentCalendarEventDraft? _calendarEventDraftFromFile(
  AgentWorkspaceFile file, {
  List<int>? preparedBytes,
}) {
  if (file.mimeType?.trim().toLowerCase() != agentCalendarEventDraftMimeType) {
    return null;
  }
  final text = preparedBytes == null
      ? file.extractedText
      : utf8.decode(preparedBytes);
  if (text == null || text.trim().isEmpty) return null;
  try {
    return AgentCalendarEventDraft.fromJson(text).normalizedForSave();
  } on FormatException {
    return null;
  }
}

AgentCapabilityResult _calendarAccountUnavailable(ConnectorAccount? account) =>
    calendarWriteResult(
      CalendarWriteResult.failed(
        CalendarWriteErrorType.notConnected,
        affectedAccountRef: account?.accountUuid,
      ),
    );

Future<ConnectorItem?> _calendarActionEventItem(
  ConnectorMetadataRepository repository, {
  required int accountId,
  required String eventItemUuid,
}) async {
  final item = await repository.getItem(
    accountId: accountId,
    itemUuid: eventItemUuid,
    includeDeleted: false,
  );
  if (item == null ||
      ConnectorProviderType.fromStorageValue(item.provider) !=
          ConnectorProviderType.googleCalendar ||
      ConnectorItemKind.fromStorageValue(item.itemType) !=
          ConnectorItemKind.event ||
      item.providerItemId?.trim().isEmpty != false ||
      item.parentProviderItemId?.trim().isEmpty != false) {
    return null;
  }
  return item;
}

Future<void> updateCalendarActionArtifactMetadata({
  required AgentWorkspaceRepository workspaceRepository,
  required AgentCapabilityCall call,
  required AgentWorkspaceFile file,
  required AgentCalendarEventDraft draft,
  required int accountId,
  required String actionDraftId,
  required String operationBindingHash,
  required AgentExternalActionType actionType,
  String? eventItemUuid,
}) async {
  await workspaceRepository.updateArtifactContent(
    runId: call.run.id,
    fileId: file.id,
    content: draft.toJsonString(),
    mimeType: agentCalendarEventDraftMimeType,
    metadata: {
      ...draft.safeMetadata(),
      'generatedBy': 'agent_capability',
      ...agentCalendarProviderActionArtifactMetadata(
        draftId: sanitizeAgentExternalActionIdentifier(actionDraftId),
        operationBindingHash: operationBindingHash,
        accountId: accountId,
        actionType: actionType,
        eventItemUuid: eventItemUuid,
      ),
    },
  );
}

Map<String, dynamic> calendarDraftActionResult(
  AgentExternalActionDraft draft, {
  required String operationBindingHash,
}) {
  return {
    'status': 'pending_confirmation',
    'draft_status': draft.status.jsonName,
    'draft_id': draft.id,
    'confirmation_token': draft.confirmationToken,
    'provider': ConnectorProviderType.googleCalendar.storageValue,
    'action_type': draft.actionType.jsonName,
    'risk_level': draft.riskLevel.jsonName,
    'expires_in_seconds': draft.expiresAt
        .difference(DateTime.now().toUtc())
        .inSeconds
        .clamp(0, 86400),
    'operation_binding_hash': operationBindingHash,
  };
}

AgentCapabilityResult calendarWriteResult(CalendarWriteResult result) {
  if (result.ok) return AgentCapabilityResult.ok(result.data);
  final errorType = result.errorType!.storageValue;
  return AgentCapabilityResult(
    data: calendarAuthFailureFields(
      result.data,
      accountRef: result.affectedAccountRef,
      scopeClass: result.missingOperation?.isWriteOrSend == false
          ? AgentConnectorScopeClass.read
          : AgentConnectorScopeClass.write,
    ),
    error: 'Calendar write failed: $errorType.',
  );
}

AgentCapabilityResult _calendarWriteFailure(CalendarWriteErrorType errorType) {
  return calendarWriteResult(CalendarWriteResult.failed(errorType));
}

/// A Gmail draft request with its reviewed artifact and confirmation summaries.
class GmailDraftBuildResult {
  const GmailDraftBuildResult({
    this.request,
    this.file,
    this.emailDraft,
    this.operationBindingHash,
    this.targetSummary,
    this.payloadSummary,
    this.error,
  });

  final GmailDraftCreateRequest? request;
  final AgentWorkspaceFile? file;
  final AgentEmailDraft? emailDraft;
  final String? operationBindingHash;
  final String? targetSummary;
  final String? payloadSummary;
  final AgentCapabilityResult? error;
}

/// A Gmail send request with its reviewed artifact and confirmation summaries.
class GmailSendBuildResult {
  const GmailSendBuildResult({
    this.request,
    this.file,
    this.emailDraft,
    this.operationBindingHash,
    this.targetSummary,
    this.payloadSummary,
    this.error,
  });

  final GmailSendRequest? request;
  final AgentWorkspaceFile? file;
  final AgentEmailDraft? emailDraft;
  final String? operationBindingHash;
  final String? targetSummary;
  final String? payloadSummary;
  final AgentCapabilityResult? error;
}

Future<GmailDraftBuildResult> gmailDraftCreateRequest(
  AgentCapabilityCall call,
  WorkspaceCapability capability,
) async {
  final accountId = positiveIntArgument(call.arguments['account_id']);
  if (accountId == null) {
    return GmailDraftBuildResult(
      error: gmailDraftCreateFailure(GmailDraftCreateErrorType.invalidTarget),
    );
  }
  final resolved = await capability.resolveFile(call);
  final file = resolved.file;
  if (file == null || file.kind != AgentWorkspaceFileKind.artifact) {
    return GmailDraftBuildResult(
      error: gmailDraftCreateFailure(GmailDraftCreateErrorType.invalidTarget),
    );
  }
  final text = call.preparedEgressBytes['file_id'] == null
      ? file.extractedText
      : utf8.decode(call.preparedEgressBytes['file_id']!);
  if (text == null || text.trim().isEmpty) {
    return GmailDraftBuildResult(
      error: gmailDraftCreateFailure(GmailDraftCreateErrorType.invalidPayload),
    );
  }
  AgentEmailDraft emailDraft;
  try {
    emailDraft = AgentEmailDraft.fromJson(text).normalizedForSave();
  } on FormatException {
    return GmailDraftBuildResult(
      error: gmailDraftCreateFailure(GmailDraftCreateErrorType.invalidPayload),
    );
  }
  final validation = emailDraft.validate();
  if (!validation.isValid || emailDraft.status != AgentEmailDraftStatus.ready) {
    return GmailDraftBuildResult(
      error: gmailDraftCreateFailure(GmailDraftCreateErrorType.invalidPayload),
    );
  }
  if (emailDraft.attachmentCount > 0) {
    return GmailDraftBuildResult(
      error: gmailDraftCreateFailure(
        GmailDraftCreateErrorType.unsupportedAttachments,
      ),
    );
  }
  final artifactId = file.syncId ?? file.id.toString();
  final binding = agentEmailProviderDraftCreateBindingHash(
    accountId: accountId,
    artifactId: artifactId,
    draft: emailDraft,
  );
  return GmailDraftBuildResult(
    request: GmailDraftCreateRequest(accountId: accountId, draft: emailDraft),
    file: file,
    emailDraft: emailDraft,
    operationBindingHash: binding,
    targetSummary: 'Gmail account $accountId, local email draft $artifactId',
    payloadSummary:
        'Create Gmail draft from reviewed local email draft; '
        'recipients ${emailDraft.recipientCount}; '
        'body ${emailDraft.body.length} chars; '
        'attachments ${emailDraft.attachmentCount}.',
  );
}

Future<GmailSendBuildResult> gmailSendRequest(
  AgentCapabilityCall call,
  WorkspaceCapability capability,
) async {
  final accountId = positiveIntArgument(call.arguments['account_id']);
  if (accountId == null) {
    return GmailSendBuildResult(
      error: gmailSendFailure(GmailSendErrorType.invalidTarget),
    );
  }
  final resolved = await capability.resolveFile(call);
  final file = resolved.file;
  if (file == null || file.kind != AgentWorkspaceFileKind.artifact) {
    return GmailSendBuildResult(
      error: gmailSendFailure(GmailSendErrorType.invalidTarget),
    );
  }
  final text = call.preparedEgressBytes['file_id'] == null
      ? file.extractedText
      : utf8.decode(call.preparedEgressBytes['file_id']!);
  if (text == null || text.trim().isEmpty) {
    return GmailSendBuildResult(
      error: gmailSendFailure(GmailSendErrorType.invalidPayload),
    );
  }
  AgentEmailDraft emailDraft;
  try {
    emailDraft = AgentEmailDraft.fromJson(text).normalizedForSave();
  } on FormatException {
    return GmailSendBuildResult(
      error: gmailSendFailure(GmailSendErrorType.invalidPayload),
    );
  }
  final validation = emailDraft.validate();
  if (!validation.isValid || emailDraft.status != AgentEmailDraftStatus.ready) {
    return GmailSendBuildResult(
      error: gmailSendFailure(GmailSendErrorType.invalidPayload),
    );
  }
  if (emailDraft.attachmentCount > 0) {
    return GmailSendBuildResult(
      error: gmailSendFailure(GmailSendErrorType.unsupportedAttachments),
    );
  }
  final artifactId = file.syncId ?? file.id.toString();
  final binding = agentEmailSendBindingHash(
    accountId: accountId,
    artifactId: artifactId,
    draft: emailDraft,
  );
  return GmailSendBuildResult(
    request: GmailSendRequest(accountId: accountId, draft: emailDraft),
    file: file,
    emailDraft: emailDraft,
    operationBindingHash: binding,
    targetSummary: 'Gmail account $accountId, local email draft $artifactId',
    payloadSummary:
        'Send reviewed local email draft; '
        'recipients ${emailDraft.recipientCount}; '
        'body ${emailDraft.body.length} chars; '
        'attachments ${emailDraft.attachmentCount}; irreversible.',
  );
}

Future<void> updateGmailDraftArtifactMetadata({
  required AgentWorkspaceRepository workspaceRepository,
  required AgentCapabilityCall call,
  required AgentWorkspaceFile file,
  required AgentEmailDraft draft,
  required int accountId,
  required String actionDraftId,
  required String operationBindingHash,
}) async {
  await workspaceRepository.updateArtifactContent(
    runId: call.run.id,
    fileId: file.id,
    content: draft.toJsonString(),
    mimeType: agentEmailDraftMimeType,
    metadata: {
      ...draft.safeMetadata(),
      'generatedBy': 'agent_capability',
      ...agentEmailProviderDraftArtifactMetadata(
        draftId: sanitizeAgentExternalActionIdentifier(actionDraftId),
        operationBindingHash: operationBindingHash,
        accountId: accountId,
      ),
    },
  );
}

Future<void> updateGmailSendArtifactMetadata({
  required AgentWorkspaceRepository workspaceRepository,
  required AgentCapabilityCall call,
  required AgentWorkspaceFile file,
  required AgentEmailDraft draft,
  required int accountId,
  required String actionDraftId,
  required String operationBindingHash,
}) async {
  await workspaceRepository.updateArtifactContent(
    runId: call.run.id,
    fileId: file.id,
    content: draft.toJsonString(),
    mimeType: agentEmailDraftMimeType,
    metadata: {
      ...draft.safeMetadata(),
      'generatedBy': 'agent_capability',
      ...agentEmailSendArtifactMetadata(
        draftId: sanitizeAgentExternalActionIdentifier(actionDraftId),
        operationBindingHash: operationBindingHash,
        accountId: accountId,
      ),
    },
  );
}

Map<String, dynamic> gmailDraftActionResult(
  AgentExternalActionDraft draft, {
  required String operationBindingHash,
}) {
  return {
    'status': 'pending_confirmation',
    'draft_status': draft.status.jsonName,
    'draft_id': draft.id,
    'confirmation_token': draft.confirmationToken,
    'provider': ConnectorProviderType.gmail.storageValue,
    'action_type': draft.actionType.jsonName,
    'risk_level': draft.riskLevel.jsonName,
    'expires_in_seconds': draft.expiresAt
        .difference(DateTime.now().toUtc())
        .inSeconds
        .clamp(0, 86400),
    'operation_binding_hash': operationBindingHash,
  };
}

AgentCapabilityResult gmailDraftCreateResult(GmailDraftCreateResult result) {
  if (result.ok) return AgentCapabilityResult.ok(result.data);
  final errorType = result.errorType!.storageValue;
  return AgentCapabilityResult(
    data: withConnectorAuthFamilyFields(
      result.data,
      family: AgentConnectorFamily.gmail,
      scopeClass: AgentConnectorScopeClass.write,
    ),
    error: 'Gmail draft creation failed: $errorType.',
  );
}

AgentCapabilityResult gmailDraftCreateFailure(
  GmailDraftCreateErrorType errorType,
) {
  return gmailDraftCreateResult(GmailDraftCreateResult.failed(errorType));
}

AgentCapabilityResult gmailSendResult(GmailSendResult result) {
  if (result.ok) return AgentCapabilityResult.ok(result.data);
  final errorType = result.errorType!.storageValue;
  return AgentCapabilityResult(
    data: withConnectorAuthFamilyFields(
      result.data,
      family: AgentConnectorFamily.gmail,
      scopeClass: AgentConnectorScopeClass.write,
    ),
    error: 'Gmail send failed: $errorType.',
  );
}

AgentCapabilityResult gmailSendFailure(GmailSendErrorType errorType) {
  return gmailSendResult(GmailSendResult.failed(errorType));
}

Future<AgentCapabilityResult?> beginConfirmedDraftExecution({
  required AgentRunRepository runRepository,
  required AgentCapabilityCall call,
  required AgentExternalActionType actionType,
  required String operationBindingHash,
  String provider = driveExternalActionProvider,
  String failurePrefix = 'Drive write',
  Map<String, String>? emailMatchKeys,
  void Function(DateTime)? onStarted,
}) async {
  call.throwIfCancelled();
  final draftId = sanitizeAgentExternalActionIdentifier(
    (call.arguments['draft_id'] ?? call.arguments['confirmation_draft_id'])
        ?.toString(),
  );
  final confirmationToken = sanitizeAgentExternalActionIdentifier(
    call.arguments['confirmation_token']?.toString(),
  );
  if (draftId.isEmpty || confirmationToken.isEmpty) {
    return AgentCapabilityResult(
      data: const {'status': 'failed', 'error_type': 'invalid_confirmation'},
      error: '$failurePrefix failed: invalid_confirmation.',
    );
  }
  final started = emailMatchKeys == null
      ? await runRepository.markExternalActionDraftExecuting(
          runId: call.run.id,
          draftId: draftId,
          confirmationToken: confirmationToken,
          actionType: actionType,
          provider: provider,
          requiredOperationBindingHash: operationBindingHash,
        )
      : await runRepository.markEmailSendExecutingUnlessRepeated(
          runId: call.run.id,
          draftId: draftId,
          confirmationToken: confirmationToken,
          provider: provider,
          operationBindingHash: operationBindingHash,
          matchKeys: emailMatchKeys,
        );
  if (started == null) {
    logRepeatedEmailSend(call, 'repeat_refused');
    return AgentCapabilityResult(
      data: const {
        'status': 'failed',
        'error_type': 'external_action_repeatNeedsReview',
        'hint': _unsettledDispatchHint,
      },
      error:
          '$failurePrefix failed: the result of an earlier send of this email '
          'is unknown. Nothing was sent now. $_unsettledDispatchHint',
    );
  }
  if (started.applied) {
    onStarted?.call(started.draft!.executionStartedAt!);
    return null;
  }
  return _externalActionMutationFailure(
    mutation: started,
    confirmationToken: confirmationToken,
    provider: provider,
    actionType: actionType,
    operationBindingHash: operationBindingHash,
    failurePrefix: failurePrefix,
  );
}

/// Records that a repeat of an email with an unknown result was held back.
void logRepeatedEmailSend(AgentCapabilityCall call, String state) {
  AppLogger.instance.event(
    LogEvents.agentExternalActionGuardObserved,
    fields: {
      'runId': LogValue.count(call.run.id),
      'action': LogValue.token(AgentExternalActionType.emailSend.jsonName),
      'state': LogValue.token(state),
      'errorCode': LogValue.errorCode(AppErrorCode.outcomeUnknown),
    },
  );
}

Future<AgentCapabilityResult?> completeConfirmedDraftExecution({
  required AgentRunRepository runRepository,
  required AgentCapabilityCall call,
  required AgentExternalActionType actionType,
  required String operationBindingHash,
  String provider = driveExternalActionProvider,
  String failurePrefix = 'Drive write',
}) async {
  final draftId = sanitizeAgentExternalActionIdentifier(
    (call.arguments['draft_id'] ?? call.arguments['confirmation_draft_id'])
        ?.toString(),
  );
  final confirmationToken = sanitizeAgentExternalActionIdentifier(
    call.arguments['confirmation_token']?.toString(),
  );
  final completed = await runRepository.markExternalActionDraftExecuted(
    runId: call.run.id,
    draftId: draftId,
    confirmationToken: confirmationToken,
    actionType: actionType,
    provider: provider,
    requiredOperationBindingHash: operationBindingHash,
  );
  if (completed.applied ||
      completed.status ==
          AgentExternalActionDraftMutationStatus.alreadyExecuted) {
    return null;
  }
  return _externalActionMutationFailure(
    mutation: completed,
    confirmationToken: confirmationToken,
    provider: provider,
    actionType: actionType,
    operationBindingHash: operationBindingHash,
    failurePrefix: '$failurePrefix audit persistence',
  );
}

/// Ends a claimed attempt whose provider call failed: the failure proves
/// neither a success nor that nothing was sent. A failed write is logged and
/// returned, so the caller can keep its cancellation and original error; the
/// draft then stays executing, which still refuses a replay.
/// [provenUnsent] marks an email that did not leave; [onSaved] runs only when
/// this attempt was really updated.
Future<AgentFault?> settleConfirmedDraftAfterFailedDispatch({
  required AgentRunRepository runRepository,
  required AgentCapabilityCall call,
  required AgentExternalActionType actionType,
  required String provider,
  required DateTime executionStartedAt,
  required String errorType,
  bool provenUnsent = false,
  void Function()? onSaved,
}) async {
  final AgentExternalActionDraftMutationResult settled;
  try {
    settled = await runRepository.markExternalActionDraftOutcomeUnknown(
      runId: call.run.id,
      draftId: sanitizeAgentExternalActionIdentifier(
        (call.arguments['draft_id'] ?? call.arguments['confirmation_draft_id'])
            ?.toString(),
      ),
      confirmationToken: sanitizeAgentExternalActionIdentifier(
        call.arguments['confirmation_token']?.toString(),
      ),
      actionType: actionType,
      provider: provider,
      executionStartedAt: executionStartedAt,
      provenUnsent: provenUnsent,
    );
  } catch (error) {
    final fault = AgentFaultClassifier.exception(
      error,
      origin: 'kernel.persistence',
    );
    AppLogger.instance.event(
      LogEvents.agentExternalActionGuardObserved,
      fields: {
        'runId': LogValue.count(call.run.id),
        'action': LogValue.token(actionType.jsonName),
        'state': LogValue.token('unchanged'),
        'reason': LogValue.token(errorType),
        'errorCode': LogValue.errorCode(fault.code),
        'errorRuntimeType': LogValue.errorType(error),
      },
      releaseVisible: true,
    );
    return fault;
  }
  if (settled.applied) onSaved?.call();
  AppLogger.instance.event(
    LogEvents.agentExternalActionGuardObserved,
    fields: {
      'runId': LogValue.count(call.run.id),
      'action': LogValue.token(actionType.jsonName),
      'state': LogValue.token(
        settled.applied ? 'outcome_unknown' : 'unchanged',
      ),
      'reason': LogValue.token(errorType),
      'errorCode': LogValue.errorCode(AppErrorCode.outcomeUnknown),
    },
  );
  return null;
}

const _unsettledDispatchHint = 'Check the provider before preparing it again.';

/// Appended to the error of an attempt whose effect is uncertain. Only an
/// [unsaved] fault adds that the status could not be saved.
String unsettledDispatchWarning(AgentFault? unsaved) =>
    'External action result is unknown'
    '${unsaved == null ? '' : ' and could not be saved'}. '
    '$_unsettledDispatchHint';

/// The machine fields of an attempt whose effect is uncertain.
Map<String, Object?> unsettledDispatchData(AgentFault? unsaved) => {
  'error_code': ?unsaved?.code,
  'outcome_unknown': true,
  'hint': _unsettledDispatchHint,
};

/// Whether [result] is such an attempt. The provider may already have acted,
/// so advice to repeat the action must not be added to it.
bool isUnsettledDispatch(AgentCapabilityResult result) =>
    result.unknownEffect && result.data['hint'] == _unsettledDispatchHint;

/// Marks the effect of a failed client result as uncertain. A [fault] means
/// that this status could not be saved; without one the client's own
/// classification stays the cause.
AgentCapabilityResult withUnsettledDispatchFault(
  AgentCapabilityResult failed,
  AgentFault? fault,
) {
  return AgentCapabilityResult(
    data: {...failed.data, ...unsettledDispatchData(fault)},
    error: '${failed.error} ${unsettledDispatchWarning(fault)}',
    faultCode: fault?.code,
    faultStage: fault?.stage.name,
    errorCause: fault?.message,
    errorOrigin: fault?.origin,
    unknownEffect: true,
  );
}

AgentCapabilityResult _externalActionMutationFailure({
  required AgentExternalActionDraftMutationResult mutation,
  required String confirmationToken,
  required String provider,
  required AgentExternalActionType actionType,
  required String operationBindingHash,
  required String failurePrefix,
}) {
  return AgentCapabilityResult(
    data: {
      'status': 'failed',
      'error_type': 'external_action_${mutation.status.name}',
    },
    error: mutation.draft == null
        ? '$failurePrefix failed: external_action_not_found.'
        : '$failurePrefix failed: ${AgentExternalActionDraftGuardResult.evaluate(draft: mutation.draft, confirmationToken: confirmationToken, provider: provider, actionType: actionType, now: DateTime.now(), requiredOperationBindingHash: operationBindingHash).safeMessage}',
  );
}

Map<String, dynamic> driveDraftResult(
  AgentExternalActionDraft draft, {
  required String operationBindingHash,
}) {
  return {
    'status': 'pending_confirmation',
    'draft_status': draft.status.jsonName,
    'draft_id': draft.id,
    'confirmation_token': draft.confirmationToken,
    'provider': ConnectorProviderType.googleDrive.storageValue,
    'action_type': draft.actionType.jsonName,
    'risk_level': draft.riskLevel.jsonName,
    'expires_in_seconds': draft.expiresAt
        .difference(DateTime.now().toUtc())
        .inSeconds
        .clamp(0, 86400),
    'operation_binding_hash': operationBindingHash,
  };
}

AgentCapabilityResult driveWriteResult(DriveWriteResult result) {
  if (result.ok) return AgentCapabilityResult.ok(result.data);
  final errorType = result.errorType!.storageValue;
  return AgentCapabilityResult(
    data: withConnectorAuthFamilyFields(
      result.data,
      family: AgentConnectorFamily.drive,
      scopeClass: AgentConnectorScopeClass.write,
    ),
    error: 'Drive write failed: $errorType.',
  );
}

AgentCapabilityResult driveWriteFailure(DriveWriteErrorType errorType) {
  final result = DriveWriteResult.failed(errorType);
  return driveWriteResult(result);
}

AgentCapabilityResult invalidDriveWriteTarget() {
  return driveWriteFailure(DriveWriteErrorType.invalidTarget);
}

String driveItemTargetSummary(ConnectorItem? item) {
  if (item == null) return 'Selected Drive item';
  final kind = ConnectorItemKind.fromStorageValue(item.itemType).storageValue;
  final name = item.title?.trim();
  if (name == null || name.isEmpty) {
    return 'Drive $kind ${item.itemUuid}';
  }
  return 'Drive $kind $name';
}

String driveShareSummary(DriveShareRequest request) {
  final recipient = switch (request.shareType) {
    'anyone' => 'anyone with the link',
    'domain' => 'domain ${request.domain ?? 'selected domain'}',
    'user' || 'group' =>
      '1 ${request.shareType} on ${_emailDomain(request.recipientEmail) ?? 'selected domain'}',
    _ => 'selected recipient',
  };
  final discovery = request.allowFileDiscovery == true
      ? 'discoverable'
      : 'not discoverable';
  return 'Share Drive item with $recipient as ${request.role}; $discovery.';
}

String driveMoveSummary(DriveMoveRequest request) {
  final actions = <String>[];
  if (request.destinationFolderItemUuid != null) {
    actions.add('move to selected eligible folder');
  }
  if (request.newName != null) {
    actions.add('rename to ${request.newName}');
  }
  return 'Drive item will ${actions.join(' and ')}.';
}

String driveDeleteSummary(DriveDeleteRequest request) {
  return request.deleteMode == 'delete'
      ? 'Permanently delete the selected Drive item.'
      : 'Move the selected Drive item to trash.';
}

String? _driveWriteFileName(Object? raw, {required String fallback}) {
  return _optionalDriveWriteFileName(raw) ??
      _optionalDriveWriteFileName(fallback);
}

String? _optionalDriveWriteFileName(Object? raw) {
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty) return null;
  if (!isSafeFileNameArgument(value) || value.endsWith('.')) return null;
  return value;
}

String _safeDriveWriteMime(String? raw) {
  final mime = raw?.trim().toLowerCase();
  if (mime != null && RegExp(r'^[a-z0-9.+_-]+/[a-z0-9.+_-]+$').hasMatch(mime)) {
    return mime.length <= 127 ? mime : 'application/octet-stream';
  }
  return 'application/octet-stream';
}

String? _optionalConnectorItemUuid(Object? raw) {
  if (raw == null) return null;
  final text = raw.toString().trim();
  if (text.isEmpty) return null;
  return safeConnectorItemUuid(text);
}

String? _safeDriveToken(Object? raw, {required int maxChars}) {
  final value = raw?.toString().trim().toLowerCase();
  if (value == null || value.isEmpty || value.length > maxChars) return null;
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    final ok =
        (code >= 0x30 && code <= 0x39) ||
        (code >= 0x61 && code <= 0x7A) ||
        code == 0x5F ||
        code == 0x2D;
    if (!ok) return null;
  }
  return value;
}

String? _safeDriveEmail(Object? raw) {
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty || value.length > 254) return null;
  if (RegExp(r'[\x00-\x1F\x7F\s]').hasMatch(value)) return null;
  if (!RegExp(
    r'^[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}$',
    caseSensitive: false,
  ).hasMatch(value)) {
    return null;
  }
  return value;
}

String? _safeDriveDomain(Object? raw) {
  final value = raw?.toString().trim().toLowerCase();
  if (value == null || value.isEmpty || value.length > 253) return null;
  if (value.contains('..')) return null;
  if (!RegExp(r'^[a-z0-9][a-z0-9.-]*\.[a-z]{2,}$').hasMatch(value)) {
    return null;
  }
  return value;
}

bool? _boolArgument(Object? raw) {
  if (raw is bool) return raw;
  final value = raw?.toString().trim().toLowerCase();
  if (value == 'true') return true;
  if (value == 'false') return false;
  return null;
}

String? _emailDomain(String? email) {
  final safe = _safeDriveEmail(email);
  if (safe == null) return null;
  final index = safe.lastIndexOf('@');
  if (index < 0 || index == safe.length - 1) return null;
  return safe.substring(index + 1).toLowerCase();
}

String _sha256Hex(String value) {
  return sha256.convert(utf8.encode(value.trim().toLowerCase())).toString();
}
