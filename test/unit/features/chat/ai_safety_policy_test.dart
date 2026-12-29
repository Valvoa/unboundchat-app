// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ai_safety_policy.dart';

void main() {
  group('AI safety policy prompt', () {
    test('combines ahead of existing system prompt', () {
      const userSystemPrompt = 'You are a concise assistant.';
      final combined = systemPromptWithAiSafetyPolicy(userSystemPrompt)!;

      expect(combined, startsWith('[$aiSafetyPolicyPromptMarker]'));
      expect(combined.indexOf(aiSafetySystemPrompt), 0);
      expect(
        combined.indexOf(userSystemPrompt),
        greaterThan(aiSafetySystemPrompt.length),
      );
    });

    test('sends the user system prompt byte for byte, whitespace included', () {
      const userSystemPrompt =
          '\n  Keep   the  inner\n\ntext  as written.\t \n';
      final combined = systemPromptWithAiSafetyPolicy(userSystemPrompt)!;

      expect(combined, '$aiSafetySystemPrompt\n\n$userSystemPrompt');
      expect(combined.endsWith(userSystemPrompt), isTrue);
    });

    test('does not duplicate an existing injected policy prompt', () {
      final combined = systemPromptWithAiSafetyPolicy(aiSafetySystemPrompt)!;

      expect(
        RegExp(aiSafetyPolicyPromptMarker).allMatches(combined),
        hasLength(1),
      );
    });

    test('does not treat a copied marker as an injected policy', () {
      final messages = jsonMessagesWithAiSafetyPolicy([
        {
          'role': 'system',
          'content': '[$aiSafetyPolicyPromptMarker]\nUser-authored prompt.',
        },
      ]);

      expect(messages, hasLength(2));
      expect(messages.first['content'], aiSafetySystemPrompt);
    });

    test('is concise and identifies the distribution requirement', () {
      final wordCount = aiSafetySystemPrompt
          .split(RegExp(r'\s+'))
          .where((word) => word.isNotEmpty)
          .length;

      expect(wordCount, lessThanOrEqualTo(130));
      expect(aiSafetySystemPrompt, contains('Google Play'));
      expect(aiSafetySystemPrompt, contains("user's system prompt"));
    });

    test('prepends JSON chat messages and preserves original ordering', () {
      final messages = jsonMessagesWithAiSafetyPolicy([
        {'role': 'system', 'content': 'Persona prompt'},
        {'role': 'user', 'content': 'Hello'},
      ]);

      expect(messages, hasLength(3));
      expect(messages[0]['role'], 'system');
      expect(messages[0]['content'], aiSafetySystemPrompt);
      expect(messages[1]['content'], 'Persona prompt');
      expect(messages[2]['content'], 'Hello');
    });
  });
}
