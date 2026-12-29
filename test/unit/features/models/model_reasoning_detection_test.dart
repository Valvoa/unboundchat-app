// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/models/data/capabilities/model_capability_resolver.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';

bool _openAiReasons(String id) => UnifiedModel.fromOpenAI(
  OpenAIModel(id: id, name: id, ownedBy: 'openai'),
).supportsReasoning;

bool _geminiReasons(Map<String, dynamic> json) =>
    UnifiedModel.fromGemini(GeminiModel.fromJson(json)).supportsReasoning;

void main() {
  group('OpenAI-direct reasoning comes from the model family', () {
    for (final id in [
      'o1',
      'o1-mini',
      'o3',
      'o3-mini',
      'o4-mini',
      'o4-mini-2025-04-16',
      'o5',
      'gpt-5',
      'gpt-5-mini',
      'gpt-5.1',
    ]) {
      test('$id reasons', () => expect(_openAiReasons(id), isTrue));
    }

    for (final id in [
      'gpt-4o',
      'gpt-4.1',
      'gpt-4o-audio-preview',
      'gpt-5-chat-latest',
      // A fine-tune whose suffix happens to contain `o1` is still gpt-4o.
      'ft:gpt-4o-mini-2024-07-18:acme-co1::AbC123',
    ]) {
      test('$id does not reason', () => expect(_openAiReasons(id), isFalse));
    }

    test('the OpenRouter catalog entry outranks the family rule', () {
      final resolver = ModelCapabilityResolver(
        table: ModelCapabilityResolver.bundled().table,
        catalog: OpenRouterCatalogIndex([
          const OpenRouterModel(
            id: 'openai/gpt-4.1',
            name: 'GPT-4.1',
            supportsReasoning: true,
          ),
        ]),
      );
      expect(
        resolver.supportsReasoning(ApiProviderType.openAi, 'gpt-4.1'),
        true,
      );
    });
  });

  group('Gemini-direct reasoning', () {
    test('uses the API thinking flag when ListModels sends it', () {
      expect(
        _geminiReasons({
          'name': 'models/gemini-2.5-flash-lite',
          'thinking': false,
        }),
        isFalse,
      );
      expect(
        _geminiReasons({'name': 'models/gemma-3-27b-it', 'thinking': true}),
        isTrue,
      );
    });

    for (final (id, reasons) in [
      ('gemini-2.5-pro', true),
      ('gemini-2.5-flash', true),
      ('gemini-3.8-flash', true),
      ('gemini-flash-latest', true),
      ('gemini-2.0-flash-thinking-exp-01-21', true),
      ('gemini-2.0-flash', false),
      ('gemini-1.5-pro', false),
      ('gemini-2.5-flash-preview-tts', false),
      ('gemini-2.5-flash-image', false),
      ('gemma-3-27b-it', false),
    ]) {
      test('$id falls back to its family: $reasons', () {
        expect(_geminiReasons({'name': 'models/$id'}), reasons);
      });
    }
  });
}
