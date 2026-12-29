// SPDX-License-Identifier: MIT
// Profile qualification only; no model inference or compression disablement.
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/runtime/compression/context_compressor.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import '../../../../../helpers/research_evaluation/evaluation_reasoner.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

void main() {
  Map<String, Object?> manifest([Object? profile]) => {
    'version': 1,
    'id': 'context-profile',
    'question': 'Controlled profile.',
    'model_profile': ?profile,
  };
  test('legacy and vision-only profiles preserve context/output defaults', () {
    for (final json in [
      manifest(),
      manifest({'supports_vision': true}),
    ]) {
      final task = EvaluationTask.fromJson(json);
      expect(task.contextLength, 128000);
      expect(task.maxOutputTokens, 4096);
      expect(task.model.contextLength, isNull);
    }
  });
  for (final fields in [
    {'context_length': 258400},
    {'max_output_tokens': 4096},
    {'context_length': null, 'max_output_tokens': 4096},
    {'context_length': 258400.0, 'max_output_tokens': 4096},
    {'context_length': true, 'max_output_tokens': 4096},
    {'context_length': 8191, 'max_output_tokens': 4096},
    {'context_length': 258401, 'max_output_tokens': 4096},
    {'context_length': 258400, 'max_output_tokens': 0},
    {'context_length': 258400, 'max_output_tokens': 4097},
    {'context_length': 258400, 'max_output_tokens': 4096.0},
    {'context_length': 258400, 'max_output_tokens': 4096, 'paid_route': true},
  ]) {
    test('reject malformed paired token fields $fields', () {
      expect(
        () => EvaluationTask.fromJson(
          manifest({'supports_vision': false, ...fields}),
        ),
        throwsFormatException,
      );
    });
  }
  test('main and child models share declared native compression profile', () {
    final task = EvaluationTask.fromJson(
      manifest({
        'supports_vision': false,
        'context_length': 258400,
        'max_output_tokens': 4096,
      }),
    );
    final resolver = EvaluationModelResolver(
      EvaluationModelService(reasoner: (_) async => {}, runId: task.id),
      contextLength: task.contextLength,
      maxOutputTokens: task.maxOutputTokens,
    );
    const child = UnifiedModel(
      id: 'controlled-child',
      name: 'Child',
      provider: ApiProviderType.chatGpt,
      supportsTools: true,
    );
    final compressor = ContextCompressor(
      texts: const HermesPromptTextsAdapter(),
    );
    for (final model in [task.model, child]) {
      final profile = resolver.profileFor(model);
      expect(profile.contextLength, 258400);
      expect(profile.maxOutputTokens, 4096);
      expect(
        compressor.thresholdTokens(
          contextLength: profile.contextLength,
          maxOutputTokens: profile.maxOutputTokens,
        ),
        190728,
      );
    }
    expect(
      compressor.thresholdTokens(contextLength: 128000, maxOutputTokens: 4096),
      92928,
    );
  });
}
