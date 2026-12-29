// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'drift_agent_trace_providers.dart';

/// Version of the [AgentTraceRecord] JSON shape. Bump on breaking changes so
/// exports from older builds stay readable.
const int agentTraceSchemaVersion = 1;

/// What one [AgentTraceRecord] describes.
///
/// The keys each kind usually carries in [AgentTraceRecord.data]:
///
/// | Kind | `data` keys |
/// |---|---|
/// | [runStarted] | `turnKind`, `provider`, `model`, `toolCount`, `budgetMs` |
/// | [modelRequest] | `provider`, `model`, `purpose`, `messageCount`, `approxInputChars`, `imageCount`, `toolCount` |
/// | [modelResult] | `finishReason`, `inputTokens`, `outputTokens`, `cachedTokens`, `reasoningTokens`, `cost`, `latencyMs`, `firstTokenMs`, `generationId` |
/// | [modelRetry] | `cause`, `delayMs`, `layer` |
/// | [modelFallback] | `fromModel`, `toModel`, `cause` |
/// | [toolCall] | `arguments` (sanitized) |
/// | [toolResult] | `result` (bounded), `originalChars`, `storedChars`, `truncated`, `unknownEffect` |
/// | [guard] | `guard`, `decision`, `detail` |
/// | [budget] | `budgetMs`, `activeMs`, `reason`, `action` |
/// | [compaction] | `beforeChars`, `afterChars`, `reason` |
/// | [userWait] | `waitKind` (approval, question, takeover, confirmation), `phase` (start, end), `outcome` |
/// | [childRun] | `childRunId`, `phase` (start, end), `stopReason` |
/// | [delivery] | `answerChars`, `delivered`, `stage` |
/// | [runEnded] | `stopReason`, `steps`, `toolCalls`, `failedToolCalls`, `activeMs` |
/// | [gap] | `droppedCount`, `reason` |
enum AgentTraceKind {
  /// A turn began.
  runStarted,

  /// A model request was sent (one per attempt).
  modelRequest,

  /// A model attempt finished, successfully or not.
  modelResult,

  /// A model attempt is being retried.
  modelRetry,

  /// The turn switched to a fallback model.
  modelFallback,

  /// A tool call was dispatched.
  toolCall,

  /// A tool call finished, successfully or not.
  toolResult,

  /// A loop, progress or safety guard made a decision.
  guard,

  /// The turn time budget or stall detector acted.
  budget,

  /// The context was compressed.
  compaction,

  /// The turn waited for the user (approval, question, takeover).
  userWait,

  /// A delegated child run started or ended.
  childRun,

  /// The final answer was (or was not) saved and shown.
  delivery,

  /// The turn ended.
  runEnded,

  /// Records were dropped (caps, write failures); see `droppedCount`.
  gap,
}

/// Outcome of the step a record describes.
enum AgentTraceStatus {
  /// Finished as intended.
  ok,

  /// Finished with an error.
  error,

  /// Gave up waiting. The effect is unknown, not failed.
  timeout,

  /// Cancelled by the user or the runtime.
  cancelled,

  /// Refused by a permission or policy check.
  denied,

  /// The outcome could not be determined.
  unknown,
}

/// One entry of an agent run's private trace.
///
/// Records stay on the device. Writers bound [errorMessage] and every text
/// value in [data] and strip credentials before storing them.
class AgentTraceRecord {
  /// Creates a record.
  const AgentTraceRecord({
    required this.runId,
    required this.seq,
    required this.at,
    required this.elapsedMs,
    required this.kind,
    this.sessionId,
    this.conversationId,
    this.parentRunId,
    this.status,
    this.name,
    this.callId,
    this.parentCallId,
    this.attempt,
    this.durationMs,
    this.faultCode,
    this.errorMessage,
    this.errorOrigin,
    this.data = const {},
  });

  /// Reads a record written by [toJson].
  factory AgentTraceRecord.fromJson(Map<String, Object?> json) {
    T? read<T>(String key) => json[key] is T ? json[key] as T : null;
    return AgentTraceRecord(
      runId: read<String>('runId') ?? '',
      seq: read<int>('seq') ?? 0,
      at:
          DateTime.tryParse(read<String>('at') ?? '')?.toUtc() ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      elapsedMs: read<int>('elapsedMs') ?? 0,
      kind:
          AgentTraceKind.values.asNameMap()[read<String>('kind')] ??
          AgentTraceKind.gap,
      sessionId: read<String>('sessionId'),
      conversationId: read<String>('conversationId'),
      parentRunId: read<String>('parentRunId'),
      status: AgentTraceStatus.values.asNameMap()[read<String>('status')],
      name: read<String>('name'),
      callId: read<String>('callId'),
      parentCallId: read<String>('parentCallId'),
      attempt: read<int>('attempt'),
      durationMs: read<int>('durationMs'),
      faultCode: read<String>('faultCode'),
      errorMessage: read<String>('errorMessage'),
      errorOrigin: read<String>('errorOrigin'),
      data: read<Map<String, Object?>>('data') ?? const {},
    );
  }

  /// Agent run the record belongs to.
  final String runId;

  /// Position within the run, assigned by the writer, strictly increasing.
  final int seq;

  /// Wall-clock time in UTC.
  final DateTime at;

  /// Monotonic milliseconds since the run started.
  final int elapsedMs;

  /// What the record describes.
  final AgentTraceKind kind;

  /// Agent session of the run, when known.
  final String? sessionId;

  /// Chat of the run, when known.
  final String? conversationId;

  /// Parent run for delegated children.
  final String? parentRunId;

  /// Outcome of the step, for kinds that finish something.
  final AgentTraceStatus? status;

  /// Public tool name or model id.
  final String? name;

  /// Tool call id, or model attempt id.
  final String? callId;

  /// Enclosing call for nested calls, such as tool calls made by code.
  final String? parentCallId;

  /// Attempt number, starting at 1.
  final int? attempt;

  /// Duration of the step in milliseconds.
  final int? durationMs;

  /// Stable `AgentFaultCode` value for failures.
  final String? faultCode;

  /// Bounded, redacted error text for failures.
  final String? errorMessage;

  /// Where the failure came from, such as `file.dart:123` or a stable stage
  /// name. Never derived from `runtimeType`: release builds are obfuscated.
  final String? errorOrigin;

  /// Kind-specific detail; see [AgentTraceKind]. JSON-safe values only.
  final Map<String, Object?> data;

  /// JSON form used for storage and export. Null fields are omitted.
  Map<String, Object?> toJson() => {
    'v': agentTraceSchemaVersion,
    'runId': runId,
    'seq': seq,
    'at': at.toUtc().toIso8601String(),
    'elapsedMs': elapsedMs,
    'kind': kind.name,
    'sessionId': ?sessionId,
    'conversationId': ?conversationId,
    'parentRunId': ?parentRunId,
    'status': ?status?.name,
    'name': ?name,
    'callId': ?callId,
    'parentCallId': ?parentCallId,
    'attempt': ?attempt,
    'durationMs': ?durationMs,
    'faultCode': ?faultCode,
    'errorMessage': ?errorMessage,
    'errorOrigin': ?errorOrigin,
    if (data.isNotEmpty) 'data': data,
  };
}

/// The trace of one run, handed to the code that runs it.
///
/// [record] is synchronous, never throws and never waits for storage, so
/// tracing can never stall or fail a turn.
abstract interface class AgentRunTrace {
  /// Run this trace belongs to; empty for [NoopAgentRunTrace].
  String get runId;

  /// Whether records are kept. Callers may skip building expensive `data`
  /// when this is false.
  bool get enabled;

  /// Appends one record to the run.
  void record(
    AgentTraceKind kind, {
    AgentTraceStatus? status,
    String? name,
    String? callId,
    String? parentCallId,
    int? attempt,
    int? durationMs,
    String? faultCode,
    String? errorMessage,
    String? errorOrigin,
    Map<String, Object?> data,
  });
}

/// An [AgentRunTrace] that keeps nothing; the default everywhere.
class NoopAgentRunTrace implements AgentRunTrace {
  /// Creates the no-op trace.
  const NoopAgentRunTrace();

  @override
  String get runId => '';

  @override
  bool get enabled => false;

  @override
  void record(
    AgentTraceKind kind, {
    AgentTraceStatus? status,
    String? name,
    String? callId,
    String? parentCallId,
    int? attempt,
    int? durationMs,
    String? faultCode,
    String? errorMessage,
    String? errorOrigin,
    Map<String, Object?> data = const {},
  }) {}
}

/// Opens and finds run traces and persists their records.
abstract interface class AgentTraceWriter {
  /// Starts tracing [runId], or returns its open trace if already started.
  AgentRunTrace open({
    required String runId,
    String? sessionId,
    String? conversationId,
    String? parentRunId,
  });

  /// The open trace of [runId], or a [NoopAgentRunTrace] when none is open.
  /// For code that only knows the run id, such as capability executors.
  AgentRunTrace lookup(String runId);

  /// Stops accepting records for [runId] and persists what is queued.
  Future<void> close(String runId);

  /// Persists every queued record.
  Future<void> flush();
}

/// A writer that keeps nothing.
class NoopAgentTraceWriter implements AgentTraceWriter {
  /// Creates the no-op writer.
  const NoopAgentTraceWriter();

  @override
  AgentRunTrace open({
    required String runId,
    String? sessionId,
    String? conversationId,
    String? parentRunId,
  }) => const NoopAgentRunTrace();

  @override
  AgentRunTrace lookup(String runId) => const NoopAgentRunTrace();

  @override
  Future<void> close(String runId) async {}

  @override
  Future<void> flush() async {}
}

/// Reads stored traces for display and export.
abstract interface class AgentTraceReader {
  /// Records of one run, ordered by [AgentTraceRecord.seq].
  Future<List<AgentTraceRecord>> forRun(String runId);

  /// Records of every run in a chat, including delegated children, ordered
  /// by run start and then [AgentTraceRecord.seq].
  Future<List<AgentTraceRecord>> forConversation(String conversationId);
}

/// A reader with no stored traces.
class EmptyAgentTraceReader implements AgentTraceReader {
  /// Creates the empty reader.
  const EmptyAgentTraceReader();

  @override
  Future<List<AgentTraceRecord>> forRun(String runId) async => const [];

  @override
  Future<List<AgentTraceRecord>> forConversation(String conversationId) async =>
      const [];
}

/// The app's trace writer, backed by the encrypted local database.
final agentTraceWriterProvider = Provider<AgentTraceWriter>(
  (ref) => createDriftAgentTraceWriter(ref),
);

/// The app's trace reader, backed by the encrypted local database.
final agentTraceReaderProvider = Provider<AgentTraceReader>(
  (ref) => createDriftAgentTraceReader(ref),
);
