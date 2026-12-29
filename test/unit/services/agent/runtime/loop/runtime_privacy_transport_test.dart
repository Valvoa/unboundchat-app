// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/runtime/bridge/orchestrator_runtime_gateway.dart';
import 'package:unboundchat/services/agent/runtime/compression/context_compressor.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/facade/turn_loop_context.dart';
import 'package:unboundchat/services/agent/runtime/loop/model_call_runner.dart';
import 'package:unboundchat/services/agent/runtime/loop/prepared_model_request.dart';
import 'package:unboundchat/services/agent/runtime/loop/steering_queue.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_round_executor.dart';
import 'package:unboundchat/services/agent/runtime/loop/turn_loop.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';

import '../../../../../helpers/runtime_privacy_fixture.dart';
import '../../../../../helpers/test_database.dart';

part 'runtime_privacy_tool_round_fixtures.dart';

const _model = UnifiedModel(
  id: 'synthetic/qualified-model',
  name: 'Qualified synthetic model',
  provider: ApiProviderType.openRouter,
  supportsZdr: true,
);
const _fallback = UnifiedModel(
  id: 'synthetic/qualified-fallback',
  name: 'Qualified synthetic fallback',
  provider: ApiProviderType.openRouter,
  supportsZdr: true,
);

class _Transport implements HttpClientAdapter {
  final bodies = <Map<String, dynamic>>[];
  Map<String, Object?> Function()? response;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final data = options.data;
    bodies.add(
      data is String
          ? (jsonDecode(data) as Map).cast<String, dynamic>()
          : (data as Map).cast<String, dynamic>(),
    );
    final reply =
        response?.call() ??
        {
          'id': 'synthetic-generation-${bodies.length}',
          'choices': [
            {
              'delta': {'content': 'Synthetic answer.'},
              'finish_reason': 'stop',
            },
          ],
          'usage': {
            'prompt_tokens': 10,
            'completion_tokens': 2,
            'total_tokens': 12,
          },
        };
    return ResponseBody.fromString(
      'data: ${jsonEncode(reply)}\n\ndata: [DONE]\n\n',
      200,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _Models extends Fake implements AgentModelResolver {
  _Models(this.service, {this.useFallback = false, this.supportsTools = false});
  final OpenRouterService service;
  final bool useFallback;
  final bool supportsTools;
  @override
  Future<AgentModelService?> serviceFor(UnifiedModel model) async =>
      useFallback && model.id == _model.id ? null : service;
  @override
  ModelCapabilityProfile profileFor(UnifiedModel model) =>
      ModelCapabilityProfile(
        supportsTools: supportsTools,
        supportsServerWebSearch: false,
        supportsVision: false,
        replayKind: ProviderReplayKind.none,
        contextLength: 32768,
        cacheRoute: PromptCacheRoute.none,
      );
}

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}

  int admissions = 0;
  final failures = <Object?>[];
  final usages = <TokenUsage?>[];
  @override
  Future<GenerationAdmissionReservation?> admitPaidModelCall(
    RuntimeTurnScope turn,
    UnifiedModel model,
  ) async => GenerationAdmissionReservation(
    identity: turn.token.localDataIdentity!,
    reservationId: 'synthetic-admission-${++admissions}',
    release: () {},
  );
  @override
  Future<void> recordModelCallUsage(
    RuntimeTurnScope turn, {
    required UnifiedModel model,
    String? generationId,
    TokenUsage? usage,
    GenerationAdmissionReservation? admission,
    Object? failure,
  }) async {
    failures.add(failure);
    usages.add(usage);
  }
}

class _Files extends Fake implements WorkspaceFileStore {}

class _Rig {
  _Rig(this.db);
  final AppDatabase db;
  late RuntimePrivacyFixture privacy;
  late RuntimeTurnScope scope;
  late DriftSessionStore sessions;
  final transport = _Transport();
  final gateway = _Gateway();
  late Dio dio;
  late OpenRouterService service;

  Future<void> initialize({ToolSurface? surface}) async {
    privacy = RuntimePrivacyFixture(db.localDataIdentity, enabled: true);
    sessions = DriftSessionStore(db);
    final conversation = await db
        .into(db.conversations)
        .insertReturning(
          ConversationsCompanion.insert(title: 'Synthetic transport owner'),
        );
    final session = await sessions.openChatSession(conversation.id);
    final run = await AgentRunRepository(db).createRun(
      query: 'Synthetic request',
      title: 'Synthetic owner',
      conversationId: conversation.id,
      runType: 'agent_v2',
    );
    final token = AgentRunCancellationToken(
      runId: run.id,
      syncId: run.syncId!,
      localDataIdentity: db.localDataIdentity,
      admissionBarrier: privacy.barrier,
      privacyPolicy: await privacy.read(db.localDataIdentity),
    );
    addTearDown(token.dispose);
    final ledger = SkillReadLedger();
    scope = RuntimeTurnScope(
      run: run,
      session: session,
      kind: TurnKind.live,
      model: _model,
      workspace: WorkspaceScopeBinding(conversationId: conversation.id),
      token: token,
      surface: surface ?? ToolSurface.empty,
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
    dio = Dio()..httpClientAdapter = transport;
    service = OpenRouterService(
      apiKey: 'synthetic',
      dio: dio,
      retryDelay: (_) async {},
    );
    addTearDown(() => dio.close(force: true));
  }

  Future<ModelCallResult> call({bool fallback = false}) =>
      ModelCallRunner(
        models: _Models(service, useFallback: fallback),
        gateway: gateway,
      ).run(
        scope: scope,
        model: _model,
        fallback: fallback ? _fallback : null,
        emit: (_) {},
        prepare: (_) async => const PreparedModelRequest(
          messages: [ChatMessage(role: 'user', content: 'Synthetic input')],
          tools: [],
          serverTools: [],
          cache: PromptCacheDirectives(),
          sentThroughSeq: null,
        ),
      );

  Future<void> holdAndRevoke(Future<Object?> Function() action) async {
    final entered = Completer<void>();
    final released = Completer<void>();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          entered.complete();
          await released.future;
          handler.next(options);
        },
      ),
    );
    final running = action();
    final refused = expectLater(
      running,
      throwsA(
        anyOf(
          isA<AiTransferAdmissionException>().having(
            (error) => error.reason,
            'reason',
            AiTransferAdmissionFailure.contextChanged,
          ),
          isA<ModelCallFailure>().having(
            (error) => error.admissionFailure,
            'reason',
            AiTransferAdmissionFailure.contextChanged,
          ),
        ),
      ),
    );
    await entered.future.timeout(const Duration(seconds: 2));
    await privacy.setEnabled(false);
    released.complete();
    await refused;
  }
}

void main() {
  _registerKernelToolPrivacyTests();
  for (final fallback in [false, true]) {
    test(
      '${fallback ? 'fallback' : 'main'} final adapter refuses an edit after runtime paid admission',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final rig = _Rig(db);
        await rig.initialize();
        await rig.holdAndRevoke(() => rig.call(fallback: fallback));
        expect(rig.transport.bodies, isEmpty);
        expect(rig.gateway.admissions, 1);
        expect(rig.gateway.failures, hasLength(1));
        expect(rig.scope.token.zdrEnabled, isTrue);
      },
    );
  }

  test(
    'qualified main request sends saved ZDR and earlier usage survives a later refusal',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final rig = _Rig(db);
      await rig.initialize();
      final first = await rig.call();
      expect(first.text, 'Synthetic answer.');
      expect(
        rig.transport.bodies.single['provider'],
        containsPair('zdr', true),
      );
      expect(rig.gateway.failures.single, isNull);
      expect(rig.gateway.usages.single?.promptTokens, 10);
      await rig.holdAndRevoke(rig.call);
      expect(rig.transport.bodies, hasLength(1));
      expect(rig.gateway.usages.first?.promptTokens, 10);
      expect(rig.gateway.failures.first, isNull);
      expect(rig.gateway.failures.last, isNotNull);
    },
  );

  test(
    'compression final adapter refuses an edit and preserves every active transcript row',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final rig = _Rig(db);
      await rig.initialize();
      await rig.sessions.append(rig.scope.session.id, [
        for (var index = 0; index < 12; index++)
          SessionMessageDraft(
            role: index.isEven ? SessionRole.user : SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: [
              SessionTextPart('Synthetic transcript $index ${'x' * 1500}'),
            ],
          ),
      ]);
      final before = await rig.sessions.activeMessages(rig.scope.session.id);
      final request = TurnRequest(
        scope: rig.scope,
        prompt: FrozenPrompt(
          systemPrompt: 'Synthetic system',
          stableChars: 16,
          toolSchemas: const [],
          surface: ToolSurface.empty.toManifest(),
          inputsFingerprint: 'synthetic',
          modelKey: _model.uniqueKey,
          frozenAt: DateTime.utc(2026),
        ),
        newInput: const [],
        policy: TurnPolicy.live,
        steering: SteeringQueueImpl(),
      );
      final context = FacadeTurnLoopContext(
        store: rig.sessions,
        files: _Files(),
        models: _Models(rig.service),
        gateway: rig.gateway,
        compressor: ContextCompressor(
          texts: const HermesPromptTextsAdapter(),
          config: const CompressionConfig(
            protectFirstN: 1,
            protectLastN: 3,
            leanTailFloorTokens: 1,
            leanTailCapTokens: 1,
          ),
        ),
      );
      await rig.holdAndRevoke(
        () => context.maybeCompress(request, forced: true, model: _model),
      );
      expect(rig.transport.bodies, isEmpty);
      expect(rig.gateway.admissions, 1);
      expect(
        (await rig.sessions.activeMessages(
          rig.scope.session.id,
        )).map((row) => row.id),
        before.map((row) => row.id),
      );
      expect(
        (await rig.sessions.getSession(rig.scope.session.id))!.compressionCount,
        0,
      );
    },
  );
}
