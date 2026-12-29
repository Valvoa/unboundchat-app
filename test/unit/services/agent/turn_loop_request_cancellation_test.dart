// SPDX-License-Identifier: MIT
import '../../../helpers/runtime_privacy_fixture.dart';
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart' show AgentRun;
import 'package:unboundchat/core/database/database.dart'
    show ConversationsCompanion;
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/core/database/tables.dart' show AgentRunStatus;
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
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
import 'package:unboundchat/services/agent/runtime/loop/steering_queue.dart';
import 'package:unboundchat/services/agent/runtime/facade/turn_loop_context.dart';
import 'package:unboundchat/services/agent/runtime/compression/context_compressor.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';

import '../../../helpers/test_database.dart';

part 'runtime_retry_cancellation_fixtures.dart';
part 'runtime_auxiliary_cancellation_fixtures.dart';

final class _HeaderStallingAdapter implements HttpClientAdapter {
  int cancelCount = 0;
  int fetchCount = 0;
  final dispatched = Completer<void>();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    fetchCount++;
    unawaited(
      cancelFuture?.whenComplete(() => cancelCount++) ?? Future.value(),
    );
    if (!dispatched.isCompleted) dispatched.complete();
    await Completer<void>().future;
    throw StateError('unreachable');
  }

  @override
  void close({bool force = false}) {}
}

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
  @override
  Future<GenerationAdmissionReservation?> admitPaidModelCall(
    RuntimeTurnScope turn,
    UnifiedModel model,
  ) async => null;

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

RuntimeTurnScope _scope({AgentRunCancellationToken? token}) {
  final now = DateTime.utc(2026, 9, 28);
  final ledger = SkillReadLedger();
  const model = UnifiedModel(
    id: 'openai/gpt-4o',
    name: 'GPT-4o',
    provider: ApiProviderType.openRouter,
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

void main() {
  _registerRetryCancellationTests();
  _registerAuxiliaryCancellationTests();
  test('v2 cancellation aborts a provider request before headers', () async {
    final adapter = _HeaderStallingAdapter();
    final dio = Dio()..httpClientAdapter = adapter;
    addTearDown(() => dio.close(force: true));
    final service = OpenRouterService(apiKey: 'test-key', dio: dio);
    final scope = _scope();
    addTearDown(scope.token.dispose);
    final runner = ModelCallRunner(
      models: _Resolver(service),
      gateway: _Gateway(),
    );

    final pending = runner.run(
      scope: scope,
      prepare: (_) async => const PreparedModelRequest(
        messages: [ChatMessage(role: 'user', content: 'Answer this')],
        tools: [],
        serverTools: [],
        cache: PromptCacheDirectives.none,
        sentThroughSeq: null,
      ),
      model: scope.model,
      emit: (_) {},
      maxAttempts: 1,
    );
    await adapter.dispatched.future.timeout(const Duration(seconds: 10));
    scope.token.cancel();
    await pending
        .then<void>((_) {}, onError: (Object _) {})
        .timeout(const Duration(seconds: 5));

    expect(adapter.cancelCount, 1);
    expect(adapter.fetchCount, 1);
  });

  test(
    'cancelling a v2 model request before headers aborts the provider',
    () async {
      final adapter = _HeaderStallingAdapter();
      final dio = Dio()..httpClientAdapter = adapter;
      addTearDown(() => dio.close(force: true));
      final service = OpenRouterService(apiKey: 'test-key', dio: dio);
      final scope = _scope();
      addTearDown(scope.token.dispose);
      final runner = ModelCallRunner(
        models: _Resolver(service),
        gateway: _Gateway(),
      );

      final pending = runner.run(
        scope: scope,
        prepare: (_) async => const PreparedModelRequest(
          messages: [ChatMessage(role: 'user', content: 'Answer this')],
          tools: [],
          serverTools: [],
          cache: PromptCacheDirectives.none,
          sentThroughSeq: null,
        ),
        model: scope.model,
        emit: (_) {},
        maxAttempts: 1,
      );
      await adapter.dispatched.future.timeout(const Duration(seconds: 10));
      scope.token.cancel();

      await expectLater(
        pending.timeout(const Duration(seconds: 5)),
        throwsA(
          isA<ModelCallFailure>().having(
            (failure) => failure.kind,
            'kind',
            ModelCallFailureKind.cancelled,
          ),
        ),
      );
      expect(adapter.cancelCount, 1);
      expect(adapter.fetchCount, 1);
    },
  );
}
