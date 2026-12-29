// SPDX-License-Identifier: MIT
import 'turn_analytics.dart';
import '../../../../features/agent/data/repositories/agent_skill_store_repository.dart';
import '../../../../core/database/database.dart' show AgentRun;
import '../../../../features/agent/domain/memory_store/memory_store.dart';
import '../../../../features/agent/domain/runtime/runtime_settings.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../../../../features/agent/domain/skills/skill_batch_planner.dart';
import '../../../../features/agent/domain/skills/skill_read_models.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../features/workspace/domain/workspace_path.dart';
import '../../../../services/agent/agent_run_lifecycle.dart';
import '../../../../services/api/model_server_tools.dart';
import '../../../privacy/ai_transfer_client_admission.dart'
    show AiTransferAdmissionFailure;
import '../../trace/agent_trace.dart';
import 'capability_gateway.dart';
import 'prompt_types.dart';
import 'session_store.dart';
import 'tool_surface.dart';

/// Sets bounded retries, iterations, and tool concurrency for each turn kind.
class TurnPolicy {
  const TurnPolicy({
    required this.maxIterations,
    this.activeWorkBudget = const Duration(minutes: 10),
    this.closingReserve = const Duration(seconds: 90),
    this.closingShare = 0.25,
    this.watchdogGrace = const Duration(minutes: 2),
    this.graceCallAtCap = true,
    this.apiMaxAttempts = 3,
    this.maxCompressionAttempts = 3,
    this.maxLengthContinuations = 3,
    this.emptyResponseRetryBudget = 3,
    this.maxTruncatedToolCallRetries = 2,
    this.maxDroppedToolCallNudges = 2,
    this.hardStopGuardrails = false,
    this.maxParallelWorkers = 8,
    this.imageGenerateParallelLimit = 4,
    this.maxDelegateCallsPerBatch = 3,
  });
  static const live = TurnPolicy(maxIterations: 500);
  static const child = TurnPolicy(
    maxIterations: 50,
    activeWorkBudget: Duration(minutes: 3),
    closingReserve: Duration(seconds: 45),
  );
  static const review = TurnPolicy(
    maxIterations: 16,
    graceCallAtCap: false,
    activeWorkBudget: Duration(minutes: 2),
    closingReserve: Duration(seconds: 30),
  );
  static const scheduled = TurnPolicy(
    maxIterations: 500,
    hardStopGuardrails: true,
  );
  static const curator = TurnPolicy(maxIterations: 16, graceCallAtCap: false);

  /// Time allowed for work, excluding explicit waits for the user.
  final Duration activeWorkBudget;

  /// The most work time kept back, inside [activeWorkBudget], for one
  /// closing answer with no tools.
  final Duration closingReserve;

  /// The largest share of the work limit the closing reserve may take, so a
  /// short limit still leaves most of its time for work.
  final double closingShare;

  /// The facade can settle even if loop bookkeeping never returns.
  final Duration watchdogGrace;
  final int maxIterations;
  final bool graceCallAtCap;
  final int apiMaxAttempts;
  final int maxCompressionAttempts;
  final int maxLengthContinuations;
  final int emptyResponseRetryBudget;
  final int maxTruncatedToolCallRetries;
  final int maxDroppedToolCallNudges;
  final bool hardStopGuardrails;
  final int maxParallelWorkers;
  final int imageGenerateParallelLimit;
  final int maxDelegateCallsPerBatch;
}

abstract interface class SteeringQueue {
  bool push(
    String text, {
    required int chatMessageId,
    bool plainWebSearch = false,
  });
  List<PendingSteer> drain();
  bool get isEmpty;
}

/// Keeps a queued user message tied to its visible chat row.
class PendingSteer {
  const PendingSteer({
    required this.text,
    required this.chatMessageId,
    required this.at,
    this.plainWebSearch = false,
  });
  final String text;
  final int chatMessageId;
  final DateTime at;
  final bool plainWebSearch;
}

/// Carries the run's authority and frozen tool surface through execution.
class RuntimeTurnScope {
  const RuntimeTurnScope({
    required this.run,
    required this.session,
    required this.kind,
    required this.model,
    required this.workspace,
    required this.token,
    required this.surface,
    required this.skillLedger,
    required this.skillViews,
    required this.memoryApplier,
    required this.trustedUrlFetchHosts,
    required this.attended,
    required this.skillActor,
    required this.userRequestedSkillEdit,
    required this.privateChat,
    required this.projectId,
    required this.settings,
    this.analytics,
    this.learningJobId,
    this.skillRepository,
    this.trace = const NoopAgentRunTrace(),
  });
  final TurnAnalytics? analytics;
  final AgentRun run;
  final AgentSessionRecord session;
  final TurnKind kind;
  final UnifiedModel model;
  final WorkspaceScopeBinding workspace;
  final AgentRunCancellationToken token;
  final ToolSurface surface;
  final SkillReadLedger skillLedger;
  final SkillReadSession skillViews;
  final MemoryBatchApplier memoryApplier;
  final Set<String> trustedUrlFetchHosts;
  final bool attended;
  final SkillActor skillActor;
  final bool userRequestedSkillEdit;
  final bool privateChat;
  final int? projectId;
  final AgentRuntimeSettings settings;

  /// Links review skill versions to their durable learning receipt.
  final int? learningJobId;

  /// One immutable package/planner view for the entire turn.
  final SkillRepository? skillRepository;

  /// The run's private trace; a no-op unless the caller opened one.
  final AgentRunTrace trace;
}

/// Bundles frozen prompt state and new input for a start or resume.
class TurnRequest {
  const TurnRequest({
    required this.scope,
    required this.prompt,
    required this.newInput,
    required this.policy,
    required this.steering,
    this.fallbackModel,
    this.ephemeralPrefix = const [],
    this.cacheDirectives = PromptCacheDirectives.none,
    this.resumeTicket,
    this.plainWebSearch = false,
  });
  final RuntimeTurnScope scope;
  final FrozenPrompt prompt;
  final List<SessionMessageDraft> newInput;
  final TurnPolicy policy;
  final SteeringQueue steering;
  final UnifiedModel? fallbackModel;
  final List<SessionMessage> ephemeralPrefix;
  final PromptCacheDirectives cacheDirectives;
  final RuntimeV2ResumeTicket? resumeTicket;

  /// The user's plain-path web toggle; honoured only when no tools are sent.
  final bool plainWebSearch;
}

/// A 429 from the person's own Google or OpenAI key that ended a model call.
class ProviderRateLimit {
  const ProviderRateLimit({
    required this.provider,
    required this.statusCode,
    this.wait,
  });
  final ApiProviderType provider;
  final int statusCode;

  /// The whole wait the provider asked for, not the bounded retry delay; null
  /// when it named no usable one or the key's quota is used up.
  final Duration? wait;
}

/// Reports the final stop reason and data needed to settle the chat turn.
class TurnOutcome {
  const TurnOutcome({
    required this.reason,
    this.finalText,
    required this.iterationsUsed,
    required this.toolCallCount,
    required this.reviewMemory,
    required this.reviewSkills,
    this.citations = const [],
    this.errorCode,
    this.admissionFailure,
    this.pendingSteers = const [],
    this.finalAssistantMessageId,
    this.partialText,
    this.freeTierContextLimit = false,
    this.freeTierAuthFailure = false,
    this.closing = TurnClosing.none,
    this.closingCause,
    this.rateLimit,
  });
  final TurnStopReason reason;
  final String? finalText;
  final int iterationsUsed;
  final int toolCallCount;
  final bool reviewMemory;
  final bool reviewSkills;
  final List<ModelCitation> citations;
  final String? errorCode;
  final AiTransferAdmissionFailure? admissionFailure;
  final List<PendingSteer> pendingSteers;
  final int? finalAssistantMessageId;

  /// Answer text delivered before the turn stopped without a [finalText]:
  /// the joined parts of a cut-off answer that was being continued.
  final String? partialText;

  /// The free-tier context budget refused the request. Nothing was
  /// condensed (the free-tier client already trims history), so the user is
  /// told to shorten the message rather than that condensing failed.
  final bool freeTierContextLimit;

  /// The free service refused the app's own credential. The person has no
  /// key of their own, so they are never told to check it.
  final bool freeTierAuthFailure;

  /// Who wrote the answer of the turn's closing call.
  ///
  /// A closing is the one no-tools call at a turn's end: at its time limit,
  /// or a research synthesis after a step cap or a model failure. So
  /// [TurnClosing.canned] alone does not mean the time limit was reached;
  /// read [reason] for that. Only a time-limit closing may set aside the cut
  /// call's unknown price under a blocking spending limit.
  final TurnClosing closing;

  /// Why the closing call wrote no answer, as a stable log token; null when
  /// the model answered or no closing ran.
  final String? closingCause;

  /// The direct-key refusal of the last failed model call. It describes the
  /// stop only while [errorCode] is `provider_rate_limited`.
  final ProviderRateLimit? rateLimit;
}

/// Who wrote the answer of a turn's closing call: at the time limit, or a
/// research synthesis after a step cap or a model failure.
enum TurnClosing {
  /// No closing call ran.
  none,

  /// The closing call answered.
  model,

  /// No model answer: the person got the short line and source links.
  canned,
}

abstract interface class TurnHandle {
  int get runId;
  String get runSyncId;
  Stream<TurnEvent> get events;
  Future<TurnOutcome> get outcome;
  void cancel();
}

abstract interface class TurnLoop {
  TurnHandle start(TurnRequest request);
}

abstract interface class RuntimeToolDispatcher {
  Future<ToolExecutionOutcome> dispatch(
    RuntimeTurnScope turn, {
    required String toolCallId,
    required String toolName,
    required Map<String, Object?> arguments,
  });
}
