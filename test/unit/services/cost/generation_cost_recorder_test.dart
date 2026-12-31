// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/hash_utils.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/features/settings/data/repositories/cost_event_repository.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/cost/generation_cost_recorder.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../../helpers/mock_services.dart';
import '../../../helpers/test_provider_overrides.dart'
    show SettlementTimerProbe;

class _RecordingBudgetNotifier extends BudgetNotifier {
  final recorded = <double>[];
  final reservations = <String, double?>{};

  @override
  BudgetSettings build() => BudgetSettings.defaults;

  @override
  Future<void> recordCost(double cost) async => recorded.add(cost);

  @override
  void reserveGenerationCost({
    required LocalDataIdentity identity,
    required String generationId,
    required double? amount,
    required ApiProviderType provider,
    required String modelId,
  }) {
    reservations[generationId] = amount;
  }

  @override
  void reconcileGenerationCost({
    required LocalDataIdentity identity,
    required String generationId,
    required double exactCost,
    required bool isNewCostEvent,
    required ApiProviderType provider,
  }) {
    reservations.remove(generationId);
    if (isNewCostEvent && exactCost > 0) recorded.add(exactCost);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    registerFallbackValue(ApiProvider.openRouter);
  });

  late AppDatabase db;
  late MockSecureStorageService storage;
  late ProviderContainer container;
  late _RecordingBudgetNotifier budget;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    storage = MockSecureStorageService();
    when(() => storage.getApiKey(any())).thenAnswer((_) async => null);
    when(
      () => storage.getApiKey(ApiProvider.openRouter),
    ).thenAnswer((_) async => 'key');
    when(
      () => storage.getApiKey(ApiProvider.openAi),
    ).thenAnswer((_) async => 'direct-openai-key');
    when(
      () => storage.getApiKey(ApiProvider.google),
    ).thenAnswer((_) async => 'direct-google-key');
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        secureStorageProvider.overrideWithValue(storage),
        isFreeTierModeProvider.overrideWith((_) async => false),
        costEventRepositoryProvider.overrideWith(
          (_) => CostEventRepository(db),
        ),
        allModelsProvider.overrideWithValue(const [
          UnifiedModel(
            id: 'openai/gpt-direct',
            name: 'GPT direct catalog price',
            provider: ApiProviderType.openRouter,
            promptPricing: 0.001,
            completionPricing: 0.002,
          ),
          UnifiedModel(
            id: 'google/gemini-direct',
            name: 'Gemini direct catalog price',
            provider: ApiProviderType.openRouter,
            promptPricing: 0.003,
            completionPricing: 0.004,
          ),
        ]),
        budgetProvider.overrideWith(_RecordingBudgetNotifier.new),
      ],
    );
    budget =
        container.read(budgetProvider.notifier) as _RecordingBudgetNotifier;
  });

  tearDown(() async {
    container.dispose();
    await db.close();
  });

  testWidgets('disposing the recorder cancels pending settlement timers', (
    tester,
  ) async {
    await SettlementTimerProbe((duration) => tester.pump(duration)).run((
      clock,
    ) async {
      final service = MockOpenRouterService();
      when(() => service.isFreeTier).thenReturn(false);
      final recorder = container.read(generationCostRecorderProvider);
      var completed = false;
      unawaited(
        recorder
            .recordOpenRouter(
              modelId: 'model',
              metadata: const GenerationCostMetadata(generationId: 'pending'),
              service: service,
            )
            .then((_) => completed = true),
      );
      await clock.flushMicrotasks();
      expect(clock.pendingTimers, isNotEmpty);

      container.dispose();
      await clock.flushMicrotasks();
      expect(clock.pendingTimers, isEmpty);
      expect(completed, isTrue);
      expect(budget.reservations, containsPair('pending', null));
      expect(budget.recorded, isEmpty);
      verifyNever(() => service.getGenerationInfo(any()));
    });
  });

  test(
    'OpenRouter ancillary generation records usage cost without blocking',
    () async {
      await container
          .read(generationCostRecorderProvider)
          .recordOpenRouter(
            modelId: 'openai/helper',
            metadata: const GenerationCostMetadata(
              generationId: 'helper-generation',
              usage: TokenUsage(
                promptTokens: 10,
                completionTokens: 5,
                totalTokens: 15,
                cost: 0.025,
              ),
            ),
          );

      final events = await db.select(db.costEvents).get();
      expect(events, hasLength(1));
      expect(events.single.generationId, 'helper-generation');
      expect(events.single.cost, 0.025);
      expect(events.single.apiKeyHash, hashApiKey('key'));
      expect(budget.recorded, [0.025]);
    },
  );

  test(
    'proxy helper keeps an unknown hold without polling or recording zero',
    () async {
      final service = MockOpenRouterService();
      when(() => service.isFreeTier).thenReturn(true);
      final waits = <Duration>[];
      final recorder = container.read(
        Provider(
          (ref) => GenerationCostRecorder(
            ref,
            pollDelay: (delay) async => waits.add(delay),
          ),
        ),
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await recorder.recordOpenRouter(
        modelId: 'model',
        metadata: const GenerationCostMetadata(generationId: 'proxy-helper'),
        service: service,
      );
      expect(waits, isEmpty);
      verifyNever(() => service.getGenerationInfo(any()));
      expect(await db.select(db.costEvents).get(), isEmpty);
      expect(budget.recorded, isEmpty);
      expect(budget.reservations, containsPair('proxy-helper', null));
      expect(
        lines.where((line) => line.contains('reason=pricing_unavailable')),
        hasLength(1),
      );
    },
  );

  test('a paid provisional zero stays unknown and keeps its hold', () async {
    final service = MockOpenRouterService();
    when(() => service.isFreeTier).thenReturn(false);
    when(() => service.getGenerationInfo('zero')).thenAnswer(
      (_) async => GenerationInfo.fromJson({
        'id': 'zero',
        'model': 'model',
        'total_cost': 0,
      }),
    );
    final recorder = container.read(
      Provider((ref) => GenerationCostRecorder(ref, pollDelay: (_) async {})),
    );
    await recorder.recordOpenRouter(
      modelId: 'model',
      metadata: const GenerationCostMetadata(generationId: 'zero'),
      service: service,
    );
    final events = await db.select(db.costEvents).get();
    expect(events, isEmpty);
    expect(budget.reservations, containsPair('zero', null));
  });

  for (final providerCase in const [
    (ApiProviderType.openAi, 'gpt-direct', 0.008),
    (ApiProviderType.google, 'gemini-3.8-flash', 0.0000105),
  ]) {
    test(
      'direct ${providerCase.$1.name} generation derives and records cost',
      () async {
        await container
            .read(generationCostRecorderProvider)
            .recordDirect(
              provider: providerCase.$1,
              modelId: providerCase.$2,
              metadata: GenerationCostMetadata(
                usage: TokenUsage(
                  requestStartedAt: DateTime.utc(2026, 10, 1),
                  promptTokens: 4,
                  completionTokens: 2,
                  totalTokens: 6,
                  cost: 0,
                ),
              ),
            );

        final events = await db.select(db.costEvents).get();
        expect(events, hasLength(1));
        expect(events.single.promptTokens, 4);
        expect(events.single.completionTokens, 2);
        expect(events.single.cost, closeTo(providerCase.$3, 0.0000001));
        final directKey = switch (providerCase.$1) {
          ApiProviderType.openAi => 'direct-openai-key',
          ApiProviderType.google => 'direct-google-key',
          _ => throw StateError('Unexpected direct provider'),
        };
        expect(
          events.single.apiKeyHash,
          hashApiKeyForCostBucket(
            bucket: 'direct_${providerCase.$1.name}',
            apiKey: directKey,
          ),
        );
        expect(events.single.apiKeyHash, isNot(hashApiKey('key')));
      },
    );
  }

  test(
    'unknown direct pricing writes no zero row and permits later settlement',
    () async {
      final recorder = container.read(generationCostRecorderProvider);
      await recorder.recordDirect(
        provider: ApiProviderType.openAi,
        modelId: 'unpriced-direct-model',
        metadata: const GenerationCostMetadata(
          generationId: 'direct-generation-later-priced',
          usage: TokenUsage(
            promptTokens: 4,
            completionTokens: 2,
            totalTokens: 6,
          ),
        ),
      );

      expect(await db.select(db.costEvents).get(), isEmpty);
      expect(budget.recorded, isEmpty);

      await recorder.recordDirect(
        provider: ApiProviderType.openAi,
        modelId: 'unpriced-direct-model',
        metadata: const GenerationCostMetadata(
          generationId: 'direct-generation-later-priced',
          totalCost: 0.125,
        ),
      );

      final events = await db.select(db.costEvents).get();
      expect(events, hasLength(1));
      expect(events.single.generationId, 'direct-generation-later-priced');
      expect(events.single.cost, 0.125);
      expect(budget.recorded, [0.125]);
    },
  );

  group('Google-direct without its OpenRouter twin loaded', () {
    late List<String> lines;

    setUp(() {
      lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
    });

    Future<void> recordGoogle(String modelId) => container
        .read(generationCostRecorderProvider)
        .recordDirect(
          provider: ApiProviderType.google,
          modelId: modelId,
          metadata: GenerationCostMetadata(
            generationId: 'local-chat-direct:1:2:0',
            usage: TokenUsage(
              requestStartedAt: DateTime.utc(2026, 10, 1),
              promptTokens: 1000,
              completionTokens: 200,
              totalTokens: 1200,
            ),
          ),
        );

    test('a current Gemini model is priced from the bundled table', () async {
      await recordGoogle('gemini-3.8-flash');

      final events = await db.select(db.costEvents).get();
      expect(events, hasLength(1));
      // 1000 * $0.75/1M + 200 * $3.75/1M.
      expect(events.single.cost, closeTo(0.0015, 1e-12));
      expect(events.single.generationId, 'local-chat-direct:1:2:0');
      expect(budget.recorded.single, closeTo(0.0015, 1e-12));
      expect(budget.reservations, isEmpty);
      expect(lines.where((l) => l.contains('pricing_unavailable')), isEmpty);
    });

    test(
      'an unknown Gemini model still degrades to an unpriced hold',
      () async {
        await recordGoogle('gemini-9.9-unlisted');

        expect(await db.select(db.costEvents).get(), isEmpty);
        expect(budget.recorded, isEmpty);
        expect(budget.reservations, {'local-chat-direct:1:2:0': null});
        expect(
          lines.where(
            (l) =>
                l.contains('event=analytics.cost_recording.blocked') &&
                l.contains('reason=pricing_unavailable'),
          ),
          hasLength(1),
        );
      },
    );
  });
}
