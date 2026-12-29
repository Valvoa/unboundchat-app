// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/chat/streaming/usage_tracker.dart';
import '../../../helpers/test_models.dart';

void main() {
  const usage = TokenUsage(
    promptTokens: 100,
    completionTokens: 20,
    totalTokens: 120,
    cachedTokens: 40,
  );
  test('later requests cannot reprice original model or tariff date', () {
    final tracker = UsageTracker(apiKeyHash: 'fixture');
    final first = TokenUsage(
      promptTokens: 200000,
      completionTokens: 100,
      totalTokens: 200100,
      requestStartedAt: DateTime.utc(2026, 12, 31),
    );
    tracker.settleTerminalUsage(usage: first, model: testModelGemini);
    tracker.beginIteration();
    tracker.settleTerminalUsage(usage: usage, model: testModelOpenAI);
    expect(tracker.iterations.first.modelId, testModelGemini.id);
    expect(tracker.iterations.first.provider, testModelGemini.provider);
    expect(
      tracker.iterations.first.usage!.requestStartedAt,
      DateTime.utc(2026, 12, 31),
    );
    expect(tracker.iterations.last.modelId, testModelOpenAI.id);
    expect(tracker.iterations.last.provider, testModelOpenAI.provider);
  });

  test('late usage updates preserve original model provenance', () {
    final tracker = UsageTracker(apiKeyHash: 'fixture');
    tracker.settleTerminalUsage(usage: usage, model: testModelGemini);
    tracker.settleTerminalUsage(usage: usage, model: testModelOpenAI);
    expect(tracker.iterations.single.modelId, testModelGemini.id);
    expect(tracker.iterations.single.provider, testModelGemini.provider);
    expect(tracker.totalPromptTokens, 100);
  });
  test('terminal usage commits an iteration exactly once', () {
    final tracker = UsageTracker(apiKeyHash: 'test');
    tracker.settleTerminalUsage(usage: usage, generationId: 'gen-1');
    tracker.settleTerminalUsage(usage: usage, generationId: 'gen-1');
    expect(tracker.totalPromptTokens, 100);
    expect(tracker.totalCompletionTokens, 20);
    expect(tracker.totalCachedTokens, 40);
    expect(tracker.generationIds, ['gen-1']);
    expect(tracker.generationUsage['gen-1'], usage);
  });

  test('terminal usage preserves an already committed iteration', () {
    final tracker = UsageTracker(apiKeyHash: 'test');
    tracker.commitIteration(usage: usage);
    tracker.settleTerminalUsage(usage: usage, generationId: 'gen-1');
    expect(tracker.totalPromptTokens, 100);
    expect(tracker.totalCompletionTokens, 20);
    expect(tracker.generationUsage['gen-1'], usage);
  });

  test('terminal usage counts a new iteration', () {
    final tracker = UsageTracker(apiKeyHash: 'test');
    tracker.commitIteration(usage: usage, generationId: 'gen-1');
    tracker.beginIteration();
    tracker.settleTerminalUsage(usage: usage, generationId: 'gen-2');
    expect(tracker.totalPromptTokens, 200);
    expect(tracker.totalCompletionTokens, 40);
    expect(tracker.totalCachedTokens, 80);
    expect(tracker.generationIds, ['gen-1', 'gen-2']);
  });

  test('UsageTracker aggregates cached tokens across iterations', () {
    final tracker = UsageTracker(apiKeyHash: 'test-key-hash');

    tracker.commitIteration(
      usage: const TokenUsage(
        promptTokens: 100,
        completionTokens: 20,
        totalTokens: 120,
        cachedTokens: 80,
      ),
      generationId: 'gen-1',
    );
    tracker.commitIteration(
      usage: const TokenUsage(
        promptTokens: 50,
        completionTokens: 10,
        totalTokens: 60,
        cachedTokens: 40,
      ),
      generationId: 'gen-2',
    );

    expect(tracker.totalPromptTokens, 150);
    expect(tracker.totalCompletionTokens, 30);
    expect(tracker.totalCachedTokens, 120);
    expect(tracker.generationIds, ['gen-1', 'gen-2']);
  });
}
