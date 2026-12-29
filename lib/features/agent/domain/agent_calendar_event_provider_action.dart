// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'agent_calendar_event_draft.dart';
import 'agent_external_action_draft.dart';

const agentCalendarProviderActionProvider = 'calendar';
const agentCalendarProviderActionDraftIdKey = 'calendarProviderActionDraftId';
const agentCalendarProviderActionBindingHashKey =
    'calendarProviderActionBindingHash';
const agentCalendarProviderActionAccountIdKey =
    'calendarProviderActionAccountId';
const agentCalendarProviderActionProviderKey = 'calendarProvider';
const agentCalendarProviderActionTypeKey = 'calendarProviderActionType';
const agentCalendarProviderActionEventItemUuidKey =
    'calendarProviderEventItemUuid';

String agentCalendarEventCreateBindingHash({
  required int accountId,
  required String artifactId,
  required AgentCalendarEventDraft draft,
}) {
  return agentExternalActionOperationBindingHash(
    provider: agentCalendarProviderActionProvider,
    actionType: AgentExternalActionType.calendarCreate,
    payload: agentCalendarEventCreateBindingPayload(
      accountId: accountId,
      artifactId: artifactId,
      draft: draft,
    ),
  );
}

String agentCalendarEventUpdateBindingHash({
  required int accountId,
  required String artifactId,
  required String eventItemUuid,
  required String? eventVersionToken,
  required AgentCalendarEventDraft draft,
}) {
  return agentExternalActionOperationBindingHash(
    provider: agentCalendarProviderActionProvider,
    actionType: AgentExternalActionType.calendarUpdate,
    payload: agentCalendarEventUpdateBindingPayload(
      accountId: accountId,
      artifactId: artifactId,
      eventItemUuid: eventItemUuid,
      eventVersionToken: eventVersionToken,
      draft: draft,
    ),
  );
}

String agentCalendarEventDeleteBindingHash({
  required int accountId,
  required String eventItemUuid,
  required String? eventVersionToken,
}) {
  return agentExternalActionOperationBindingHash(
    provider: agentCalendarProviderActionProvider,
    actionType: AgentExternalActionType.calendarDelete,
    payload: agentCalendarEventDeleteBindingPayload(
      accountId: accountId,
      eventItemUuid: eventItemUuid,
      eventVersionToken: eventVersionToken,
    ),
  );
}

Map<String, dynamic> agentCalendarEventCreateBindingPayload({
  required int accountId,
  required String artifactId,
  required AgentCalendarEventDraft draft,
}) {
  final normalized = draft.normalizedForSave();
  return {
    'account_id': accountId,
    'artifact_id': _safeArtifactId(artifactId),
    'draft_content_hash': _draftContentHash(normalized),
    'attendee_count': normalized.attendeeCount,
    'title_char_count': normalized.title.length,
    'description_char_count': normalized.description.length,
    if (normalized.durationMinutes != null)
      'duration_minutes': normalized.durationMinutes,
    if (normalized.calendarTargetAlias != null)
      'calendar_target_alias': normalized.calendarTargetAlias,
  };
}

Map<String, dynamic> agentCalendarEventUpdateBindingPayload({
  required int accountId,
  required String artifactId,
  required String eventItemUuid,
  required String? eventVersionToken,
  required AgentCalendarEventDraft draft,
}) {
  final normalized = draft.normalizedForSave();
  return {
    'account_id': accountId,
    'artifact_id': _safeArtifactId(artifactId),
    'event_item_uuid': _safeLocalHandle(eventItemUuid),
    if (eventVersionToken != null)
      'event_version_hash': _sha256Hex(
        'agent_calendar_event_version_v1:$eventVersionToken',
      ),
    'draft_content_hash': _draftContentHash(normalized),
    'attendee_count': normalized.attendeeCount,
    'title_char_count': normalized.title.length,
    'description_char_count': normalized.description.length,
    if (normalized.durationMinutes != null)
      'duration_minutes': normalized.durationMinutes,
    if (normalized.calendarTargetAlias != null)
      'calendar_target_alias': normalized.calendarTargetAlias,
  };
}

Map<String, dynamic> agentCalendarEventDeleteBindingPayload({
  required int accountId,
  required String eventItemUuid,
  required String? eventVersionToken,
}) {
  return {
    'account_id': accountId,
    'event_item_uuid': _safeLocalHandle(eventItemUuid),
    if (eventVersionToken != null)
      'event_version_hash': _sha256Hex(
        'agent_calendar_event_version_v1:$eventVersionToken',
      ),
  };
}

Map<String, dynamic> agentCalendarProviderActionArtifactMetadata({
  required String draftId,
  required String operationBindingHash,
  required int accountId,
  required AgentExternalActionType actionType,
  String? eventItemUuid,
}) {
  return {
    agentCalendarProviderActionDraftIdKey: draftId,
    agentCalendarProviderActionBindingHashKey: operationBindingHash,
    agentCalendarProviderActionAccountIdKey: accountId,
    agentCalendarProviderActionProviderKey: agentCalendarProviderActionProvider,
    agentCalendarProviderActionTypeKey: actionType.jsonName,
    if (eventItemUuid != null)
      agentCalendarProviderActionEventItemUuidKey: _safeLocalHandle(
        eventItemUuid,
      ),
  };
}

Map<String, dynamic> agentCalendarActionContext({
  required int accountId,
  String? artifactId,
  String? eventItemUuid,
}) {
  return {
    'account_id': accountId,
    if (artifactId != null) 'artifact_id': _safeArtifactId(artifactId),
    if (eventItemUuid != null)
      'event_item_uuid': _safeLocalHandle(eventItemUuid),
  };
}

String _draftContentHash(AgentCalendarEventDraft draft) {
  return _sha256Hex(
    'agent_calendar_event_draft_content_v1:${jsonEncode(draft.toJson())}',
  );
}

String _sha256Hex(String value) {
  return sha256.convert(utf8.encode(value)).toString();
}

String _safeArtifactId(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty || trimmed.length > 80) return '';
  if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(trimmed)) return '';
  return trimmed;
}

String _safeLocalHandle(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty || trimmed.length > 80) return '';
  if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(trimmed)) return '';
  return trimmed;
}
