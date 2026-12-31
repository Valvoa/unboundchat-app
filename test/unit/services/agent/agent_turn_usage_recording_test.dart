// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:unboundchat/core/database/database_provider.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/hash_utils.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_run_usage.dart';
import 'package:unboundchat/features/chat/domain/agent_message_metadata.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/features/settings/data/repositories/cost_event_repository.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_models.dart';
import '../../../helpers/test_provider_overrides.dart';

/// Answers `/generation` like OpenRouter does while a generation is indexed:
/// [answer] receives the generation and the 1-based attempt number.
class _Lookup extends Fake implements OpenRouterService {
  _Lookup(this.answer, {this.isFreeTier = false});

  final FutureOr<GenerationInfo?> Function(String generationId, int attempt)
  answer;
  final calls = <String, int>{};

  @override
  final bool isFreeTier;

  @override
  Future<GenerationInfo?> getGenerationInfo(String generationId) async {
    final attempt = calls[generationId] = (calls[generationId] ?? 0) + 1;
    return answer(generationId, attempt);
  }
}

class _Budget extends BudgetNotifier {
  final reserved = <String, double?>{};
  final reconciled = <(String, double, bool)>[];
  final reconciledProviders = <ApiProviderType>[];
  final admitted = <String>[];

  @override
  Future<GenerationAdmissionReservation?> reserveGenerationAdmission({
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
  }) async {
    final id = 'admission-${admitted.length}';
    admitted.add(id);
    return GenerationAdmissionReservation(
      identity: identity,
      reservationId: id,
      release: () {},
      dispatch: () async {},
    );
  }

  @override
  BudgetSettings build() => BudgetSettings.defaults;

  @override
  void reserveGenerationCost({
    required LocalDataIdentity identity,
    required String generationId,
    required double? amount,
    required ApiProviderType provider,
    required String modelId,
  }) {
    reserved[generationId] = amount;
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
    reconciledProviders.add(provider);
  }
}

/// One step of an agent turn as the model call runner reports it.
typedef _Step = ({String generationId, TokenUsage usage});

TokenUsage _usage(int prompt, int completion, double cost) => TokenUsage(
  promptTokens: prompt,
  completionTokens: completion,
  totalTokens: prompt + completion,
  cachedTokens: prompt - 1000,
  cost: cost,
);

// The ferry turn: six Opus steps, every one billed.
final _ferrySteps = <_Step>[
  (generationId: 'gen-1', usage: _usage(45199, 180, 0.0312)),
  (generationId: 'gen-2', usage: _usage(45757, 210, 0.0281)),
  (generationId: 'gen-3', usage: _usage(46391, 195, 0.0296)),
  (generationId: 'gen-4', usage: _usage(75896, 240, 0.0735)),
  (generationId: 'gen-5', usage: _usage(76480, 160, 0.0412)),
  (generationId: 'gen-6', usage: _usage(47735, 1520, 0.0668)),
];

/// The indexed-but-unbilled answer `/generation` gives before settling.
GenerationInfo _provisionalZero(String id) => GenerationInfo.fromJson({
  'id': id,
  'model': testModelClaude35.id,
  'total_cost': 0,
  'tokens_prompt': 0,
  'tokens_completion': 0,
});

class _Rig {
  _Rig(this.container, this.db, this.budget, this.lookup);

  final ProviderContainer container;
  final AppDatabase db;
  final _Budget budget;
  final _Lookup lookup;
  late final AgentRunRepository runs = container.read(
    agentRunRepositoryProvider,
  );
  late final AgentOrchestratorService orchestrator = container.read(
    agentOrchestratorServiceProvider,
  );
  late int runId;
  late int messageId;
  late AgentRunCancellationToken token;

  /// Starts a v2 run that streams into one assistant message, as the facade
  /// does before the first model call.
  Future<void> startTurn() async {
    final conversation = await insertTestConversation(db, title: 'Ferry');
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: '',
      role: MessageRole.assistant,
      status: MessageStatus.streaming,
      requestMetadata: '{"agentRuntimeVersion":2}',
    );
    messageId = message.id;
    final run = await runs.createRun(
      query: 'Ferry schedule',
      title: 'Ferry schedule',
      runType: 'agent_v2',
      conversationId: conversation.id,
      assistantMessageId: message.id,
    );
    runId = run.id;
    token = AgentRunCancellationToken(
      runId: run.id,
      syncId: run.syncId!,
      initialMaxToolIterations: 10,
      localDataIdentity: const LocalDataIdentity.guest(),
    );
    addTearDown(token.dispose);
  }

  Future<void> recordStep(_Step step) => orchestrator.runtimeV2RecordUsage(
    runId: runId,
    model: testModelClaude35,
    generationId: step.generationId,
    usage: step.usage,
    token: token,
  );

  /// Records one model call to [model] the way the model call runner does.
  Future<void> recordCall(
    UnifiedModel model, {
    String? generationId,
    TokenUsage? usage,
    GenerationAdmissionReservation? admission,
  }) => orchestrator.runtimeV2RecordUsage(
    runId: runId,
    model: model,
    generationId: generationId,
    usage: usage,
    admission: admission,
    token: token,
  );

  Future<Map<String, dynamic>> runMetadata() async =>
      runs.decodeMetadata((await runs.getRun(runId)).metadata);

  /// Waits until the run's detached settlements made [attempts] attempts.
  Future<List<AgentPendingCostSettlement>> pendingAfter(int attempts) async {
    var pending = <AgentPendingCostSettlement>[];
    for (var i = 0; i < 400; i++) {
      pending = AgentPendingCostSettlement.fromMetadata(await runMetadata());
      if (pending.isNotEmpty &&
          pending.every((item) => item.attemptCount >= attempts)) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    return pending;
  }

  Future<AgentRunUsage> runUsage() async => AgentRunUsage.fromMetadata(
    runs.decodeMetadata((await runs.getRun(runId)).metadata),
  );

  /// Waits for every detached settlement of the run to finish.
  Future<void> settled() async {
    for (var i = 0; i < 400; i++) {
      final usage = await runUsage();
      if (usage.generationCount > 0 && !usage.isCostPending) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final usage = await runUsage();
    fail(
      'Cost never settled: ${usage.pendingCostCount} of '
      '${usage.generationCount} generations still pending',
    );
  }

  Future<Message> message() => (db.select(
    db.messages,
  )..where((row) => row.id.equals(messageId))).getSingle();

  Future<List<CostEvent>> costEvents() => db.select(db.costEvents).get();
}

_Rig _rig(
  _Lookup lookup, {
  List<UnifiedModel>? models,
  Future<void> Function(Duration)? costPollDelay,
  AppDatabase? database,
}) {
  final fixture = createTestOverrides(models: models ?? [testModelClaude35]);
  addTearDown(fixture.db.close);
  final db = database ?? fixture.db;
  final budget = _Budget();
  final replacements = <Override>[
    databaseProvider.overrideWithValue(db),
    syncQueueManagerProvider.overrideWithValue(SyncQueueManager(db)),
    agentRunRepositoryProvider.overrideWith((ref) => AgentRunRepository(db)),
    asyncOpenRouterServiceProvider.overrideWith((ref) async => lookup),
    budgetProvider.overrideWith(() => budget),
    // The production cost graph, with the lookup backoff taken off the clock.
    agentOrchestratorServiceProvider.overrideWith(
      (ref) => buildAgentOrchestratorService(
        ref,
        costPollDelay: costPollDelay ?? (_) async {},
      ),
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
  return _Rig(container, db, budget, lookup);
}

double _sum(Iterable<double> values) => values.fold(0, (a, b) => a + b);

class _HistoryReads extends QueryInterceptor {
  bool enabled = false;
  final ledgerRows = <int>[];
  final runRows = <int>[];
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await super.runSelect(executor, statement, args);
    if (enabled) {
      if (statement.contains('cost_events')) ledgerRows.add(rows.length);
      if (statement.contains('agent_runs')) runRows.add(rows.length);
    }
    return rows;
  }
}

void main() {
  test(
    'free tier records only the streamed bill without metadata retries',
    () async {
      final waits = <Duration>[];
      final rig = _rig(
        _Lookup((_, _) => null, isFreeTier: true),
        costPollDelay: (delay) async => waits.add(delay),
      );
      await rig.startTurn();
      await rig.recordStep(_ferrySteps.first);
      await rig.settled();
      await rig.recordCall(
        testModelClaude35,
        generationId: 'missing',
        usage: _usage(12, 3, 0),
      );
      final pending = await rig.pendingAfter(1);
      expect(pending.single.generationId, 'missing');
      expect(pending.single.attemptCount, 1);
      expect(waits, isEmpty);
      expect(rig.lookup.calls, isEmpty);
      final events = await rig.costEvents();
      expect(events.single.cost, _ferrySteps.first.usage.cost);
      expect(events.single.generationId, _ferrySteps.first.generationId);
      expect(rig.budget.reconciled, hasLength(1));
    },
  );

  for (final historySize in [100, 1000]) {
    test('committed recovery materializes only pending obligations '
        'with $historySize historical rows', () async {
      final reads = _HistoryReads();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(reads),
      );
      addTearDown(db.close);
      final rig = _rig(
        _Lookup((id, attempt) => _provisionalZero(id)),
        database: db,
      );
      await db.batch((batch) {
        batch.insertAll(
          db.costEvents,
          List.generate(
            historySize,
            (i) => CostEventsCompanion.insert(
              apiKeyHash: 'key',
              modelId: 'old',
              cost: 1,
              generationId: Value('old-$i'),
            ),
          ),
        );
        batch.insertAll(
          db.agentRuns,
          List.generate(
            historySize,
            (i) => AgentRunsCompanion.insert(
              title: 'Old',
              query: 'Old',
              status: AgentRunStatus.completed,
              metadata: const Value('{}'),
            ),
          ),
        );
      });
      await rig.startTurn();
      // Start production observation after seeding history.
      rig.orchestrator;
      await rig.recordCall(
        testModelClaude35,
        generationId: 'pending',
        usage: _usage(1200, 20, 0),
      );
      await rig.pendingAfter(1);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      reads.enabled = true;
      await rig.container
          .read(costEventRepositoryProvider)
          .insertSyncedEvent(
            syncId: 'synced-pending',
            apiKeyHash: 'key',
            modelId: testModelClaude35.id,
            cost: 0.25,
            generationId: 'pending',
            createdAt: DateTime.now(),
          );
      await rig.settled();
      // An unrelated bill still wakes observers but must transfer no history.
      await rig.container
          .read(costEventRepositoryProvider)
          .recordCostEvent(
            apiKeyHash: 'key',
            modelId: 'unrelated',
            cost: 1,
            generationId: 'unrelated',
          );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      reads.enabled = false;
      expect(reads.ledgerRows, everyElement(lessThanOrEqualTo(1)));
      expect(reads.runRows, everyElement(lessThanOrEqualTo(1)));
      expect((await rig.runUsage()).totalCost, 0.25);
      expect((await rig.message()).cost, 0.25);
      expect(rig.budget.reconciled, isEmpty);
    });
  }

  test(
    'free agent step admits the next call while its lookup is pending',
    () async {
      const free = UnifiedModel(
        id: 'catalog/free-agent',
        name: 'Free agent',
        provider: ApiProviderType.openRouter,
        promptPricing: 0,
        completionPricing: 0,
      );
      final release = Completer<void>();
      final entered = Completer<void>();
      final rig = _rig(
        _Lookup(
          (id, attempt) => GenerationInfo(id: id, model: free.id, totalCost: 0),
        ),
        models: [free],
        costPollDelay: (_) async {
          if (!entered.isCompleted) entered.complete();
          await release.future;
        },
      );
      await rig.startTurn();
      await rig.recordCall(
        free,
        generationId: 'gen-free',
        usage: _usage(1200, 20, 0),
      );
      await entered.future;
      try {
        // Step two must dispatch before step one's provider bill arrives.
        final admission = await rig.orchestrator
            .runtimeV2AdmitPaidCall(model: free, token: rig.token)
            .timeout(const Duration(milliseconds: 300));
        expect(admission, isNotNull);
        expect(rig.budget.reserved['gen-free'], 0.0);
        expect(await rig.costEvents(), isEmpty);
      } finally {
        release.complete();
        await rig.settled();
      }
      expect(rig.lookup.calls['gen-free'], 1);
      expect(await rig.costEvents(), hasLength(1));
      expect(rig.budget.reconciled, [('gen-free', 0.0, true)]);
    },
  );

  test(
    'budget recovery clears agent cost pending without an app restart',
    () async {
      const unpriced = UnifiedModel(
        id: 'unlisted/agent',
        name: 'Unpriced agent',
        provider: ApiProviderType.openRouter,
      );
      final rig = _rig(
        _Lookup((id, attempt) => _provisionalZero(id)),
        models: [unpriced],
      );
      await rig.startTurn();
      await rig.recordCall(
        unpriced,
        generationId: 'gen-recovered',
        usage: _usage(1200, 20, 0),
      );
      await rig.pendingAfter(1);
      expect((await rig.runUsage()).isCostPending, isTrue);
      final lookupCount = rig.lookup.calls['gen-recovered'];

      // Budget recovery commits the authoritative row after the live poll ends.
      await rig.container
          .read(costEventRepositoryProvider)
          .recordCostEvent(
            apiKeyHash: 'recovery',
            modelId: unpriced.id,
            generationId: 'gen-recovered',
            cost: 0,
            promptTokens: 1200,
            completionTokens: 20,
          );
      await rig.settled();
      expect(rig.lookup.calls['gen-recovered'], lookupCount);
      expect(await rig.costEvents(), hasLength(1));
      expect((await rig.runUsage()).totalCost, 0);
      expect((await rig.message()).cost, 0);
      expect(rig.budget.reconciled, isEmpty);

      final admission = await rig.orchestrator.runtimeV2AdmitPaidCall(
        model: unpriced,
        token: rig.token,
      );
      expect(admission, isNotNull);
      await rig.orchestrator.reconcilePendingCosts();
      expect(await rig.costEvents(), hasLength(1));
      expect((await rig.message()).promptTokens, 1200);
      expect((await rig.runUsage()).generationCount, 1);
    },
  );

  test('a multi-step turn records the summed usage and cost of every step '
      'on its answer', () async {
    // Each step: not indexed three times, then an unbilled provisional zero.
    final rig = _rig(
      _Lookup((id, attempt) => attempt <= 3 ? null : _provisionalZero(id)),
    );
    await rig.startTurn();

    for (final step in _ferrySteps) {
      await rig.recordStep(step);
    }
    await rig.settled();

    final expectedCost = _sum(_ferrySteps.map((s) => s.usage.cost!));
    final expectedPrompt = _ferrySteps.fold<int>(
      0,
      (total, s) => total + s.usage.promptTokens,
    );
    final expectedCompletion = _ferrySteps.fold<int>(
      0,
      (total, s) => total + s.usage.completionTokens,
    );
    final message = await rig.message();
    expect(message.promptTokens, expectedPrompt);
    expect(message.completionTokens, expectedCompletion);
    expect(message.tokenCount, expectedPrompt + expectedCompletion);
    expect(message.cost, closeTo(expectedCost, 1e-9));
    expect(
      AgentMessageCostReceipt.fromMetadata(
        message.requestMetadata,
      )!.displayedCost,
      closeTo(expectedCost, 1e-9),
    );

    final usage = await rig.runUsage();
    expect(usage.generationCount, _ferrySteps.length);
    expect(usage.totalCost, closeTo(expectedCost, 1e-9));
    expect(usage.promptTokens, expectedPrompt);

    // One ledger row and one budget settlement per generation: no double
    // counting of any step.
    final events = await rig.costEvents();
    expect(
      events.map((e) => e.generationId),
      unorderedEquals(_ferrySteps.map((s) => s.generationId)),
    );
    expect(_sum(events.map((e) => e.cost)), closeTo(expectedCost, 1e-9));
    expect(rig.budget.reconciled, hasLength(_ferrySteps.length));
    for (final step in _ferrySteps) {
      expect(rig.budget.reconciled.where((r) => r.$1 == step.generationId), [
        (step.generationId, step.usage.cost!, true),
      ]);
    }
  });

  test('positive streamed usage settles each step without a lookup', () async {
    final rig = _rig(_Lookup((id, attempt) => null));
    await rig.startTurn();
    final steps = _ferrySteps.take(2).toList();

    for (final step in steps) {
      await rig.recordStep(step);
    }
    await rig.settled();

    expect(rig.lookup.calls, isEmpty);
    final message = await rig.message();
    expect(message.cost, closeTo(_sum(steps.map((s) => s.usage.cost!)), 1e-9));
    expect(message.promptTokens, 45199 + 45757);
    final events = await rig.costEvents();
    expect(events.map((e) => e.cost), unorderedEquals([0.0312, 0.0281]));
    expect(events.map((e) => e.promptTokens), unorderedEquals([45199, 45757]));
    expect(events.map((e) => e.modelId).toSet(), {testModelClaude35.id});
  });

  test(
    '404 then 200 without a streamed bill records the looked-up bill',
    () async {
      final rig = _rig(
        _Lookup(
          (id, attempt) => attempt <= 2
              ? null
              : GenerationInfo.fromJson({
                  'id': id,
                  'model': testModelClaude35.id,
                  'total_cost': 0.0334,
                  'tokens_prompt': 45200,
                  'tokens_completion': 181,
                }),
        ),
      );
      await rig.startTurn();

      // A positive streamed bill settles immediately, so only missing billing
      // reaches the retry path. Keep streamed tokens to check lookup precedence.
      await rig.recordCall(
        testModelClaude35,
        generationId: 'gen-1',
        usage: const TokenUsage(
          promptTokens: 45199,
          completionTokens: 180,
          totalTokens: 45379,
        ),
      );
      await rig.settled();

      expect(rig.lookup.calls['gen-1'], 3);
      final message = await rig.message();
      expect(message.cost, closeTo(0.0334, 1e-9));
      expect(message.promptTokens, 45200);
      expect(message.completionTokens, 181);
      expect(rig.budget.reconciled, [('gen-1', 0.0334, true)]);
    },
  );

  test('a settlement that finishes after the answer completed still lands '
      'on it', () async {
    final rig = _rig(_Lookup((id, attempt) => null));
    await rig.startTurn();

    await rig.recordStep(_ferrySteps.first);
    // The turn ends (and the chat may be gone) before billing settles.
    await rig.container
        .read(messageRepositoryProvider)
        .completeStreamingMessage(rig.messageId, 'Ferries run hourly.');
    await rig.settled();

    final message = await rig.message();
    expect(message.status, MessageStatus.sent);
    expect(message.cost, closeTo(0.0312, 1e-9));
    expect(message.promptTokens, 45199);
  });

  group('direct providers never ask OpenRouter for their bill', () {
    // OpenRouter's catalog twin prices OpenAI-direct usage.
    const openAiDirect = UnifiedModel(
      id: 'gpt-4.1-mini',
      name: 'GPT-4.1 mini (Direct)',
      provider: ApiProviderType.openAi,
    );
    const openAiTwin = UnifiedModel(
      id: 'openai/gpt-4.1-mini',
      name: 'GPT-4.1 mini',
      provider: ApiProviderType.openRouter,
      promptPricing: 0.0000004,
      completionPricing: 0.0000016,
    );
    // Priced from the bundled Google table: no catalog twin is loaded.
    const geminiDirect = UnifiedModel(
      id: 'gemini-2.5-flash',
      name: 'Gemini 2.5 Flash',
      provider: ApiProviderType.google,
    );
    const selfHosted = UnifiedModel(
      id: 'local/qwen3',
      name: 'Qwen3 (local)',
      provider: ApiProviderType.selfHosted,
    );
    const chatGpt = UnifiedModel(
      id: 'gpt-5.5',
      name: 'GPT-5.5 (ChatGPT)',
      provider: ApiProviderType.chatGpt,
    );
    const usage = TokenUsage(
      promptTokens: 1000,
      completionTokens: 200,
      totalTokens: 1200,
    );
    // Any lookup is a failure: the ID is not an OpenRouter generation.
    _Lookup noLookup() => _Lookup((id, attempt) => null);

    test('OpenAI direct settles from its usage at the catalog price, in the '
        "provider's own ledger bucket", () async {
      final rig = _rig(noLookup(), models: [openAiDirect, openAiTwin]);
      await rig.startTurn();

      await rig.recordCall(
        openAiDirect,
        generationId: 'chatcmpl-1',
        usage: usage,
      );
      await rig.settled();

      const cost = 1000 * 0.0000004 + 200 * 0.0000016;
      expect(rig.lookup.calls, isEmpty);
      final event = (await rig.costEvents()).single;
      expect(event.generationId, 'chatcmpl-1');
      expect(event.modelId, openAiDirect.id);
      expect(event.cost, closeTo(cost, 1e-12));
      expect(event.promptTokens, 1000);
      expect(event.completionTokens, 200);
      expect(
        event.apiKeyHash,
        hashApiKeyForCostBucket(bucket: 'direct_openAi', apiKey: 'test-key'),
      );
      final message = await rig.message();
      expect(message.cost, closeTo(cost, 1e-12));
      expect(message.promptTokens, 1000);
      expect((await rig.runUsage()).totalCost, closeTo(cost, 1e-12));
      expect(rig.budget.reserved['chatcmpl-1'], closeTo(cost, 1e-12));
      expect(rig.budget.reconciled, hasLength(1));
      expect(rig.budget.reconciled.single.$1, 'chatcmpl-1');
      expect(rig.budget.reconciled.single.$3, isTrue);
      expect(rig.budget.reconciledProviders, [ApiProviderType.openAi]);
    });

    test('Gemini direct, which sends no response ID, still records one cost '
        'row from its usage', () async {
      final rig = _rig(noLookup(), models: [geminiDirect]);
      await rig.startTurn();

      final textUsage = TokenUsage(
        promptTokens: usage.promptTokens,
        completionTokens: usage.completionTokens,
        totalTokens: usage.totalTokens,
        requestStartedAt: DateTime.utc(2026, 10, 1),
        audioPromptTokens: 0,
        audioCachedTokens: 0,
      );
      await rig.recordCall(geminiDirect, usage: textUsage);
      await rig.settled();

      // 1000 * $0.30/1M + 200 * $2.50/1M.
      const cost = 0.0008;
      expect(rig.lookup.calls, isEmpty);
      final event = (await rig.costEvents()).single;
      expect(event.generationId, startsWith('agent-direct:google:'));
      expect(event.modelId, geminiDirect.id);
      expect(event.cost, closeTo(cost, 1e-12));
      expect(
        event.apiKeyHash,
        hashApiKeyForCostBucket(bucket: 'direct_google', apiKey: 'test-key'),
      );
      expect((await rig.message()).cost, closeTo(cost, 1e-12));
      final usageTotals = await rig.runUsage();
      expect(usageTotals.generationCount, 1);
      expect(usageTotals.totalCost, closeTo(cost, 1e-12));
      expect(rig.budget.reserved.keys.single, event.generationId);
      final reconciled = rig.budget.reconciled.single;
      expect(reconciled.$1, event.generationId);
      expect(reconciled.$2, closeTo(cost, 1e-12));
      expect(reconciled.$3, isTrue);
      expect(rig.budget.reconciledProviders, [ApiProviderType.google]);
    });

    for (final missingEvidence in ['dispatch date', 'audio modality']) {
      test('Gemini direct with unknown $missingEvidence retains its cost '
          'liability without inventing a bill', () async {
        final rig = _rig(noLookup(), models: [geminiDirect]);
        await rig.startTurn();
        final incomplete = TokenUsage(
          promptTokens: usage.promptTokens,
          completionTokens: usage.completionTokens,
          totalTokens: usage.totalTokens,
          requestStartedAt: missingEvidence == 'dispatch date'
              ? null
              : DateTime.utc(2026, 10, 1),
          audioPromptTokens: missingEvidence == 'audio modality' ? null : 0,
          audioCachedTokens: 0,
        );

        await rig.recordCall(geminiDirect, usage: incomplete);
        final pending = await rig.pendingAfter(1);

        expect(pending, hasLength(1));
        expect(pending.single.generationId, startsWith('agent-direct:google:'));
        expect(rig.lookup.calls, isEmpty);
        expect(await rig.costEvents(), isEmpty);
        expect(rig.budget.reserved, {pending.single.generationId: null});
        expect(rig.budget.reconciled, isEmpty);
        expect((await rig.runUsage()).isCostPending, isTrue);
        expect((await rig.message()).cost, isNull);
      });
    }

    test('an unpriced direct generation stays unknown instead of polling or '
        'settling as zero', () async {
      const unpriced = UnifiedModel(
        id: 'gpt-unlisted',
        name: 'Unlisted (Direct)',
        provider: ApiProviderType.openAi,
      );
      final rig = _rig(noLookup(), models: [unpriced]);
      await rig.startTurn();

      await rig.recordCall(unpriced, generationId: 'chatcmpl-2', usage: usage);
      final pending = await rig.pendingAfter(1);

      expect(rig.lookup.calls, isEmpty);
      expect(await rig.costEvents(), isEmpty);
      expect(pending.single.generationId, 'chatcmpl-2');
      expect(rig.budget.reserved, {'chatcmpl-2': null});
      expect(rig.budget.reconciled, isEmpty);
    });

    test('a restarted direct settlement is priced from its saved usage, not '
        'looked up', () async {
      final rig = _rig(noLookup(), models: [openAiDirect, openAiTwin]);
      await rig.startTurn();
      // What recordTurnUsage saves for a turn the app died before settling.
      await rig.runs.updateMetadata(
        id: rig.runId,
        update: (metadata) => metadata
          ..[agentRunUsageMetadataKey] = const AgentRunUsage()
              .addTurn(usage: usage, generationId: 'chatcmpl-3')
              .toJson()
          ..[agentPendingCostSettlementsMetadataKey] = [
            {
              'generationId': 'chatcmpl-3',
              'modelId': openAiDirect.id,
              'createdAt': DateTime.now().toUtc().toIso8601String(),
              'attemptCount': 0,
              'provider': 'openAi',
              'usage': {
                'promptTokens': 1000,
                'completionTokens': 200,
                'totalTokens': 1200,
              },
            },
          ],
      );

      await rig.orchestrator.reconcilePendingCosts();
      await rig.settled();

      expect(rig.lookup.calls, isEmpty);
      final event = (await rig.costEvents()).single;
      expect(event.generationId, 'chatcmpl-3');
      expect(event.cost, closeTo(0.00072, 1e-12));
      expect(rig.budget.reconciledProviders, [ApiProviderType.openAi]);
    });

    test(
      'a restarted Gemini settlement retains dated text and cache evidence',
      () async {
        final rig = _rig(noLookup(), models: [geminiDirect]);
        await rig.startTurn();
        final savedUsage = TokenUsage(
          promptTokens: 1000,
          completionTokens: 200,
          totalTokens: 1200,
          cachedTokens: 100,
          requestStartedAt: DateTime.utc(2026, 10, 1),
          audioPromptTokens: 0,
          audioCachedTokens: 0,
        );
        await rig.runs.updateMetadata(
          id: rig.runId,
          update: (metadata) => metadata
            ..[agentRunUsageMetadataKey] = const AgentRunUsage()
                .addTurn(usage: savedUsage, generationId: 'saved-google')
                .toJson()
            ..[agentPendingCostSettlementsMetadataKey] = [
              AgentPendingCostSettlement(
                generationId: 'saved-google',
                modelId: geminiDirect.id,
                createdAt: DateTime.now().toUtc().subtract(
                  const Duration(hours: 1),
                ),
                provider: geminiDirect.provider.name,
                usage: savedUsage,
              ).toJson(),
            ],
        );

        await rig.orchestrator.reconcilePendingCosts();
        await rig.settled();

        const cost = 900 * 0.0000003 + 100 * 0.00000003 + 200 * 0.0000025;
        expect(rig.lookup.calls, isEmpty);
        final event = (await rig.costEvents()).single;
        expect(event.generationId, 'saved-google');
        expect(event.cost, closeTo(cost, 1e-12));
        expect((await rig.message()).cost, closeTo(cost, 1e-12));
        expect((await rig.runUsage()).generationCount, 1);
        expect(rig.budget.reconciledProviders, [ApiProviderType.google]);
      },
    );

    test('a restarted unqualified direct settlement cannot become a price '
        'estimate', () async {
      final rig = _rig(noLookup(), models: [openAiDirect, openAiTwin]);
      await rig.startTurn();
      const savedUsage = TokenUsage(
        promptTokens: 1000,
        completionTokens: 200,
        totalTokens: 1200,
        costEstimateQualified: false,
      );
      await rig.runs.updateMetadata(
        id: rig.runId,
        update: (metadata) => metadata
          ..[agentRunUsageMetadataKey] = const AgentRunUsage()
              .addTurn(usage: savedUsage, generationId: 'saved-unqualified')
              .toJson()
          ..[agentPendingCostSettlementsMetadataKey] = [
            AgentPendingCostSettlement(
              generationId: 'saved-unqualified',
              modelId: openAiDirect.id,
              createdAt: DateTime.now().toUtc().subtract(
                const Duration(hours: 1),
              ),
              provider: openAiDirect.provider.name,
              usage: savedUsage,
            ).toJson(),
          ],
      );

      await rig.orchestrator.reconcilePendingCosts();

      expect(rig.lookup.calls, isEmpty);
      expect(await rig.costEvents(), isEmpty);
      expect(rig.budget.reserved, {'saved-unqualified': null});
      expect(rig.budget.reconciled, isEmpty);
      expect((await rig.runUsage()).isCostPending, isTrue);
      expect((await rig.message()).cost, isNull);
    });

    for (final malformed in ['qualification', 'fractional count']) {
      test('a restarted direct settlement with malformed $malformed stays '
          'unknown', () async {
        final rig = _rig(noLookup(), models: [openAiDirect, openAiTwin]);
        await rig.startTurn();
        await rig.runs.updateMetadata(
          id: rig.runId,
          update: (metadata) => metadata
            ..[agentRunUsageMetadataKey] = const AgentRunUsage()
                .addTurn(usage: usage, generationId: 'saved-malformed')
                .toJson()
            ..[agentPendingCostSettlementsMetadataKey] = [
              {
                'generationId': 'saved-malformed',
                'modelId': openAiDirect.id,
                'createdAt': DateTime.now()
                    .toUtc()
                    .subtract(const Duration(hours: 1))
                    .toIso8601String(),
                'provider': openAiDirect.provider.name,
                'usage': {
                  'promptTokens': malformed == 'fractional count'
                      ? 1000.5
                      : 1000,
                  'completionTokens': 200,
                  'totalTokens': 1200,
                  'costEstimateQualified': malformed == 'qualification'
                      ? 'true'
                      : true,
                },
              },
            ],
        );

        await rig.orchestrator.reconcilePendingCosts();

        expect(rig.lookup.calls, isEmpty);
        expect(await rig.costEvents(), isEmpty);
        expect(rig.budget.reserved, {'saved-malformed': null});
        expect(rig.budget.reconciled, isEmpty);
        expect((await rig.runUsage()).isCostPending, isTrue);
        expect((await rig.message()).cost, isNull);
      });
    }

    test('a self-hosted turn holds nothing and records no cost', () async {
      final rig = _rig(noLookup(), models: [selfHosted]);
      await rig.startTurn();

      final admission = await rig.orchestrator.runtimeV2AdmitPaidCall(
        model: selfHosted,
        token: rig.token,
      );
      await rig.recordCall(selfHosted, usage: usage, admission: admission);

      expect(admission, isNull);
      expect(rig.budget.admitted, isEmpty);
      expect(rig.budget.reserved, isEmpty);
      expect(rig.lookup.calls, isEmpty);
      expect(await rig.costEvents(), isEmpty);
      final usageTotals = await rig.runUsage();
      expect(usageTotals.promptTokens, 1000);
      expect(usageTotals.generationCount, 0);
      expect(usageTotals.hasUnavailableCost, isFalse);
    });

    test('a ChatGPT subscription turn with a response ID is neither held nor '
        'looked up', () async {
      final rig = _rig(noLookup(), models: [chatGpt]);
      await rig.startTurn();

      await rig.recordCall(chatGpt, generationId: 'resp-1', usage: usage);
      // Give a (wrong) detached settlement time to reach the lookup.
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(rig.lookup.calls, isEmpty);
      expect(rig.budget.reserved, isEmpty);
      expect(await rig.costEvents(), isEmpty);
      final usageTotals = await rig.runUsage();
      expect(usageTotals.completionTokens, 200);
      expect(usageTotals.generationCount, 0);
      expect(usageTotals.isCostPending, isFalse);
    });
  });
}
