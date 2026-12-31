// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/cost/generation_cost_lookup.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

class _JournalStorage extends Fake implements SecureStorageService {
  final values = <String, String>{};

  @override
  LocalDataIdentity get localDataIdentity => const LocalDataIdentity.guest();

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

void main() {
  test(
    'unavailable lookup never treats missing or zero usage as a bill',
    () async {
      for (final usage in [
        null,
        const TokenUsage(
          promptTokens: 1,
          completionTokens: 2,
          totalTokens: 3,
          cost: 0,
        ),
      ]) {
        final result = await GenerationCostLookup.poll(
          generationId: 'proxy',
          modelId: 'free',
          modelIsFree: true,
          streamedUsage: usage,
          lookupAvailable: false,
          delay: (_) => fail('unexpected delay'),
          lookup: (_) => fail('unexpected lookup'),
        );
        expect(result.outcome, GenerationCostLookupOutcome.unavailable);
        expect(result.info, isNull);
      }
    },
  );

  test('paid pending metadata keeps the full backoff and exhaustion', () async {
    final delays = <Duration>[];
    final attempts = <int>[];
    final result = await GenerationCostLookup.poll(
      generationId: 'paid',
      modelId: 'paid',
      modelIsFree: false,
      lookupAvailable: true,
      delay: (duration) async => delays.add(duration),
      lookup: (attempt) async {
        attempts.add(attempt);
        return null;
      },
    );
    expect(delays.map((d) => d.inMilliseconds), [1500, 2000, 3000, 5000, 8000]);
    expect(attempts, [1, 2, 3, 4, 5]);
    expect(result.outcome, GenerationCostLookupOutcome.unresolved);
    expect(result.info, isNull);
  });

  testWidgets('a stalled lookup settles unknown within the total budget', (
    tester,
  ) async {
    GenerationCostLookupResult? result;
    var calls = 0;
    final pending = Completer<GenerationInfo?>();
    unawaited(
      GenerationCostLookup.poll(
        lookupAvailable: true,
        generationId: 'slow',
        modelId: 'paid',
        modelIsFree: false,
        delay: Future<void>.delayed,
        lookup: (_) {
          calls++;
          return pending.future;
        },
      ).then((value) => result = value),
    );
    for (var second = 0; second < 25; second++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(result?.outcome, GenerationCostLookupOutcome.unresolved);
    final settledCalls = calls;
    pending.complete(
      const GenerationInfo(id: 'slow', model: 'paid', totalCost: 1),
    );
    await tester.pump(const Duration(seconds: 30));
    expect(calls, settledCalls, reason: 'no polling after the deadline');
    expect(result?.info, isNull);
  });

  test(
    'a positive streamed bill needs no generation lookup or delay',
    () async {
      var lookups = 0;
      var delays = 0;
      final result = await GenerationCostLookup.poll(
        lookupAvailable: true,
        generationId: 'gen',
        modelId: 'paid',
        modelIsFree: false,
        streamedUsage: const TokenUsage(
          promptTokens: 12,
          completionTokens: 3,
          totalTokens: 15,
          cost: 0.02,
        ),
        delay: (_) async {
          delays++;
        },
        lookup: (_) async {
          lookups++;
          return null;
        },
      );
      expect(result.info?.totalCost, 0.02);
      expect(lookups, 0);
      expect(delays, 0);
    },
  );

  const usage = TokenUsage(
    promptTokens: 12,
    completionTokens: 3,
    totalTokens: 15,
    cost: 0,
  );
  for (final provider in [ApiProviderType.openRouter, ApiProviderType.openAi]) {
    final model = UnifiedModel(
      id: 'catalog-free',
      name: 'Free',
      provider: provider,
      promptPricing: 0,
      completionPricing: 0,
    );
    test('known free $provider holds a priced zero only with usage', () {
      List<GenerationCostReservationRequest> plan(TokenUsage? captured) =>
          planGenerationCostReservations(
            models: [model],
            model: model,
            generationIds: ['gen'],
            generationUsage: {'gen': ?captured},
            fallbackGenerationId: 'gen',
            directUsage: captured,
          );
      expect(plan(usage).single.amount, 0.0);
      expect(plan(null).single.amount, isNull);
      expect(
        estimateCatalogGenerationCost(
          models: [model],
          provider: provider,
          modelId: model.id,
          usage: usage,
        ),
        isNull,
      );
    });
  }

  test('zero hold stays priced through reserve and replacement', () {
    final ledger = CostReservationLedger();
    const identity = LocalDataIdentity.guest();
    final now = DateTime.utc(2026, 9, 30);
    ledger.reserve(
      identity: identity,
      generationId: 'admission',
      amount: null,
      provider: ApiProviderType.openRouter,
      modelId: 'free',
      now: now,
    );
    ledger.replace(
      identity: identity,
      previousGenerationId: 'admission',
      generationId: 'gen',
      amount: 0.0,
      provider: ApiProviderType.openRouter,
      modelId: 'free',
      now: now,
    );
    expect(ledger.reservation(identity, 'gen')!.amount, 0.0);
    expect(ledger.totals(identity, now).unpricedDaily, isFalse);
    for (final invalid in [double.nan, double.infinity, -1.0]) {
      ledger.reserve(
        identity: identity,
        generationId: 'invalid',
        amount: invalid,
        provider: ApiProviderType.openRouter,
        modelId: 'unknown',
        now: now,
      );
      expect(ledger.reservation(identity, 'invalid')!.isUnpriced, isTrue);
    }
  });

  test('zero hold stays priced after journal restart', () async {
    final storage = _JournalStorage();
    const identity = LocalDataIdentity.guest();
    final ledger = CostReservationLedger();
    await ledger.initialize(identity, storage);
    ledger.reserve(
      identity: identity,
      generationId: 'gen',
      amount: 0.0,
      provider: ApiProviderType.openRouter,
      modelId: 'free',
      now: DateTime.now(),
      dispatched: true,
    );
    await ledger.flush(identity);
    final restarted = CostReservationLedger();
    await restarted.initialize(identity, storage);
    expect(restarted.reservation(identity, 'gen')!.amount, 0.0);
    expect(restarted.totals(identity, DateTime.now()).unpricedDaily, isFalse);
  });

  test('free lookup settles the first matching zero', () async {
    var calls = 0;
    final result = await GenerationCostLookup.poll(
      lookupAvailable: true,
      generationId: 'gen',
      modelId: 'free',
      modelIsFree: true,
      streamedUsage: usage,
      delay: (_) async {},
      lookup: (_) async {
        calls++;
        return const GenerationInfo(id: 'gen', model: 'free', totalCost: 0);
      },
    );
    expect(calls, 1);
    expect(result.outcome, GenerationCostLookupOutcome.freeModelZero);
    expect(result.info!.promptTokens, 12);
  });

  test(
    'free lookup ignores another generation and absent billing evidence',
    () async {
      for (final info in [
        const GenerationInfo(id: 'other', model: 'free', totalCost: 0),
        const GenerationInfo(
          id: 'gen',
          model: 'free',
          totalCost: 0,
          costPresent: false,
        ),
      ]) {
        final result = await GenerationCostLookup.poll(
          lookupAvailable: true,
          generationId: 'gen',
          modelId: 'free',
          modelIsFree: true,
          delay: (_) async {},
          lookup: (_) async => info,
        );
        expect(result.outcome, GenerationCostLookupOutcome.unresolved);
      }
    },
  );
}
