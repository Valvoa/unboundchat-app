// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';

/// Session-row builders for the v2 activity UI tests. Every row belongs to
/// session 3 and run 41; row N is saved N seconds after [fixtureStart].
final fixtureStart = DateTime(2026, 9, 27, 10);

SessionMessage _row(
  int id, {
  required SessionRole role,
  SessionMessageKind kind = SessionMessageKind.normal,
  String text = '',
  List<SessionToolCall> calls = const [],
  String? toolCallId,
  String? toolName,
  SessionEffect effect = SessionEffect.none,
  SessionDisplayMetadata display = const SessionDisplayMetadata(),
  DateTime? at,
}) => SessionMessage(
  id: id,
  sessionId: 3,
  seq: id,
  role: role,
  kind: kind,
  content: [SessionTextPart(text)],
  toolCalls: calls,
  toolCallId: toolCallId,
  toolName: toolName,
  active: true,
  turnRunId: 41,
  effect: effect,
  display: display,
  createdAt: at ?? fixtureStart.add(Duration(seconds: id)),
);

/// The user's message that started the turn.
SessionMessage userRow(int id, String text) =>
    _row(id, role: SessionRole.user, text: text);

/// An assistant row; with [calls] it is a tool-call row.
SessionMessage assistantRow(
  int id,
  String text, {
  List<SessionToolCall> calls = const [],
  List<String> queries = const [],
  List<SessionCitation> citations = const [],
}) => _row(
  id,
  role: SessionRole.assistant,
  text: text,
  calls: calls,
  display: SessionDisplayMetadata(
    serverToolQueries: queries,
    citations: citations,
  ),
);

/// A tool call with JSON [arguments].
SessionToolCall call(String id, String name, Map<String, Object?> arguments) =>
    SessionToolCall(id: id, name: name, argumentsJson: jsonEncode(arguments));

/// The result row of [toolCallId], saved [secondsAfter] seconds after the
/// assistant row with id 1 or 2 (whichever the test uses as its start).
SessionMessage toolRow(
  int id,
  String toolCallId,
  String toolName,
  String text, {
  SessionToolOutcome? outcome = SessionToolOutcome.ok,
  SessionMessageKind kind = SessionMessageKind.normal,
  SessionEffect effect = SessionEffect.executed,
  int? secondsAfter,
  List<Map<String, Object?>> rpcCalls = const [],
}) => _row(
  id,
  role: SessionRole.tool,
  kind: kind,
  text: text,
  toolCallId: toolCallId,
  toolName: toolName,
  effect: effect,
  display: SessionDisplayMetadata(outcome: outcome, rpcCalls: rpcCalls),
  at: secondsAfter == null
      ? null
      : fixtureStart.add(Duration(seconds: 2 + secondsAfter)),
);

/// A steer the loop injected mid-turn.
SessionMessage steerRow(int id, String text) => _row(
  id,
  role: SessionRole.user,
  kind: SessionMessageKind.steer,
  text: text,
);

/// A runtime nudge (never shown).
SessionMessage nudgeRow(int id, String text) => _row(
  id,
  role: SessionRole.user,
  kind: SessionMessageKind.runtimeNudge,
  text: text,
);

/// A hidden display notice.
SessionMessage noticeRow(int id, String text) => _row(
  id,
  role: SessionRole.notice,
  kind: SessionMessageKind.notice,
  text: text,
  display: const SessionDisplayMetadata(hidden: true),
);

/// A v2 run (id 41, conversation 7) as the chat card sees it.
AgentRunTimelineState v2Timeline(
  AgentRunStatus status, {
  String? reason,
  bool pendingPermission = false,
  bool pendingQuestion = false,
  Map<String, dynamic> extraMetadata = const {},
  String? resultMarkdown,
  Duration elapsed = const Duration(seconds: 42),
}) {
  final metadata = <String, dynamic>{
    'agentRuntimeVersion': 2,
    'statusReason': ?reason,
    ...extraMetadata,
  };
  var permissions = AgentPermissionState.empty;
  if (pendingQuestion) {
    permissions = permissions.requestConfirmation(
      category: AgentPermissionCategory.workspaceMetadataList,
      capabilityName: 'agent_ask_user',
      requestedAt: fixtureStart.toUtc(),
      scope: 'q-fixture',
    );
  }
  if (pendingPermission) {
    permissions = permissions.requestConfirmation(
      category: AgentPermissionCategory.urlFetch,
      capabilityName: 'v2_web_extract_url',
      requestedAt: fixtureStart.toUtc(),
      scope: 'example.com',
    );
  }
  metadata[agentPermissionsMetadataKey] = permissions.toJson();
  final terminal =
      status != AgentRunStatus.running && status != AgentRunStatus.queued;
  final run = AgentRun(
    id: 41,
    conversationId: 7,
    title: 'Four-day workweek evidence',
    query: 'Agent request (48 bytes)',
    runType: 'agent_v2',
    status: status,
    metadata: jsonEncode(metadata),
    resultMarkdown: resultMarkdown,
    createdAt: fixtureStart,
    updatedAt: fixtureStart.add(elapsed),
    completedAt: terminal ? fixtureStart.add(elapsed) : null,
    syncId: 'run-41',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
  return AgentRunTimelineState.fromRun(
    syncId: 'run-41',
    run: run,
    steps: const [],
    permissionState: permissions,
    metadata: metadata,
    now: fixtureStart,
  );
}
