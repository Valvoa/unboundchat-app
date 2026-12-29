// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/core/database/database.dart' show AgentRun;
import 'package:unboundchat/core/database/tables.dart' show AgentRunStatus;
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/loop/model_call_runner.dart';
import 'package:unboundchat/services/agent/runtime/loop/prepared_model_request.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';

class _Resolver extends Fake implements AgentModelResolver {
  @override
  ModelCapabilityProfile profileFor(UnifiedModel model) =>
      const ModelCapabilityProfile(
        supportsTools: false,
        supportsServerWebSearch: false,
        supportsVision: false,
        replayKind: ProviderReplayKind.none,
        contextLength: 128000,
        cacheRoute: PromptCacheRoute.implicitPrefix,
      );
  _Resolver(this.service);
  final AgentModelService service;

  @override
  Future<AgentModelService?> serviceFor(UnifiedModel model) async => service;
}

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}

  int settlements = 0;
  int admissions = 0;
  @override
  Future<GenerationAdmissionReservation?> admitPaidModelCall(
    RuntimeTurnScope turn,
    UnifiedModel model,
  ) async {
    admissions++;
    return null;
  }

  @override
  Future<void> recordModelCallUsage(
    RuntimeTurnScope turn, {
    required UnifiedModel model,
    String? generationId,
    TokenUsage? usage,
    GenerationAdmissionReservation? admission,
    Object? failure,
  }) async {
    settlements++;
  }
}

RuntimeTurnScope _scope({
  AgentRunCancellationToken? token,
  AgentRunTrace trace = const NoopAgentRunTrace(),
}) {
  final now = DateTime.utc(2026, 9, 28);
  final ledger = SkillReadLedger();
  const model = UnifiedModel(
    id: 'gpt-test',
    name: 'GPT-4o',
    provider: ApiProviderType.chatGpt,
  );
  return RuntimeTurnScope(
    run: AgentRun(
      id: 1,
      title: '',
      query: '',
      runType: 'agent_v2',
      status: AgentRunStatus.running,
      createdAt: now,
      updatedAt: now,
      localRevision: 1,
      pendingSync: false,
      isDeleted: false,
      syncId: 'run-1',
    ),
    session: AgentSessionRecord(
      id: 1,
      sessionUuid: 'session-1',
      kind: AgentSessionKind.chat,
      conversationId: 1,
      compressionCount: 0,
      counters: const SessionNudgeCounters(),
      todos: const [],
      state: const {},
      createdAt: now,
      updatedAt: now,
    ),
    trace: trace,
    kind: TurnKind.live,
    model: model,
    workspace: const WorkspaceScopeBinding(conversationId: 1),
    token: token ?? AgentRunCancellationToken(runId: 1, syncId: 'run-1'),
    surface: ToolSurface(
      tools: const [],
      serverTools: const [],
      aliases: const {},
    ),
    skillLedger: ledger,
    skillViews: SkillReadSession(ledger),
    memoryApplier: MemoryBatchApplier(),
    trustedUrlFetchHosts: const {},
    attended: true,
    skillActor: SkillActor.foregroundAgent,
    userRequestedSkillEdit: false,
    privateChat: false,
    projectId: null,
    settings: const AgentRuntimeSettings(),
  );
}

class ProviderAttemptTrace extends NoopAgentRunTrace {
  final records = <AgentTraceRecord>[];
  @override
  bool get enabled => true;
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
  }) {
    records.add(
      AgentTraceRecord(
        runId: 'run-1',
        seq: records.length + 1,
        at: DateTime.utc(2026),
        elapsedMs: 0,
        kind: kind,
        status: status,
        name: name,
        attempt: attempt,
        durationMs: durationMs,
        faultCode: faultCode,
        errorMessage: errorMessage,
        errorOrigin: errorOrigin,
        data: data,
      ),
    );
  }
}

Future<ModelCallResult> callProvider(
  AgentModelService service, {
  ProviderAttemptTrace? trace,
  UnifiedModel? fallback,
  int maxAttempts = 3,
  DateTime Function()? now,
  Future<void> Function(Duration)? delay,
  List<ChatMessage> messages = const [
    ChatMessage(role: 'user', content: 'hello'),
  ],
}) {
  final scope = _scope(trace: trace ?? ProviderAttemptTrace());
  return ModelCallRunner(
    models: _Resolver(service),
    gateway: _Gateway(),
    delay: delay ?? (_) async {},
    now: now,
  ).run(
    scope: scope,
    model: scope.model,
    fallback: fallback,
    emit: (_) {},
    maxAttempts: maxAttempts,
    prepare: (_) async => PreparedModelRequest(
      messages: messages,
      tools: [],
      serverTools: [],
      cache: PromptCacheDirectives.none,
      sentThroughSeq: null,
    ),
  );
}
