// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'agent_email_draft.dart';
import 'agent_external_action_draft.dart';

const agentEmailProviderDraftActionProvider = 'gmail';
const agentEmailProviderDraftArtifactDraftIdKey = 'providerActionDraftId';
const agentEmailProviderDraftArtifactBindingHashKey =
    'providerActionBindingHash';
const agentEmailProviderDraftArtifactAccountIdKey = 'providerAccountId';
const agentEmailProviderDraftArtifactProviderKey = 'provider';
const agentEmailProviderDraftArtifactActionTypeKey = 'providerActionType';

String agentEmailProviderDraftCreateBindingHash({
  required int accountId,
  required String artifactId,
  required AgentEmailDraft draft,
}) {
  return agentExternalActionOperationBindingHash(
    provider: agentEmailProviderDraftActionProvider,
    actionType: AgentExternalActionType.emailProviderDraftCreate,
    payload: agentEmailProviderDraftCreateBindingPayload(
      accountId: accountId,
      artifactId: artifactId,
      draft: draft,
    ),
  );
}

String agentEmailSendBindingHash({
  required int accountId,
  required String artifactId,
  required AgentEmailDraft draft,
}) {
  return agentExternalActionOperationBindingHash(
    provider: agentEmailProviderDraftActionProvider,
    actionType: AgentExternalActionType.emailSend,
    payload: agentEmailSendBindingPayload(
      accountId: accountId,
      artifactId: artifactId,
      draft: draft,
    ),
  );
}

/// One-way keys over each two of the parts recipients, subject and text. Two
/// emails that share a key are the same email with at most one part changed.
Map<String, String> agentEmailMatchKeys(AgentEmailDraft draft) {
  final recipients = {
    for (final address in [...draft.to, ...draft.cc, ...draft.bcc])
      address.trim().toLowerCase(),
  }.toList()..sort();
  final subject = _matchText(draft.subject);
  final text = _matchText(draft.body);
  String key(String parts, List<Object> values) =>
      _sha256Hex('agent_email_match_v1:$parts:${jsonEncode(values)}');
  return {
    agentEmailMatchWhoSubjectKey: key('who_subject', [recipients, subject]),
    agentEmailMatchWhoTextKey: key('who_text', [recipients, text]),
    agentEmailMatchSubjectTextKey: key('subject_text', [subject, text]),
  };
}

String _matchText(String value) =>
    value.trim().replaceAll(RegExp(r'[\s\u0085]+'), ' ').toLowerCase();

Map<String, dynamic> agentEmailProviderDraftCreateBindingPayload({
  required int accountId,
  required String artifactId,
  required AgentEmailDraft draft,
}) {
  final normalized = draft.normalizedForSave();
  return {
    'account_id': accountId,
    'artifact_id': _safeArtifactId(artifactId),
    'draft_content_hash': _draftContentHash(normalized),
    'recipient_count': normalized.recipientCount,
    'subject_char_count': normalized.subject.length,
    'body_char_count': normalized.body.length,
    'attachment_count': normalized.attachmentCount,
    if (normalized.replyThreadId != null)
      'reply_thread_hash': _sha256Hex(
        'agent_email_reply_thread_v1:${normalized.replyThreadId}',
      ),
  };
}

Map<String, dynamic> agentEmailSendBindingPayload({
  required int accountId,
  required String artifactId,
  required AgentEmailDraft draft,
}) {
  final normalized = draft.normalizedForSave();
  return {
    'account_id': accountId,
    'artifact_id': _safeArtifactId(artifactId),
    'draft_content_hash': _draftContentHash(normalized),
    'recipient_count': normalized.recipientCount,
    'subject_char_count': normalized.subject.length,
    'body_char_count': normalized.body.length,
    'attachment_count': normalized.attachmentCount,
    if (normalized.replyThreadId != null)
      'reply_thread_hash': _sha256Hex(
        'agent_email_reply_thread_v1:${normalized.replyThreadId}',
      ),
  };
}

Map<String, dynamic> agentEmailProviderDraftArtifactMetadata({
  required String draftId,
  required String operationBindingHash,
  required int accountId,
}) {
  return {
    agentEmailProviderDraftArtifactDraftIdKey: draftId,
    agentEmailProviderDraftArtifactBindingHashKey: operationBindingHash,
    agentEmailProviderDraftArtifactAccountIdKey: accountId,
    agentEmailProviderDraftArtifactProviderKey:
        agentEmailProviderDraftActionProvider,
    agentEmailProviderDraftArtifactActionTypeKey:
        AgentExternalActionType.emailProviderDraftCreate.jsonName,
  };
}

Map<String, dynamic> agentEmailSendArtifactMetadata({
  required String draftId,
  required String operationBindingHash,
  required int accountId,
}) {
  return {
    agentEmailProviderDraftArtifactDraftIdKey: draftId,
    agentEmailProviderDraftArtifactBindingHashKey: operationBindingHash,
    agentEmailProviderDraftArtifactAccountIdKey: accountId,
    agentEmailProviderDraftArtifactProviderKey:
        agentEmailProviderDraftActionProvider,
    agentEmailProviderDraftArtifactActionTypeKey:
        AgentExternalActionType.emailSend.jsonName,
  };
}

String _draftContentHash(AgentEmailDraft draft) {
  return _sha256Hex(
    'agent_email_draft_content_v1:${jsonEncode(draft.toJson())}',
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
