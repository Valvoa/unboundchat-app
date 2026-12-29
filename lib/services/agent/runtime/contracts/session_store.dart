// SPDX-License-Identifier: MIT
import '../../../../core/errors/exceptions.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/agent/domain/runtime/todo_item.dart';
import 'prompt_types.dart';

enum AgentSessionKind { chat, child, review, scheduled }

/// Existing session-state UTF-8 storage limit, shared with compaction admission.
const agentSessionStateMaxBytes = 64 * 1024;

/// Tracks when a session should prompt memory and skill review.
class SessionNudgeCounters {
  const SessionNudgeCounters({
    this.userTurnCount = 0,
    this.turnsSinceMemory = 0,
    this.itersSinceSkill = 0,
  });
  final int userTurnCount;
  final int turnsSinceMemory;
  final int itersSinceSkill;
  SessionNudgeCounters copyWith({
    int? userTurnCount,
    int? turnsSinceMemory,
    int? itersSinceSkill,
  }) => SessionNudgeCounters(
    userTurnCount: userTurnCount ?? this.userTurnCount,
    turnsSinceMemory: turnsSinceMemory ?? this.turnsSinceMemory,
    itersSinceSkill: itersSinceSkill ?? this.itersSinceSkill,
  );
}

/// Links device-local chat state to its persisted model transcript.
class AgentSessionRecord {
  const AgentSessionRecord({
    required this.id,
    required this.sessionUuid,
    required this.kind,
    this.conversationId,
    this.parentSessionId,
    this.parentRunId,
    this.scheduleJobId,
    this.frozenPrompt,
    required this.compressionCount,
    required this.counters,
    required this.todos,
    required this.state,
    this.lastModelCallAt,
    this.lastPromptTokens,
    this.activeTurnRunId,
    required this.createdAt,
    required this.updatedAt,
  });
  final int id;
  final String sessionUuid;
  final AgentSessionKind kind;
  final int? conversationId;
  final int? parentSessionId;
  final int? parentRunId;
  final int? scheduleJobId;
  final FrozenPrompt? frozenPrompt;
  final int compressionCount;
  final SessionNudgeCounters counters;
  final List<TodoItem> todos;
  final Map<String, Object?> state;
  final DateTime? lastModelCallAt;
  final int? lastPromptTokens;
  final int? activeTurnRunId;
  final DateTime createdAt;
  final DateTime updatedAt;
}

/// Groups state changes so a session can be updated together.
class AgentSessionStatePatch {
  const AgentSessionStatePatch({
    this.counters,
    this.todos,
    this.stateUpdates = const {},
    this.stateRemovals = const {},
    this.lastModelCallAt,
    this.lastPromptTokens,
    this.activeTurnRunId,
    this.clearActiveTurn = false,
    this.clearModelUsage = false,
  });
  final SessionNudgeCounters? counters;
  final List<TodoItem>? todos;
  final Map<String, Object?> stateUpdates;
  final Set<String> stateRemovals;
  final DateTime? lastModelCallAt;
  final int? lastPromptTokens;
  final int? activeTurnRunId;
  final bool clearActiveTurn;
  final bool clearModelUsage;
}

/// Signals that a session write failed before dependent tools can run.
class SessionPersistenceException with LoggableError implements Exception {
  const SessionPersistenceException(this.operation);
  final String operation;
  @override
  String get errorCode => AppErrorCode.agentSessionPersistFailed;
}

abstract interface class SessionStore {
  Future<AgentSessionRecord> openChatSession(int conversationId);

  /// Imports visible history strictly before [beforeMessageId] when adopting
  /// an already saved current turn. That turn belongs to the runtime loop.
  Future<int> importChatHistory(
    int sessionId,
    int conversationId, {
    int? beforeMessageId,
  });
  Future<AgentSessionRecord> createSession({
    required AgentSessionKind kind,
    int? conversationId,
    int? parentSessionId,
    int? parentRunId,
    int? scheduleJobId,
  });
  Future<AgentSessionRecord?> getSession(int sessionId);
  Future<AgentSessionRecord?> getChatSession(int conversationId);
  Future<AgentSessionRecord?> getSessionByUuid(String sessionUuid);
  Future<List<SessionMessage>> activeMessages(int sessionId);
  Future<List<SessionMessage>> messagesForRun(
    int sessionId,
    int turnRunId, {
    bool includeCopies = false,
  });
  Stream<List<SessionMessage>> watchRun(int sessionId, int turnRunId);
  Future<List<SessionMessage>> page(
    int sessionId, {
    int? beforeSeq,
    int limit = 200,
  });
  Future<SessionMessage?> lastActive(int sessionId);
  Future<List<SessionMessage>> append(
    int sessionId,
    List<SessionMessageDraft> drafts, {
    // Pure state updates committed atomically with inserted messages.
    AgentSessionStatePatch Function(List<SessionMessage> inserted)? statePatch,
  });
  Future<SessionMessage> updateRow(
    int messageId, {
    List<SessionContentPart>? content,
    SessionEffect? effect,
    SessionDisplayMetadata? display,
    int? chatMessageId,
  });
  Future<List<SessionMessage>> compact(
    int sessionId, {
    required List<int> deactivateIds,
    required List<SessionMessageDraft> replacement,
    void Function()? requireCurrent,
    // Synchronous/pure: no I/O or row mutation. Only state updates/removals
    // are accepted, atomically with the history replacement.
    AgentSessionStatePatch Function(List<SessionMessage> inserted)? statePatch,
  });
  Future<void> patchSession(int sessionId, AgentSessionStatePatch patch);
  Future<void> freezePrompt(int sessionId, FrozenPrompt prompt);
  Future<void> clearFrozenPrompt(int sessionId);
  Future<int> rewindAfter(int sessionId, int afterSeq);
  Future<void> deleteForConversation(int conversationId);
  Future<int> purgeEphemeralSessions({required Duration olderThan});
}
