// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';

import '../../../../core/database/database.dart';
import 'session_display_budget.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';

/// Keeps the session row format in one place so copies and normal appends agree.
final class SessionRowCodec {
  const SessionRowCodec();

  AgentSessionMessagesCompanion encode(
    int sessionId,
    int seq,
    SessionMessageDraft draft, {
    DateTime? createdAt,
  }) => AgentSessionMessagesCompanion.insert(
    sessionId: sessionId,
    seq: seq,
    role: draft.role.name,
    kind: draft.kind.name,
    contentJson: jsonEncode(
      draft.content.map((part) => part.toJson()).toList(),
    ),
    toolCallsJson: Value(
      draft.toolCalls.isEmpty
          ? null
          : jsonEncode(draft.toolCalls.map((call) => call.toJson()).toList()),
    ),
    toolCallId: Value(draft.toolCallId),
    toolName: Value(draft.toolName),
    reasoningText: Value(draft.reasoningText),
    providerReplayJson: Value(
      draft.providerReplay == null ? null : jsonEncode(draft.providerReplay),
    ),
    copyOfId: Value(draft.copyOfId),
    turnRunId: Value(draft.turnRunId),
    chatMessageId: Value(draft.chatMessageId),
    effect: Value(draft.effect.name),
    displayJson: Value(jsonEncode(boundSessionDisplay(draft.display).toJson())),
    createdAt: Value(createdAt ?? DateTime.now()),
  );

  SessionMessage decode(AgentSessionMessage row) => SessionMessage(
    id: row.id,
    sessionId: row.sessionId,
    seq: row.seq,
    role: SessionRole.values.byName(row.role),
    kind: SessionMessageKind.values.byName(row.kind),
    content: (jsonDecode(row.contentJson) as List)
        .map(
          (part) => SessionContentPart.fromJson(
            (part as Map).cast<String, Object?>(),
          ),
        )
        .toList(),
    toolCalls: row.toolCallsJson == null
        ? const []
        : (jsonDecode(row.toolCallsJson!) as List)
              .map(
                (call) => SessionToolCall.fromJson(
                  (call as Map).cast<String, Object?>(),
                ),
              )
              .toList(),
    toolCallId: row.toolCallId,
    toolName: row.toolName,
    reasoningText: row.reasoningText,
    providerReplay: row.providerReplayJson == null
        ? null
        : (jsonDecode(row.providerReplayJson!) as Map).cast<String, Object?>(),
    active: row.active,
    copyOfId: row.copyOfId,
    turnRunId: row.turnRunId,
    chatMessageId: row.chatMessageId,
    effect: SessionEffect.values.byName(row.effect),
    display: row.displayJson == null
        ? const SessionDisplayMetadata()
        : SessionDisplayMetadata.fromJson(
            (jsonDecode(row.displayJson!) as Map).cast<String, Object?>(),
          ),
    createdAt: row.createdAt,
  );

  SessionMessageDraft copy(SessionMessage message) => SessionMessageDraft(
    role: message.role,
    kind: message.kind,
    content: message.content,
    toolCalls: message.toolCalls,
    toolCallId: message.toolCallId,
    toolName: message.toolName,
    reasoningText: message.reasoningText,
    providerReplay: message.providerReplay,
    copyOfId: message.id,
    turnRunId: message.turnRunId,
    chatMessageId: message.chatMessageId,
    effect: message.effect,
    display: message.display,
  );
}
