// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart' show Fake, any, when;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/providers/agent_chat_settings_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/generation_cost_recorder.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_provider.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../../../helpers/test_models.dart';
import '../../../../../helpers/test_provider_overrides.dart';

class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
}

/// Streams scripted model replies; `/generation` never indexes the bill.
class _OpenRouter extends Fake implements OpenRouterService {
  final streams = <StreamController<StreamingChunk>>[];
  final called = Completer<void>();
  var lookups = 0;

  @override
  bool get isFreeTier => false;
  @override
  get consentAdmission => null;

  @override
  Future<GenerationInfo?> getGenerationInfo(String generationId) async {
    lookups++;
    return null;
  }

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
    cancelToken?.whenCancel.then((_) => controller.close());
    if (!called.isCompleted) called.complete();
    return controller.stream;
  }
}

class _ChatSettings extends Fake implements AgentChatSettingsResolver {
  @override
  Future<AgentChatSettings> resolve(String? overrideJson) async =>
      AgentChatSettings.defaults();
}

/// Admits every paid call and records how each generation settled.
class _Budget extends BudgetNotifier {
  final reconciled = <(String, double, bool)>[];
  var admissions = 0;

  @override
  BudgetSettings build() => BudgetSettings.defaults;

  @override
  Future<bool> shouldBlockSending() async => false;

  @override
  Future<GenerationAdmissionReservation?> reserveGenerationAdmission({
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
  }) async => GenerationAdmissionReservation(
    identity: identity,
    reservationId: 'admission-${admissions++}',
    release: () {},
    dispatch: () async {},
  );

  @override
  void promoteGenerationAdmission({
    required GenerationAdmissionReservation admission,
    required String generationId,
    required double? amount,
    required ApiProviderType provider,
    required String modelId,
  }) {
    admission.transfer();
  }

  @override
  void reconcileGenerationCost({
    required LocalDataIdentity identity,
    required String generationId,
    required double exactCost,
    required bool isNewCostEvent,
    required ApiProviderType provider,
  }) {
    reconciled.add((generationId, exactCost, isNewCostEvent));
  }
}

Future<void> _until(
  FutureOr<bool> Function() done, {
  required String reason,
}) async {
  for (var attempt = 0; attempt < 400; attempt++) {
    if (await done()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail(reason);
}

void main() {
  test('a turn the user left mid-run still records its usage and cost on '
      'the answer', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    final directory = Directory.systemTemp.createTempSync('runtime_cost_');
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
    final budget = _Budget();
    final replacements = <Override>[
      syncQueueManagerProvider.overrideWithValue(SyncQueueManager(fixture.db)),
      agentRunRepositoryProvider.overrideWith(
        (ref) => AgentRunRepository(fixture.db),
      ),
      asyncOpenRouterServiceProvider.overrideWith((ref) async => service),
      aiTransferConsentApplePlatformProvider.overrideWithValue(false),
      budgetProvider.overrideWith(() => budget),
      isAppLockedProvider.overrideWithValue(false),
      agentChatSettingsResolverProvider.overrideWithValue(_ChatSettings()),
      // The production cost graph, with the lookup backoff off the clock.
      agentOrchestratorServiceProvider.overrideWith(
        (ref) =>
            buildAgentOrchestratorService(ref, costPollDelay: (_) async {}),
      ),
    ];
    final container = ProviderContainer(
      overrides: [
        ...fixture.overrides.where(
          (override) => !replacements.any((r) => r.origin == override.origin),
        ),
        ...replacements,
      ],
    );
    addTearDown(container.dispose);
    when(
      () => container.read(secureStorageProvider).read(any()),
    ).thenAnswer((_) async => null);

    final chat = await container
        .read(conversationRepositoryProvider)
        .createConversation(title: 'Ferry');
    final facade = container.read(agentRuntimeFacadeProvider);
    // The open chat screen follows the turn.
    final watching = facade.watchTurn(chat.id).listen((_) {});
    final sent = await facade.send(
      RuntimeSendRequest(
        conversationId: chat.id,
        isNewConversation: false,
        text: 'When does the ferry run?',
        model: testModelClaude35,
        identity: const LocalDataIdentity.guest(),
      ),
    );
    expect(sent.status, RuntimeSendStatus.started);
    await service.called.future;

    // The user leaves the chat while the model is still answering.
    await watching.cancel();
    final reply = service.streams.single;
    reply
      ..add(const StreamingChunk(content: 'Ferries run hourly.'))
      ..add(
        const StreamingChunk(
          generationId: 'gen-ferry',
          finishReason: 'stop',
          usage: TokenUsage(
            promptTokens: 47735,
            completionTokens: 1520,
            totalTokens: 49255,
            cachedTokens: 46735,
            cost: 0.0668,
          ),
        ),
      );
    await reply.close();

    final db = fixture.db;
    Future<Message> answer() => (db.select(
      db.messages,
    )..where((row) => row.id.equals(sent.assistantMessageId!))).getSingle();
    await _until(
      () async => (await answer()).status == MessageStatus.sent,
      reason: 'The turn never completed',
    );
    await _until(
      () async => (await answer()).cost != null,
      reason: 'The answer never received its cost',
    );

    final message = await answer();
    expect(message.content, 'Ferries run hourly.');
    expect(message.cost, closeTo(0.0668, 1e-9));
    expect(message.promptTokens, 47735);
    expect(message.completionTokens, 1520);
    final events = await db.select(db.costEvents).get();
    expect(events, hasLength(1));
    expect(events.single.generationId, 'gen-ferry');
    expect(events.single.cost, closeTo(0.0668, 1e-9));
    expect(budget.reconciled, [('gen-ferry', 0.0668, true)]);
    // B14 settles a usable streamed bill without another provider request.
    expect(service.lookups, 0);
  });
}
