// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/services/agent/runtime/facade/runtime_graph_start.dart';
import 'package:unboundchat/core/database/database.dart'
    show AgentRun, AppDatabase;
import 'package:drift/native.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_pause_repository.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mocktail/mocktail.dart' show when, any;
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_settings_provider.dart';
import 'package:unboundchat/services/agent/runtime/memory/memory_providers.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_route.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_provider.dart';

import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_learning_job_repository.dart';
import 'package:unboundchat/features/agent/domain/runtime/learning_receipt.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/features/agent/data/providers/agent_chat_settings_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/agent/trace/agent_tool_fault.dart';

import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/cost/generation_cost_recorder.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';

import '../../../../../helpers/test_provider_overrides.dart';
import '../../../../../helpers/test_models.dart';

final _catalogEpochProvider = StateProvider<int>((ref) => 0);
final _serviceRemovedProvider = StateProvider<bool>((ref) => false);

class _IdentityNotifier extends LocalDataIdentityNotifier {
  @override
  LocalDataIdentity build() => const LocalDataIdentity.guest();

  void switchTo(LocalDataIdentity identity) => state = identity;
}

class _TurnGraph {
  _TurnGraph(this.identity);
  final LocalDataIdentity identity;
  bool released = false;
  final Set<int> active = {};
  final Set<int> starting = {};
}

class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
}

class _OpenRouter extends Fake implements OpenRouterService {
  _OpenRouter({this.autoFinish = false, this.isFreeTier = false});
  final bool autoFinish;
  final streams = <StreamController<StreamingChunk>>[];
  final requests = <List<ChatMessage>>[];
  final called = Completer<void>();
  @override
  Future<Uint8List?> generateSpeech({
    dynamic transferPurpose,
    dynamic transferOperation,
    bool Function()? requestIsCurrent,
    required String text,
    required String modelId,
    String voice = 'alloy',
    bool zdrEnabled = false,
    dynamic onProgress,
    dynamic onGeneration,
    dynamic onRefused,
    dynamic cancelToken,
  }) async {
    if (!called.isCompleted) called.complete();
    return null;
  }

  @override
  final bool isFreeTier;
  @override
  get consentAdmission => null;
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
  }) {
    final controller = StreamController<StreamingChunk>();
    streams.add(controller);
    requests.add(messages);
    if (autoFinish) unawaited(controller.close());
    cancelToken?.whenCancel.then((_) => controller.close());
    if (!called.isCompleted) called.complete();
    return controller.stream;
  }
}

class _Quota extends Fake implements FreeTierService {
  _Quota({this.exhausted = false, this.initialUsed = 0});
  final bool exhausted;
  final int initialUsed;
  int reads = 0;

  @override
  Future<FreeTierStatus> getStatus() async {
    reads++;
    return reads == 1
        ? FreeTierStatus(
            messagesUsed: initialUsed,
            costUsd: 0,
            isExhausted: false,
          )
        : exhausted
        ? FreeTierStatus.exhausted()
        : const FreeTierStatus(messagesUsed: 1, costUsd: 0, isExhausted: false);
  }
}

class _Cost extends Fake implements GenerationCostRecorder {
  final models = <String>[];
  final services = <OpenRouterService?>[];
  @override
  Future<T> runPaid<T>({
    ApiProviderType provider = ApiProviderType.openRouter,
    required String modelId,
    required Future<T> Function(PaidGenerationAttempt attempt) request,
    OpenRouterService? service,
    bool free = false,
    dynamic parent,
  }) {
    models.add(modelId);
    services.add(service);
    return request(PaidGenerationAttempt());
  }
}

class _ChatSettings extends Fake implements AgentChatSettingsResolver {
  @override
  Future<AgentChatSettings> resolve(String? overrideJson) async =>
      AgentChatSettings.defaults();
}

class _Budget extends BudgetNotifier {
  final entered = Completer<void>();
  final allow = Completer<bool>();
  @override
  BudgetSettings build() => const BudgetSettings();
  @override
  Future<bool> shouldBlockSending() {
    if (!entered.isCompleted) entered.complete();
    return allow.future;
  }
}

void main() {
  for (final load in [
    'saved opt-outs',
    'malformed settings',
    'fresh install',
  ]) {
    test('first send resolves $load before preparing the prompt', () async {
      final preferences = Completer<SharedPreferences>();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final (container, service) = _liveRig(
        extra: [
          runtimeV2DataMigrationProvider.overrideWith((ref) async {}),
          localDataSharedPreferencesProvider(
            const LocalDataIdentity.guest(),
          ).overrideWith((ref) => preferences.future),
        ],
      );
      final prefs = await SharedPreferences.getInstance();
      if (load != 'fresh install') {
        await prefs.setString(
          AgentRuntimeSettingsNotifier.storageKey,
          load == 'malformed settings'
              ? '{'
              : jsonEncode({
                  'memoryEnabled': false,
                  'userProfileEnabled': false,
                  'backgroundLearningEnabled': false,
                }),
        );
      }
      final memory = container.read(memoryRepositoryProvider);
      await memory.addFromArchive(
        'PRIVATE_MEMORY_CANARY',
        target: HermesMemoryTarget.memory,
      );
      await memory.addFromArchive(
        'PRIVATE_PROFILE_CANARY',
        target: HermesMemoryTarget.user,
      );
      final chat = await container
          .read(conversationRepositoryProvider)
          .createConversation(title: 'Runtime settings admission');
      final facade = container.read(agentRuntimeFacadeProvider);
      final send = facade.send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: 'Hello',
          model: testModelClaude35,
          identity: const LocalDataIdentity.guest(),
        ),
      );
      // Let every other graph dependency settle while preference I/O is held.
      await Future.any<void>([
        service.called.future,
        Future<void>.delayed(const Duration(milliseconds: 300)),
      ]);
      final prematureRequests = service.requests.length;
      preferences.complete(prefs);
      expect((await send).status, RuntimeSendStatus.started);
      await service.called.future;
      final system = service.requests.first.first.content;
      await facade.stop(chat.id);
      expect(
        prematureRequests,
        0,
        reason: 'No model request before identity settings load',
      );
      if (load == 'fresh install') {
        expect(system, contains('PRIVATE_MEMORY_CANARY'));
        expect(system, contains('PRIVATE_PROFILE_CANARY'));
      } else {
        expect(system, isNot(contains('PRIVATE_MEMORY_CANARY')));
        expect(system, isNot(contains('PRIVATE_PROFILE_CANARY')));
      }
      if (load == 'malformed settings') {
        expect(
          logs,
          contains(
            allOf(
              contains('agent.runtime_memory_settings_load.degraded'),
              contains('errorCode=async_read_failed'),
              contains('errorRuntimeType='),
            ),
          ),
        );
        expect(logs.join('\n'), isNot(contains('private-canary')));
        expect(logs, everyElement(isNot(contains('PRIVATE_MEMORY_CANARY'))));
        expect(logs, everyElement(isNot(contains('PRIVATE_PROFILE_CANARY'))));
      }
    });
  }

  for (final outcome in [
    'success',
    'error',
    'exhausted',
    'stop',
    'last message',
  ]) {
    test('v2 plain free-tier quota refreshes after $outcome', () async {
      final service = _OpenRouter(isFreeTier: true);
      final exhausted = outcome == 'exhausted' || outcome == 'last message';
      final quota = _Quota(
        exhausted: exhausted,
        initialUsed: outcome == 'last message' ? 9 : 0,
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final (container, _) = _liveRig(
        realQuota: true,
        extra: [
          asyncOpenRouterServiceProvider.overrideWith((ref) async => service),
          freeTierServiceProvider.overrideWith((ref) async => quota),
          agentToolFaultSinkProvider.overrideWithValue(
            const NoopAgentToolFaultSink(),
          ),
        ],
      );
      final subscription = container.listen(freeTierStatusProvider, (_, _) {});
      addTearDown(subscription.close);
      expect(
        (await container.read(freeTierStatusProvider.future)).messagesRemaining,
        outcome == 'last message' ? 1 : 10,
      );
      final chat = await container
          .read(conversationRepositoryProvider)
          .createConversation(title: 'Quota refresh');
      final facade = container.read(agentRuntimeFacadeProvider);
      await container.read(asyncOpenRouterServiceProvider.future);
      expect(
        facade.routeFor(conversation: chat, model: testModelClaude35),
        RuntimeRoute.v2Plain,
      );
      final sent = await facade.send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: 'Hello',
          model: testModelClaude35,
          identity: const LocalDataIdentity.guest(),
        ),
      );
      expect(sent.status, RuntimeSendStatus.started);
      await service.called.future;
      expect(quota.reads, 1, reason: 'Do not refresh before settlement');
      final settled = facade
          .watchTurn(chat.id)
          .firstWhere((state) => !state.active && state.lastStopReason != null);
      if (outcome == 'stop') {
        await facade.stop(chat.id);
      } else {
        if (outcome == 'error' || outcome == 'exhausted') {
          service.streams.single.addError(
            OpenRouterException(
              'Synthetic rejection',
              statusCode: outcome == 'exhausted' ? 429 : 400,
              code: outcome == 'exhausted'
                  ? ApiErrorCode.freeTierExhausted
                  : ApiErrorCode.freeTierBadRequest,
            ),
          );
        } else {
          service.streams.single.add(
            const StreamingChunk(content: 'Done', finishReason: 'stop'),
          );
        }
        await service.streams.single.close();
      }
      await settled;
      // Stop joins the complete owner, including terminal bookkeeping.
      await facade.stop(chat.id);
      await container.pump();
      final status = await container.read(freeTierStatusProvider.future);
      expect(status.messagesRemaining, exhausted ? 0 : 9);
      expect(
        status.availability,
        exhausted
            ? FreeTierAvailability.exhausted
            : FreeTierAvailability.available,
      );
      expect(quota.reads, 2);
      expect(
        logs.where((line) => line.contains('chat.free_tier_refresh.observed')),
        hasLength(1),
      );
      if (outcome == 'error') {
        expect(logs.join('\n'), contains('provider_free_tier_bad_request'));
      }
    });
  }

  for (final route in [RuntimeRoute.v2Plain, RuntimeRoute.v2Agent]) {
    test('v2 paid $route turn leaves the free-tier quota cached', () async {
      final model = route == RuntimeRoute.v2Agent
          ? testModelClaude35
          : const UnifiedModel(
              id: 'paid-plain',
              name: 'Paid plain',
              provider: ApiProviderType.openRouter,
            );
      final quota = _Quota();
      final (container, service) = _liveRig(
        realQuota: true,
        extra: [freeTierServiceProvider.overrideWith((ref) async => quota)],
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final subscription = container.listen(freeTierStatusProvider, (_, _) {});
      addTearDown(subscription.close);
      await container.read(freeTierStatusProvider.future);
      final chat = await container
          .read(conversationRepositoryProvider)
          .createConversation(title: 'Paid turn');
      final facade = container.read(agentRuntimeFacadeProvider);
      await container.read(asyncOpenRouterServiceProvider.future);
      expect(facade.routeFor(conversation: chat, model: model), route);
      await facade.send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: 'Hello',
          model: model,
          identity: const LocalDataIdentity.guest(),
        ),
      );
      await service.called.future;
      service.streams.single.add(
        const StreamingChunk(content: 'Done', finishReason: 'stop'),
      );
      final settled = facade
          .watchTurn(chat.id)
          .firstWhere((state) => !state.active && state.lastStopReason != null);
      await service.streams.single.close();
      await settled;
      await facade.stop(chat.id);
      await container.pump();
      expect(
        (await container.read(freeTierStatusProvider.future)).messagesRemaining,
        10,
      );
      expect(quota.reads, 1);
      expect(
        logs.where((line) => line.contains('chat.free_tier_refresh.observed')),
        isEmpty,
      );
    });
  }

  test('send starts after a second provider change during reload', () async {
    final old = _OpenRouter();
    final stale = _OpenRouter();
    final current = _OpenRouter();
    final loading = Completer<OpenRouterService?>();
    final refreshed = Completer<OpenRouterService?>();
    final loads = <int>[];
    final (container, _) = _liveRig(
      extra: [
        asyncOpenRouterServiceProvider.overrideWith((ref) {
          final epoch = ref.watch(_catalogEpochProvider);
          loads.add(epoch);
          return switch (epoch) {
            0 => Future.value(old),
            1 => loading.future,
            _ => refreshed.future,
          };
        }),
      ],
    );
    final chat = await container
        .read(conversationRepositoryProvider)
        .createConversation(title: 'Provider reload');
    final facade = container.read(agentRuntimeFacadeProvider);
    await container.read(agentLearningCoordinatorProvider.future);
    await container.read(asyncOpenRouterServiceProvider.future);
    await container.pump();
    container.read(_catalogEpochProvider.notifier).state = 1;
    final send = facade.send(
      RuntimeSendRequest(
        conversationId: chat.id,
        isNewConversation: false,
        text: 'Hello',
        model: testModelClaude35,
        identity: const LocalDataIdentity.guest(),
      ),
    );
    await _until(() => loads.contains(1));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    // No later provider read may rescue the send's original wait.
    container.read(_catalogEpochProvider.notifier).state = 2;
    loading.complete(stale);
    refreshed.complete(current);
    final accepted = await send.timeout(
      const Duration(seconds: 2),
      onTimeout: () => fail('Send was stranded by the provider reload'),
    );
    expect(accepted.status, RuntimeSendStatus.started);
    await current.called.future.timeout(const Duration(seconds: 2));
    expect(old.streams, isEmpty);
    expect(stale.streams, isEmpty);
    await facade.stop(chat.id);
    await _until(() => !facade.isTurnActive(chat.id));
  });

  test(
    'a refresh finishing after an identity switch cannot pay the new client',
    () async {
      final available = Completer<OpenRouterService?>();
      final other = _OpenRouter(autoFinish: true);
      final cost = _Cost();
      const image = UnifiedModel(
        id: 'test-image',
        name: 'Image',
        provider: ApiProviderType.openRouter,
        supportsImageGeneration: true,
      );
      final (container, _) = _liveRig(
        extra: [
          localDataIdentityProvider.overrideWith(_IdentityNotifier.new),
          allModelsProvider.overrideWith((ref) => [image]),
          asyncOpenRouterServiceProvider.overrideWith((ref) {
            return ref.watch(localDataIdentityProvider).isGuest
                ? available.future
                : Future.value(other);
          }),
          generationCostRecorderProvider.overrideWithValue(cost),
        ],
      );
      final kernel = container.read(agentCapabilityKernelProvider);
      final run = await container
          .read(agentRunRepositoryProvider)
          .createRun(
            query: 'Refresh',
            title: 'Ownership',
            metadata: {
              agentPermissionsMetadataKey: AgentPermissionState(
                grants: AgentPermissionCategory.values.toSet(),
              ).toJson(),
            },
          );
      final result = kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'agent_generate_image',
          arguments: const {'prompt': 'Tree'},
          executionScope: kernel.executionScopeForTier(
            AgentCapabilityTier.agent,
          ),
        ),
      );
      // The tool is now waiting for the guest client. Nothing else listens to
      // the provider, so the switch below is a second change during loading.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      (container.read(localDataIdentityProvider.notifier) as _IdentityNotifier)
          .switchTo(LocalDataIdentity.authenticated('other-account'));
      await container.pump();
      available.complete(other);
      final settled = await result.timeout(
        const Duration(seconds: 5),
        onTimeout: () => fail('Tool wait was stranded by the provider rebuild'),
      );
      expect(settled.error, isNotNull);
      expect(cost.services, isEmpty);
    },
  );

  for (final name in [
    'agent_generate_image',
    'agent_text_to_speech',
    'agent_workspace_extract_ocr',
    'agent_workspace_annotate_ui_screenshot',
  ]) {
    test('$name waits for OpenRouter refresh', () async {
      final old = _OpenRouter(autoFinish: true);
      final refreshed = _OpenRouter(autoFinish: true);
      final available = Completer<OpenRouterService?>();
      final cost = _Cost();
      const image = UnifiedModel(
        id: 'test-image',
        name: 'Image',
        provider: ApiProviderType.openRouter,
        supportsImageGeneration: true,
      );
      final (container, _) = _liveRig(
        extra: [
          allModelsProvider.overrideWith((ref) => [image]),
          asyncOpenRouterServiceProvider.overrideWith((ref) {
            return ref.watch(_catalogEpochProvider) == 0
                ? Future.value(old)
                : available.future;
          }),
          generationCostRecorderProvider.overrideWithValue(cost),
        ],
      );
      await container.read(asyncOpenRouterServiceProvider.future);
      final kernel = container.read(agentCapabilityKernelProvider);
      final run = await container
          .read(agentRunRepositoryProvider)
          .createRun(
            query: 'Refresh',
            title: 'Tool',
            metadata: {
              agentPermissionsMetadataKey: AgentPermissionState(
                grants: AgentPermissionCategory.values.toSet(),
              ).toJson(),
            },
          );
      final file = await container
          .read(agentWorkspaceRepositoryProvider)
          .createBinaryArtifact(
            run: run,
            fileName: 'screen.png',
            bytes: [1, 2, 3],
            mimeType: 'image/png',
          );
      container.read(_catalogEpochProvider.notifier).state++;
      expect(container.read(asyncOpenRouterServiceProvider).isLoading, isTrue);
      var settled = false;
      final result = kernel
          .execute(
            AgentCapabilityCall(
              run: run,
              name: name,
              modelId: 'test-vision',
              modelSupportsVision: true,
              arguments: name == 'agent_generate_image'
                  ? {'prompt': 'Tree'}
                  : name == 'agent_text_to_speech'
                  ? {'text': 'Hello'}
                  : {'file_id': file.syncId ?? file.id.toString()},
              executionScope: kernel.executionScopeForTier(
                AgentCapabilityTier.agent,
              ),
            ),
          )
          .whenComplete(() => settled = true);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        settled,
        isFalse,
        reason: 'Tool must wait for the refreshed client',
      );
      expect(cost.services, isEmpty);
      available.complete(refreshed);
      await result;
      expect(cost.services, [refreshed]);
      expect(container.read(agentCapabilityKernelProvider), same(kernel));
    });
  }

  // Send, interrupted resume and saved permission resume all reserve their
  // graph through acquireRuntimeGraphStart (_LazyRuntimeFacade._beginStart).
  test('graph start retries a graph released before reservation', () async {
    final old = _TurnGraph(const LocalDataIdentity.guest());
    final next = _TurnGraph(const LocalDataIdentity.guest());
    var resolves = 0;
    final graph = await acquireRuntimeGraphStart<_TurnGraph>(
      conversationId: 7,
      resolve: () {
        if (resolves++ == 0) {
          // The replacement lands between resolution and the caller resuming.
          scheduleMicrotask(() => old.released = true);
          return Future.value(old);
        }
        return Future.value(next);
      },
      isReleased: (graph) => graph.released,
      isStarting: (graph, id) => graph.starting.contains(id),
      waitForStart: (graph, id) async {},
      beginStart: (graph, id) => graph.starting.add(id),
      endStart: (graph, id) => graph.starting.remove(id),
    );
    expect(graph, same(next));
    expect(old.starting, isEmpty);
    expect(next.starting, {7});
  });

  test('desktop exit guard counts and stops the live turn', () async {
    final (container, service) = _liveRig();
    final guard = container.read(desktopExitGuardProvider);
    expect(guard.runningWorkCount, 0);
    expect(container.exists(agentRuntimeFacadeProvider), isFalse);
    final chat = await container
        .read(conversationRepositoryProvider)
        .createConversation(title: 'Exit guard');
    final facade = container.read(agentRuntimeFacadeProvider);
    expect(guard.runningWorkCount, 0);

    final sent = await facade.send(
      RuntimeSendRequest(
        conversationId: chat.id,
        isNewConversation: false,
        text: 'Hello',
        model: testModelClaude35,
        identity: const LocalDataIdentity.guest(),
      ),
    );
    expect(sent.status, RuntimeSendStatus.started);
    await service.called.future;
    expect(guard.runningWorkCount, 1);

    await guard.stopRunningWork();
    await _until(() => !facade.isTurnActive(chat.id));
    expect(guard.runningWorkCount, 0);
  });

  test('saved permission resume follows the current graph and Stop', () async {
    final (container, service) = _liveRig();
    final chat = await container
        .read(conversationRepositoryProvider)
        .createConversation(title: 'Saved permission');
    final facade = container.read(agentRuntimeFacadeProvider);
    final request = RuntimeSendRequest(
      conversationId: chat.id,
      isNewConversation: false,
      text: 'Hello',
      model: testModelClaude35,
      identity: const LocalDataIdentity.guest(),
    );
    final first = await facade.send(request);
    expect(first.status, RuntimeSendStatus.started);
    await service.called.future;
    await facade.stop(chat.id);
    await _until(() => !facade.isTurnActive(chat.id));
    await facade.reconcileAtStartup();
    container.invalidate(runtimeRunContextRegistryProvider);
    await container.pump();
    await container.read(agentLearningCoordinatorProvider.future);
    final contexts = container.read(runtimeRunContextRegistryProvider);
    final states = <RuntimeTurnState>[];
    final subscription = facade.watchTurn(chat.id).listen(states.add);
    addTearDown(subscription.cancel);
    final runs = container.read(agentRunRepositoryProvider);
    final run = await _parkReadFilePause(
      container,
      chat.id,
      first.assistantMessageId,
    );
    await container
        .read(agentOrchestratorServiceProvider)
        .recheckPermissionWaits();
    await _until(() => service.streams.length == 2);
    expect(facade.isTurnActive(chat.id), isTrue);
    final predecessor = contexts.lookup(run.id)!;
    expect(predecessor.token.isCancelled, isFalse);
    await _until(
      () => states.any((state) => state.runId == run.id && state.active),
    );
    final second = await facade.send(request);
    expect(second.status, RuntimeSendStatus.queuedAsSteer);
    expect(service.streams.length, 2);
    await facade.stop(chat.id);
    // The queued steer runs only after the stopped run has settled.
    await _until(() => service.streams.length == 3);
    expect(contexts.lookup(run.id), isNull);
    expect(predecessor.token.isCancelled, isTrue);
    final successorState = states.lastWhere(
      (state) => state.active && state.runId != run.id,
    );
    final successor = contexts.lookup(successorState.runId!)!;
    expect(identical(successor.token, predecessor.token), isFalse);
    expect(successor.token.isCancelled, isFalse);
    expect(successor.token.requestIsCurrent, isTrue);
    await facade.stop(chat.id);
    await _until(() => !facade.isTurnActive(chat.id));
    expect((await runs.getRun(run.id)).status, AgentRunStatus.cancelled);
  });

  for (final reopenIdentity in [
    const LocalDataIdentity.guest(),
    LocalDataIdentity.authenticated('synthetic-replacement'),
  ]) {
    test(
      'queued user steer cannot survive closed graph to ${reopenIdentity.isAuthenticated ? 'another account' : 'same identity ABA'}',
      () async {
        final (container, service) = _liveRig();
        final chat = await container
            .read(conversationRepositoryProvider)
            .createConversation(title: 'Revoked queued owner');
        final facade = container.read(agentRuntimeFacadeProvider);
        final request = RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: 'Synthetic request',
          model: testModelClaude35,
          identity: const LocalDataIdentity.guest(),
        );
        final first = await facade.send(request);
        expect(first.status, RuntimeSendStatus.started);
        await service.called.future;
        final contexts = container.read(runtimeRunContextRegistryProvider);
        final visible = await facade.watchTurn(chat.id).first;
        final owner = contexts.lookup(visible.runId!)!;
        expect(
          (await facade.send(request)).status,
          RuntimeSendStatus.queuedAsSteer,
        );
        final barrier = container.read(localDataWorkAdmissionBarrierProvider);
        final generation = barrier.graphGeneration;
        await barrier.closeAndWait();
        expect(owner.token.isCancelled, isTrue);
        expect(facade.isTurnActive(chat.id), isFalse);
        expect(contexts.lookup(owner.run.id), isNull);
        expect(service.streams, hasLength(1));
        barrier.open(reopenIdentity);
        expect(barrier.graphGeneration, isNot(generation));
        expect(service.streams, hasLength(1));
        expect(
          (await container
                  .read(agentRunRepositoryProvider)
                  .getRun(owner.run.id))
              .status,
          AgentRunStatus.cancelled,
        );
      },
    );
  }

  test(
    'Stop during a saved permission resume start cancels the turn',
    () async {
      final (container, service) = _liveRig();
      final chat = await container
          .read(conversationRepositoryProvider)
          .createConversation(title: 'Resume stop');
      final facade = container.read(agentRuntimeFacadeProvider);
      final first = await facade.send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: 'Hello',
          model: testModelClaude35,
          identity: const LocalDataIdentity.guest(),
        ),
      );
      await service.called.future;
      await facade.stop(chat.id);
      await _until(() => !facade.isTurnActive(chat.id));
      await facade.reconcileAtStartup();
      final contexts = container.read(runtimeRunContextRegistryProvider);
      final run = await _parkReadFilePause(
        container,
        chat.id,
        first.assistantMessageId,
      );
      final resumed = container
          .read(agentOrchestratorServiceProvider)
          .recheckPermissionWaits();
      // Catch the reservation before the resumed turn is registered. The
      // window is one session read, so poll between microtasks.
      for (var round = 0; round < 2000; round++) {
        for (var hop = 0; hop < 50; hop++) {
          if (facade.isTurnActive(chat.id)) break;
          await Future<void>.value();
        }
        if (facade.isTurnActive(chat.id)) break;
        await Future<void>.delayed(Duration.zero);
      }
      expect(facade.isTurnActive(chat.id), isTrue);
      expect(
        contexts.lookup(run.id),
        isNull,
        reason: 'Stop must be issued before the resumed turn registers',
      );
      // The model stream never finishes, so Stop is the only way this settles.
      await facade
          .stop(chat.id)
          .timeout(
            const Duration(seconds: 5),
            onTimeout: () => fail('Stop waited for the whole resumed turn'),
          );
      await _until(() => !facade.isTurnActive(chat.id));
      await resumed;
      expect(
        (await container.read(agentRunRepositoryProvider).getRun(run.id))
            .status,
        AgentRunStatus.cancelled,
      );
    },
  );

  test(
    'old-identity kernel must not use the new identity OpenRouter service',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      final directory = Directory.systemTemp.createTempSync('review_identity_');
      final oldPaths = PathProviderPlatform.instance;
      AppDirectories.clearCache();
      PathProviderPlatform.instance = _Paths(directory.path);
      addTearDown(() {
        AppDirectories.clearCache();
        PathProviderPlatform.instance = oldPaths;
        directory.deleteSync(recursive: true);
      });
      final fixture = createTestOverrides(models: [testModelClaude35]);
      addTearDown(fixture.db.close);
      final guestService = _OpenRouter(autoFinish: true);
      final otherService = _OpenRouter(autoFinish: true);
      final cost = _Cost();
      const image = UnifiedModel(
        id: 'test-image',
        name: 'Image',
        provider: ApiProviderType.openRouter,
        supportsImageGeneration: true,
      );
      final container = ProviderContainer(
        overrides: [
          ...fixture.overrides.where(
            (override) => override.origin != allModelsProvider,
          ),
          localDataIdentityProvider.overrideWith(_IdentityNotifier.new),
          agentRunRepositoryProvider.overrideWith(
            (ref) => AgentRunRepository(fixture.db),
          ),
          allModelsProvider.overrideWith((ref) => [image]),
          asyncOpenRouterServiceProvider.overrideWith(
            (ref) async => ref.watch(localDataIdentityProvider).isAuthenticated
                ? otherService
                : guestService,
          ),
          generationCostRecorderProvider.overrideWithValue(cost),
        ],
      );
      addTearDown(container.dispose);
      await container.read(asyncOpenRouterServiceProvider.future);
      final kernel = container.read(agentCapabilityKernelProvider);
      final run = await container
          .read(agentRunRepositoryProvider)
          .createRun(
            query: 'Test',
            title: 'Media',
            metadata: {
              agentPermissionsMetadataKey: AgentChatSettings.defaults()
                  .toPermissionState()
                  .toJson(),
            },
          );
      final call = AgentCapabilityCall(
        run: run,
        name: 'agent_generate_image',
        arguments: const {'prompt': 'A tree'},
        executionScope: kernel.executionScopeForTier(AgentCapabilityTier.agent),
      );
      (container.read(localDataIdentityProvider.notifier) as _IdentityNotifier)
          .switchTo(LocalDataIdentity.authenticated('other-account'));
      await container.pump();
      await container.read(asyncOpenRouterServiceProvider.future);
      expect(
        container.read(agentCapabilityKernelProvider),
        isNot(same(kernel)),
      );
      // Live permission admission now rejects a retired owner before the
      // executor can resolve media services or persist permission changes.
      await expectLater(
        kernel.execute(call),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      expect(cost.services, isEmpty);
      expect(
        cost.services.where((s) => identical(s, otherService)),
        isEmpty,
        reason: 'guest-identity kernel reached the other account service',
      );
    },
  );

  test('send uses a live graph after the model catalog changes', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    final directory = Directory.systemTemp.createTempSync('runtime_graph_');
    final oldPaths = PathProviderPlatform.instance;
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _Paths(directory.path);
    addTearDown(() {
      AppDirectories.clearCache();
      PathProviderPlatform.instance = oldPaths;
      directory.deleteSync(recursive: true);
    });
    final fixture = createTestOverrides(models: [testModelClaude35]);
    addTearDown(fixture.db.close);
    final openRouter = Completer<OpenRouterService?>();
    final container = ProviderContainer(
      overrides: [
        ...fixture.overrides.where(
          (override) => override.origin != allModelsProvider,
        ),
        allModelsProvider.overrideWith((ref) {
          ref.watch(_catalogEpochProvider);
          return [testModelClaude35];
        }),
        asyncOpenRouterServiceProvider.overrideWith((ref) => openRouter.future),
        aiTransferConsentApplePlatformProvider.overrideWithValue(true),
      ],
    );
    addTearDown(container.dispose);
    final facade = container.read(agentRuntimeFacadeProvider);
    const request = RuntimeSendRequest(
      conversationId: 1,
      isNewConversation: false,
      text: 'Hello',
      model: testModelClaude35,
      identity: LocalDataIdentity.guest(),
    );

    expect(
      (await facade.send(request)).status,
      RuntimeSendStatus.blockedConsent,
    );
    final firstLearning = await container.read(
      agentLearningCoordinatorProvider.future,
    );
    container.read(_catalogEpochProvider.notifier).state++;
    await container.pump();
    // Exercise send before graph-retention checks so the old implementation
    // fails with the device's Riverpod invalid-Ref error.
    expect(
      (await facade.send(request)).status,
      RuntimeSendStatus.blockedConsent,
    );
    expect(
      await container.read(agentLearningCoordinatorProvider.future),
      same(firstLearning),
    );
    openRouter.complete(null);
    await container.pump();
    expect(
      (await facade.send(request)).status,
      RuntimeSendStatus.blockedConsent,
    );
    expect(
      await container.read(agentLearningCoordinatorProvider.future),
      same(firstLearning),
    );

    // A real identity-scoped dependency may still be replaced. The facade
    // handed to the UI must follow that new graph.
    container.invalidate(runtimeRunContextRegistryProvider);
    await container.pump();
    final replacement = await container.read(
      agentLearningCoordinatorProvider.future,
    );
    expect(identical(replacement, firstLearning), isFalse);
    expect(
      (await facade.send(request)).status,
      RuntimeSendStatus.blockedConsent,
    );
    expect(facade.isTurnActive(1), isFalse);
    expect(
      facade.routeFor(conversation: null, model: testModelClaude35),
      RuntimeRoute.v2Plain,
    );
  });

  test(
    'retired real learning coordinator refuses receipt mutation after barrier ABA',
    () async {
      final (container, _) = _liveRig();
      final coordinator = await container.read(
        agentLearningCoordinatorProvider.future,
      );
      final db = container.read(databaseProvider);
      final conversations = container.read(conversationRepositoryProvider);
      final chat = await conversations.createConversation(
        title: 'Synthetic receipt owner',
      );
      final jobs = container.read(agentLearningJobRepositoryProvider);
      final action = LearningAction(
        kind: LearningActionKind.memoryProposalStaged,
        label: 'Synthetic proposal',
        proposalJson: const MemoryProposal(
          target: 'memory',
          summary: 'Synthetic change',
          operations: [
            {'action': 'add', 'content': 'Synthetic fact'},
          ],
        ).toJson(),
      );
      await jobs.insertPending(
        kind: 'memoryReview',
        conversationId: chat.id,
        status: LearningJobStatus.completed,
        result: {
          'actions': [action.toJson()],
          'resolved': <int>[],
        },
      );
      final receipt = (await coordinator.watchReceipts(chat.id).first).single;
      final barrier = container.read(localDataWorkAdmissionBarrierProvider);
      await barrier.closeAndWait();
      barrier.open(db.localDataIdentity);
      await expectLater(
        coordinator.approveProposal(receipt, action),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      expect((await db.select(db.agentMemories).get()), isEmpty);
      final saved = await jobs.byUuid(receipt.jobUuid);
      expect(jobs.decodeResult(saved!)['resolved'], isEmpty);
    },
  );

  test('switching local identity creates a new runtime graph', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    final directory = Directory.systemTemp.createTempSync('runtime_identity_');
    final oldPaths = PathProviderPlatform.instance;
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _Paths(directory.path);
    addTearDown(() {
      AppDirectories.clearCache();
      PathProviderPlatform.instance = oldPaths;
      directory.deleteSync(recursive: true);
    });
    final fixture = createTestOverrides(models: [testModelClaude35]);
    addTearDown(fixture.db.close);
    final accountDb = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: LocalDataIdentity.authenticated('other-account'),
    );
    addTearDown(accountDb.close);
    final container = ProviderContainer(
      overrides: [
        ...fixture.overrides.where(
          (override) => override.origin != databaseProvider,
        ),
        databaseProvider.overrideWith(
          (ref) => ref.watch(localDataIdentityProvider).isGuest
              ? fixture.db
              : accountDb,
        ),
        agentRunRepositoryProvider.overrideWith(
          (ref) => AgentRunRepository(ref.watch(databaseProvider)),
        ),
        localDataIdentityProvider.overrideWith(_IdentityNotifier.new),
        localDataWorkAdmissionBarrierProvider.overrideWith(
          (ref) => LocalDataWorkAdmissionBarrier(
            ref.watch(localDataIdentityProvider),
          ),
        ),
        aiTransferConsentApplePlatformProvider.overrideWithValue(true),
      ],
    );
    addTearDown(container.dispose);

    final facade = container.read(agentRuntimeFacadeProvider);
    final first = await container.read(agentLearningCoordinatorProvider.future);
    expect(
      (await facade.send(
        const RuntimeSendRequest(
          conversationId: 1,
          isNewConversation: false,
          text: 'Before',
          model: testModelClaude35,
          identity: LocalDataIdentity.guest(),
        ),
      )).status,
      RuntimeSendStatus.blockedConsent,
    );
    (container.read(localDataIdentityProvider.notifier) as _IdentityNotifier)
        .switchTo(LocalDataIdentity.authenticated('other-account'));
    await container.pump();
    expect(container.read(databaseProvider), same(accountDb));
    expect(
      container.read(agentRunRepositoryProvider).localDataIdentity,
      accountDb.localDataIdentity,
    );
    final second = await container.read(
      agentLearningCoordinatorProvider.future,
    );
    expect(identical(second, first), isFalse);
    expect(container.read(agentRuntimeFacadeProvider), same(facade));
    expect(
      (await facade.send(
        RuntimeSendRequest(
          conversationId: 1,
          isNewConversation: false,
          text: 'Hello',
          model: testModelClaude35,
          identity: LocalDataIdentity.authenticated('other-account'),
        ),
      )).status,
      RuntimeSendStatus.blockedConsent,
    );
    expect(
      (await facade.send(
        const RuntimeSendRequest(
          conversationId: 1,
          isNewConversation: false,
          text: 'Hello',
          model: testModelClaude35,
          identity: LocalDataIdentity.guest(),
        ),
      )).status,
      RuntimeSendStatus.persistenceFailed,
    );
  });

  test('retired graph callbacks refuse the next identity', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    final directory = Directory.systemTemp.createTempSync('runtime_identity_');
    final oldPaths = PathProviderPlatform.instance;
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _Paths(directory.path);
    addTearDown(() {
      AppDirectories.clearCache();
      PathProviderPlatform.instance = oldPaths;
      directory.deleteSync(recursive: true);
    });
    final fixture = createTestOverrides(models: [testModelClaude35]);
    addTearDown(fixture.db.close);
    final container = ProviderContainer(
      overrides: [
        ...fixture.overrides,
        localDataIdentityProvider.overrideWith(_IdentityNotifier.new),
        localDataWorkAdmissionBarrierProvider.overrideWith(
          (ref) => LocalDataWorkAdmissionBarrier(
            ref.watch(localDataIdentityProvider),
          ),
        ),
        aiTransferConsentApplePlatformProvider.overrideWithValue(true),
      ],
    );
    addTearDown(container.dispose);

    final facade = container.read(agentRuntimeFacadeProvider);
    final first = await container.read(agentLearningCoordinatorProvider.future);
    expect(
      (await facade.send(
        const RuntimeSendRequest(
          conversationId: 1,
          isNewConversation: false,
          text: 'Before',
          model: testModelClaude35,
          identity: LocalDataIdentity.guest(),
        ),
      )).status,
      RuntimeSendStatus.blockedConsent,
    );
    (container.read(localDataIdentityProvider.notifier) as _IdentityNotifier)
        .switchTo(LocalDataIdentity.authenticated('other-account'));
    await container.pump();
    expect(first.settings, throwsA(isA<LocalDataWorkAdmissionException>()));
    // Learning treats a null authority as "defer this job", not a failure.
    expect(await first.authority(), isNull);
  });

  test(
    'saved kernel reads the live image catalog and OpenRouter service',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      final directory = Directory.systemTemp.createTempSync('runtime_media_');
      final oldPaths = PathProviderPlatform.instance;
      AppDirectories.clearCache();
      PathProviderPlatform.instance = _Paths(directory.path);
      addTearDown(() {
        AppDirectories.clearCache();
        PathProviderPlatform.instance = oldPaths;
        directory.deleteSync(recursive: true);
      });
      final fixture = createTestOverrides(models: [testModelClaude35]);
      addTearDown(fixture.db.close);
      final service = _OpenRouter(autoFinish: true);
      final available = Completer<OpenRouterService?>();
      final removed = Completer<OpenRouterService?>();
      final cost = _Cost();
      const image = UnifiedModel(
        id: 'test-image',
        name: 'Image',
        provider: ApiProviderType.openRouter,
        supportsImageGeneration: true,
      );
      final container = ProviderContainer(
        overrides: [
          ...fixture.overrides.where(
            (override) => override.origin != allModelsProvider,
          ),
          agentRunRepositoryProvider.overrideWith(
            (ref) => AgentRunRepository(fixture.db),
          ),
          allModelsProvider.overrideWith(
            (ref) => ref.watch(_catalogEpochProvider) == 0
                ? [testModelClaude35]
                : [image],
          ),
          asyncOpenRouterServiceProvider.overrideWith(
            (ref) async => ref.watch(_serviceRemovedProvider)
                ? await removed.future
                : await available.future,
          ),
          generationCostRecorderProvider.overrideWithValue(cost),
        ],
      );
      addTearDown(container.dispose);
      final kernel = container.read(agentCapabilityKernelProvider);
      final run = await container
          .read(agentRunRepositoryProvider)
          .createRun(
            query: 'Test',
            title: 'Media',
            metadata: {
              agentPermissionsMetadataKey: AgentChatSettings.defaults()
                  .toPermissionState()
                  .toJson(),
            },
          );
      final call = AgentCapabilityCall(
        run: run,
        name: 'agent_generate_image',
        arguments: const {'prompt': 'A tree'},
        executionScope: kernel.executionScopeForTier(AgentCapabilityTier.agent),
      );
      expect((await kernel.execute(call)).data['error'], 'no_image_model');
      available.complete(service);
      container.read(_catalogEpochProvider.notifier).state++;
      await container.pump();
      expect(container.read(agentCapabilityKernelProvider), same(kernel));
      final generated = kernel.execute(call);
      await service.called.future;
      await service.streams.single.close();
      expect(
        (await generated).error,
        'The image model did not return embedded image data.',
      );
      expect(cost.models, ['test-image']);
      expect(cost.services.single, same(service));
      // Removing service availability must affect that same saved kernel too.
      container.read(_serviceRemovedProvider.notifier).state = true;
      final loading = container.read(asyncOpenRouterServiceProvider);
      expect(loading.isLoading, isTrue);
      expect(loading.value, same(service));
      final duringRefresh = kernel.execute(call);
      expect(cost.models, ['test-image']);
      removed.complete(null);
      expect((await duringRefresh).data['error'], 'no_image_model');
      await container.read(asyncOpenRouterServiceProvider.future);
      expect(container.read(agentCapabilityKernelProvider), same(kernel));
      expect((await kernel.execute(call)).data['error'], 'no_image_model');
      expect(cost.models, ['test-image']);
    },
  );

  for (final mode in const [(true, false), (false, false), (false, true)]) {
    final (replaceBeforeActive, switchAccount) = mode;
    test(
      'real turn survives replacement, pre-active=$replaceBeforeActive, account=$switchAccount',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        SharedPreferences.setMockInitialValues({});
        final directory = Directory.systemTemp.createTempSync('runtime_turn_');
        final oldPaths = PathProviderPlatform.instance;
        AppDirectories.clearCache();
        PathProviderPlatform.instance = _Paths(directory.path);
        addTearDown(() {
          AppDirectories.clearCache();
          PathProviderPlatform.instance = oldPaths;
          directory.deleteSync(recursive: true);
        });
        final fixture = createTestOverrides(models: [testModelClaude35]);
        addTearDown(fixture.db.close);
        final accountDb = AppDatabase.forTesting(
          NativeDatabase.memory(),
          localDataIdentity: LocalDataIdentity.authenticated('other-account'),
        );
        addTearDown(accountDb.close);
        final service = _OpenRouter();
        final budget = _Budget();
        final container = ProviderContainer(
          overrides: [
            ...fixture.overrides.where(
              (override) => override.origin != databaseProvider,
            ),
            databaseProvider.overrideWith(
              (ref) => ref.watch(localDataIdentityProvider).isGuest
                  ? fixture.db
                  : accountDb,
            ),
            localDataIdentityProvider.overrideWith(_IdentityNotifier.new),
            localDataWorkAdmissionBarrierProvider.overrideWith(
              (ref) => LocalDataWorkAdmissionBarrier(
                ref.watch(localDataIdentityProvider),
              ),
            ),
            agentRunRepositoryProvider.overrideWith(
              (ref) => AgentRunRepository(ref.watch(databaseProvider)),
            ),
            asyncOpenRouterServiceProvider.overrideWith((ref) async => service),
            aiTransferConsentApplePlatformProvider.overrideWithValue(false),
            budgetProvider.overrideWith(() => budget),
            isAppLockedProvider.overrideWithValue(false),
            agentChatSettingsResolverProvider.overrideWithValue(
              _ChatSettings(),
            ),
            agentOrchestratorServiceProvider.overrideWith(
              (ref) => AgentOrchestratorService(
                runRepository: ref.read(agentRunRepositoryProvider),
                ref: ref,
              ),
            ),
          ],
        );
        var disposed = false;
        addTearDown(() {
          if (!disposed) container.dispose();
        });
        when(
          () => container.read(secureStorageProvider).read(any()),
        ).thenAnswer((_) async => null);
        final chat = await container
            .read(conversationRepositoryProvider)
            .createConversation(title: 'Lifecycle');
        final facade = container.read(agentRuntimeFacadeProvider);
        final oldContexts = container.read(runtimeRunContextRegistryProvider);
        final states = <RuntimeTurnState>[];
        final subscription = facade.watchTurn(chat.id).listen(states.add);
        addTearDown(subscription.cancel);
        final first = await container.read(
          agentLearningCoordinatorProvider.future,
        );
        final request = RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: 'Hello',
          model: testModelClaude35,
          identity: const LocalDataIdentity.guest(),
        );
        final send = facade.send(request);
        await budget.entered.future;
        expect(facade.isTurnActive(chat.id), isTrue);
        if (replaceBeforeActive) {
          container.invalidate(runtimeRunContextRegistryProvider);
          await container.pump();
        }
        budget.allow.complete(false);
        final accepted = await send;
        expect(accepted.status, RuntimeSendStatus.started);
        await service.called.future;
        final run = await container
            .read(agentRunRepositoryProvider)
            .getRunBySyncId(accepted.runSyncId!);
        final turn = oldContexts.lookup(run!.id)!;
        if (!replaceBeforeActive) {
          container.invalidate(runtimeRunContextRegistryProvider);
          await container.pump();
        }
        expect(
          await container.read(agentLearningCoordinatorProvider.future),
          isNot(same(first)),
        );
        expect(facade.isTurnActive(chat.id), isTrue);
        expect(
          container.read(runtimeRunContextRegistryProvider).lookup(run.id),
          isNull,
        );
        // The saved dispatcher and the old kernel's deferred skill callback must
        // still see the original context after the kernel Ref has been disposed.
        await DriftSessionStore(fixture.db).append(turn.session.id, [
          SessionMessageDraft(
            role: SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: const [],
            toolCalls: const [
              SessionToolCall(
                id: 'handoff-skills',
                name: 'skills_list',
                argumentsJson: '{}',
              ),
            ],
            turnRunId: run.id,
          ),
        ]);
        final result = await container
            .read(runtimeToolDispatcherProvider)
            .dispatch(
              turn,
              toolCallId: 'handoff-skills',
              toolName: 'skills_list',
              arguments: {},
            );
        expect(result.outcome, SessionToolOutcome.ok, reason: result.content);
        expect(jsonDecode(result.content), isNot(contains('error')));
        // Stop must reach the retired graph, and the same state stream must then
        // follow a new turn on the replacement graph.
        if (switchAccount) {
          final guestGraph = await container.read(
            agentLearningCoordinatorProvider.future,
          );
          states.clear();
          (container.read(localDataIdentityProvider.notifier)
                  as _IdentityNotifier)
              .switchTo(LocalDataIdentity.authenticated('other-account'));
          await container.pump();
          expect(container.read(databaseProvider), same(accountDb));
          expect(
            container.read(agentRunRepositoryProvider).localDataIdentity,
            accountDb.localDataIdentity,
          );
          expect(
            await container.read(agentLearningCoordinatorProvider.future),
            isNot(same(guestGraph)),
          );
          expect(facade.isTurnActive(chat.id), isFalse);
          expect(
            states.where((state) => state.runId == run.id && state.active),
            isEmpty,
          );
          await container
              .read(agentOrchestratorServiceProvider)
              .cancelAllRunsAndWait();
          await _until(() => oldContexts.lookup(run.id) == null);
        } else {
          await facade.stop(chat.id);
          await _until(() => !facade.isTurnActive(chat.id));
        }
        await container.pump();
        expect(oldContexts.lookup(run.id), isNull);
        if (!switchAccount) {
          expect(
            states.any((state) => state.runId == run.id && !state.active),
            isTrue,
          );
        }
        if (!switchAccount) {
          final second = await facade.send(
            RuntimeSendRequest(
              conversationId: chat.id,
              isNewConversation: false,
              text: 'Hello',
              model: testModelClaude35,
              identity: container.read(localDataIdentityProvider),
            ),
          );
          expect(second.status, RuntimeSendStatus.started);
          await _until(() => service.streams.length == 2);
          service.streams.last.add(
            const StreamingChunk(content: 'Done', finishReason: 'stop'),
          );
          await service.streams.last.close();
          await _until(() => !facade.isTurnActive(chat.id));
          await container.pump();
          expect(
            states.any(
              (state) => state.runSyncId == second.runSyncId && state.active,
            ),
            isTrue,
          );
          expect(states.last.active, isFalse);
          expect(states.last.lastStopReason, TurnStopReason.completed);
        }
        for (final stream in service.streams) {
          if (!stream.isClosed) await stream.close();
        }
        final streamDone = Completer<void>();
        subscription.onDone(streamDone.complete);
        container.dispose();
        disposed = true;
        await streamDone.future.timeout(const Duration(seconds: 1));
      },
    );
  }

  test('a running turn stays with its old graph until it finishes', () {
    const guest = LocalDataIdentity.guest();
    final other = LocalDataIdentity.authenticated('other-account');
    final old = _TurnGraph(guest);
    final next = _TurnGraph(guest);
    final switchedAccount = _TurnGraph(other);
    final released = <_TurnGraph>[];
    final selection = RuntimeGraphSelection<_TurnGraph>(
      onRelease: released.add,
      identityOf: (graph) => graph.identity,
      isActive: (graph, id) =>
          graph.active.contains(id) || graph.starting.contains(id),
      hasActiveTurns: (graph) =>
          graph.active.isNotEmpty || graph.starting.isNotEmpty,
    );

    old.starting.add(7);
    selection.replace(old);
    selection.replace(null);
    selection.replace(next);
    expect(selection.activeFor(7, guest), same(old));
    expect(selection.activeFor(7, other), isNull);
    expect(selection.live, contains(old));
    expect(released, isEmpty);

    old.starting.clear();
    old.active.add(7);
    expect(selection.activeFor(7, guest), same(old));
    old.active.clear();
    selection.prune();
    expect(released, [old]);
    expect(selection.activeFor(7, guest), isNull);
    expect(selection.live, isNot(contains(old)));
    selection.replace(switchedAccount);
    switchedAccount.active.add(7);
    expect(selection.activeFor(7, other), same(switchedAccount));
  });
}

/// Saves a v2 read_file permission pause for the chat's live session.
Future<AgentRun> _parkReadFilePause(
  ProviderContainer container,
  int conversationId,
  int? assistantMessageId,
) async {
  final runs = container.read(agentRunRepositoryProvider);
  final sessions = DriftSessionStore(container.read(databaseProvider));
  final session = (await sessions.getChatSession(conversationId))!;
  final run = await runs.createRun(
    query: 'Resume',
    title: 'Permission',
    conversationId: conversationId,
    assistantMessageId: assistantMessageId,
    runType: 'agent_v2',
    metadata: {
      'agentRuntimeVersion': 2,
      agentPermissionsMetadataKey: AgentChatSettings.defaults()
          .toPermissionState()
          .toJson(),
    },
  );
  await runs.updateRun(id: run.id, status: AgentRunStatus.running);
  await sessions.patchSession(
    session.id,
    AgentSessionStatePatch(activeTurnRunId: run.id),
  );
  final rows = await sessions.append(session.id, [
    SessionMessageDraft(
      role: SessionRole.assistant,
      kind: SessionMessageKind.normal,
      content: const [],
      turnRunId: run.id,
      toolCalls: const [
        SessionToolCall(
          id: 'saved-call',
          name: 'read_file',
          argumentsJson: '{"path":"/home/SOUL.md"}',
        ),
      ],
    ),
  ]);
  const args = {'path': '/home/SOUL.md'};
  final digest = AgentPauseRepository.digestArguments(args);
  await runs.pauses.save(
    AgentPauseRecord(
      runId: run.id,
      accountNamespace: 'guest',
      capability: 'v2_read_file',
      arguments: args,
      argumentsDigest: digest,
      payloadDigest: digest,
      permissionCategory: AgentPermissionCategory.workspaceContentRead.jsonName,
      permissionScope: null,
      deadline: DateTime.now().add(const Duration(minutes: 5)),
      stepId: -1,
      toolCallId: 'saved-call#0',
      continuation: {
        'version': 2,
        'sessionUuid': session.sessionUuid,
        'promptFingerprint': session.frozenPrompt!.fingerprint,
        'assistantRowId': rows.single.id,
        'toolCallId': 'saved-call',
        'toolName': 'read_file',
        'invocationIndex': 0,
        'model': {
          'id': testModelClaude35.id,
          'name': testModelClaude35.name,
          'provider': 'openRouter',
          'supportsTools': true,
        },
        'pendingTools': [
          {
            'id': 'saved-call#0',
            'type': 'function',
            'function': {'name': 'v2_read_file', 'arguments': jsonEncode(args)},
          },
        ],
      },
    ),
  );
  return run;
}

Future<void> _until(bool Function() done) async {
  for (var attempt = 0; attempt < 200 && !done(); attempt++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(done(), isTrue, reason: 'Runtime did not settle');
}

(ProviderContainer, _OpenRouter) _liveRig({
  List<Override> extra = const [],
  bool realQuota = false,
}) {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});
  final directory = Directory.systemTemp.createTempSync('runtime_resume_');
  final oldPaths = PathProviderPlatform.instance;
  AppDirectories.clearCache();
  PathProviderPlatform.instance = _Paths(directory.path);
  addTearDown(() {
    AppDirectories.clearCache();
    PathProviderPlatform.instance = oldPaths;
    directory.deleteSync(recursive: true);
  });
  final fixture = createTestOverrides(models: [testModelClaude35]);
  addTearDown(fixture.db.close);
  final service = _OpenRouter();
  final budget = _Budget()..allow.complete(false);
  final base = <Override>[
    ...fixture.overrides.where(
      (override) => !realQuota || override.origin != freeTierStatusProvider,
    ),
    agentRunRepositoryProvider.overrideWith(
      (ref) => AgentRunRepository(fixture.db),
    ),
    asyncOpenRouterServiceProvider.overrideWith((ref) async => service),
    aiTransferConsentApplePlatformProvider.overrideWithValue(false),
    budgetProvider.overrideWith(() => budget),
    isAppLockedProvider.overrideWithValue(false),
    agentChatSettingsResolverProvider.overrideWithValue(_ChatSettings()),
    agentOrchestratorServiceProvider.overrideWith(
      (ref) => AgentOrchestratorService(
        runRepository: ref.read(agentRunRepositoryProvider),
        ref: ref,
      ),
    ),
  ];
  final container = ProviderContainer(
    overrides: [
      ...base.where(
        (override) => !extra.any((e) => e.origin == override.origin),
      ),
      ...extra,
    ],
  );
  addTearDown(container.dispose);
  when(
    () => container.read(secureStorageProvider).read(any()),
  ).thenAnswer((_) async => null);
  return (container, service);
}
