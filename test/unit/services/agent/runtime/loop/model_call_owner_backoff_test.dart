// SPDX-License-Identifier: MIT
// Controlled native authority/retry qualification; no live provider dispatch.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:unboundchat/services/agent/trace/agent_trace.dart';
import 'package:unboundchat/services/agent/trace/agent_tool_fault.dart';
import 'package:unboundchat/services/agent/runtime/provider/model_attempt_trace.dart';
import 'package:unboundchat/services/agent/runtime/provider/model_attempt_stream.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/services/api/openrouter/model_retry_scope.dart';

import 'package:dio/dio.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart' show AgentRun;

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
import 'package:unboundchat/services/agent/runtime/research/turn_work_budget.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/core/errors/exceptions.dart';

import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';

import '../../../../../helpers/runtime_privacy_fixture.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';

part 'model_attempt_budget_fixtures.dart';
part 'model_call_retry_after_fixtures.dart';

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

class _RetryAfterService extends Fake implements AgentModelService {
  _RetryAfterService({this.reply});
  final Stream<StreamingChunk> Function(int, dynamic)? reply;
  int calls = 0;

  @override
  Stream<StreamingChunk> streamMessage({
    required String modelId,
    required List<ChatMessage> messages,
    dynamic transferPurpose,
    dynamic transferOperation,
    bool Function()? requestIsCurrent,
    String? freeTierPurpose,
    double? temperature,
    int? maxTokens,
    String? reasoningEffort,
    double? topP,
    int? topK,
    double? minP,
    double? topA,
    double? frequencyPenalty,
    double? presencePenalty,
    double? repetitionPenalty,
    int? seed,
    List<String>? stopSequences,
    bool supportsImageGeneration = false,
    bool zdrEnabled = false,
    bool webSearchEnabled = false,
    dynamic webSearchSettings,
    List<Map<String, dynamic>>? tools,
    dynamic serverTools,
    dynamic onServerToolActivity,
    dynamic promptCache,
    bool captureProviderReplay = false,
    dynamic cancelToken,
  }) async* {
    calls++;
    if (reply != null) {
      yield* reply!(calls, cancelToken);
      return;
    }
    if (calls > 1) {
      yield const StreamingChunk(
        content: "Synthetic retry completed",
        finishReason: "stop",
      );
      return;
    }
    final options = RequestOptions(path: '/synthetic-generation');
    throw DioException.badResponse(
      statusCode: 429,
      requestOptions: options,
      response: Response<Object?>(
        requestOptions: options,
        statusCode: 429,
        headers: Headers.fromMap({
          'retry-after': ['60'],
        }),
      ),
    );
  }
}

class _Replies implements HttpClientAdapter {
  _Replies({this.alwaysReject = false});
  final bool alwaysReject;
  int calls = 0;
  bool closed = false;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls++;
    if (alwaysReject || calls == 1) {
      return ResponseBody.fromString(
        '{"error":{"message":"Synthetic rate limit","code":429}}',
        429,
        headers: {
          'content-type': ['application/json'],
          'retry-after': ['60'],
        },
      );
    }
    return ResponseBody.fromString(
      'data: {"choices":[{"delta":{"content":"Synthetic retry completed"},"finish_reason":"stop"}]}\n\n'
      'data: [DONE]\n\n',
      200,
      headers: {
        'content-type': ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) => closed = true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  modelAttemptBudgetTests();
  serverRetryAfterTests();
  final receipts = <Map<String, Object?>>[];
  tearDownAll(() async {
    final path = Platform.environment["UNBOUND_OWNER_BACKOFF_RECEIPT"];
    if (path != null) await File(path).writeAsString(jsonEncode(receipts));
  });
  for (final nativeService in [false, true]) {
    for (final fault in ['account', 'privacy', 'unchanged']) {
      test(
        '${nativeService ? "native HTTP RetryAfter60" : "runner service RetryAfter60"} held retry $fault',
        () async {
          final identity = LocalDataIdentity.authenticated('synthetic-owner');
          final privacy = RuntimePrivacyFixture(identity);
          final policy = await privacy.read(identity);
          final container = privacy.container;
          final fence = AgentAccountWriteFence(
            isMounted: () => true,
            isReady: () =>
                container.read(localDataPartitionAccessProvider) ==
                LocalDataPartitionAccess.ready,
            activeIdentity: () => container.read(localDataIdentityProvider),
          );
          final token = AgentRunCancellationToken(
            runId: 1,
            syncId: 'run-1',
            localDataIdentity: identity,
            privacyPolicy: policy,
            accountWriteAllowed: (captured) =>
                captured != null && fence.allows(captured),
          );
          addTearDown(token.dispose);
          final scope = _scope(token: token);
          final gateway = _Gateway();
          final entered = Completer<void>();
          final release = Completer<void>();
          Future<void> delay(Duration duration) {
            // Both layers carry the server's Retry-After to the runner.
            expect(duration, const Duration(seconds: 60));
            expect(
              entered.isCompleted,
              isFalse,
              reason: 'Only first backoff may be entered',
            );
            entered.complete();
            return release.future;
          }

          final adapter = _Replies();
          final dio = Dio()..httpClientAdapter = adapter;
          addTearDown(() => dio.close(force: true));
          final typed = _RetryAfterService();
          final AgentModelService service = nativeService
              ? OpenRouterService(
                  apiKey: 'synthetic-noncredential',
                  dio: dio,
                  retryDelay: delay,
                )
              : typed;
          final runner = ModelCallRunner(
            models: _Resolver(service),
            gateway: gateway,
            delay: delay,
          );
          var preparations = 0;
          final pending = runner.run(
            scope: scope,
            prepare: (_) async {
              preparations++;
              return const PreparedModelRequest(
                messages: [
                  ChatMessage(
                    role: 'user',
                    content: 'Synthetic authority retry',
                  ),
                ],
                tools: [],
                serverTools: [],
                cache: PromptCacheDirectives.none,
                sentThroughSeq: null,
              );
            },
            model: scope.model,
            emit: (_) {},
          );
          // Observe errors immediately while the controlled wait remains held.
          Object? failure;
          ModelCallResult? result;
          final settled = pending.then<void>(
            (value) => result = value,
            onError: (Object error, StackTrace stack) {
              failure = error;
            },
          );
          try {
            await entered.future.timeout(const Duration(seconds: 3));
            expect(nativeService ? adapter.calls : typed.calls, 1);
            expect(gateway.admissions, 1);
            expect(token.isCancelled, isFalse);
            if (fault == 'account') {
              container
                  .read(localDataPartitionAccessProvider.notifier)
                  .setAccess(LocalDataPartitionAccess.switching);
              expect(token.accountWritesAllowed, isFalse);
              container
                  .read(localDataPartitionAccessProvider.notifier)
                  .setAccess(LocalDataPartitionAccess.ready);
              expect(
                token.accountWritesAllowed,
                isFalse,
                reason: 'Captured production fence must remain closed',
              );
            } else if (fault == 'privacy') {
              await privacy.setEnabled(false);
              expect(policy.isCurrent, isFalse);
              expect((await privacy.read(identity)).isCurrent, isTrue);
              expect(token.accountWritesAllowed, isTrue);
            }
            expect(
              token.isCancelled,
              isFalse,
              reason: 'Authority loss is independent of Stop',
            );
            release.complete();
            await settled.timeout(const Duration(seconds: 3));
            if (fault == 'unchanged') {
              expect(failure, isNull);
              expect(result!.text, 'Synthetic retry completed');
              expect(nativeService ? adapter.calls : typed.calls, 2);
              expect(gateway.admissions, 2);
              expect(preparations, 2);
              expect(gateway.settlements, 2);
            } else {
              expect(result, isNull);
              expect(nativeService ? adapter.calls : typed.calls, 1);
              expect(gateway.admissions, 1);
              expect(preparations, 1);
              expect(gateway.settlements, 1);
              if (fault == 'account') {
                expect(
                  failure,
                  isA<ModelCallFailure>().having(
                    (e) => e.kind,
                    'kind',
                    ModelCallFailureKind.cancelled,
                  ),
                );
              } else {
                expect(
                  failure,
                  isA<AiTransferAdmissionException>().having(
                    (e) => e.reason,
                    'reason',
                    AiTransferAdmissionFailure.contextChanged,
                  ),
                );
              }
            }
            expect(token.isCancelled, isFalse);
            final observedFailure = failure;
            receipts.add({
              'layer': nativeService
                  ? 'openrouter_native_http_retry_after60'
                  : 'runner_service_retry_after60',
              'fault': fault,
              'transport_fetches': adapter.calls,
              'controlled_service_calls': typed.calls,
              'admissions': gateway.admissions,
              'settlements': gateway.settlements,
              'preparations': preparations,
              'is_cancelled': token.isCancelled,
              'account_writes_allowed': token.accountWritesAllowed,
              'captured_policy_current': policy.isCurrent,
              'consumer_failure_type': observedFailure?.runtimeType.toString(),
              'consumer_model_failure_kind': observedFailure is ModelCallFailure
                  ? observedFailure.kind.name
                  : null,
              'consumer_admission_failure':
                  observedFailure is AiTransferAdmissionException
                  ? observedFailure.reason.name
                  : observedFailure is ModelCallFailure
                  ? observedFailure.admissionFailure?.name
                  : null,
              'consumer_completion_matched':
                  result?.text == 'Synthetic retry completed',
            });
          } finally {
            if (!release.isCompleted) release.complete();
            await settled.timeout(const Duration(seconds: 3));
          }
        },
      );
    }
  }
}
