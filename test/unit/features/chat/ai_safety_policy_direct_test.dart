// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ai_safety_policy.dart';
import 'package:unboundchat/features/chat/presentation/providers/ai_safety_policy_provider.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_request_builder.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart'
    show ChatMessage;

void main() {
  test(
    'direct build keeps the user prompt and all message families unchanged',
    () {
      expect(includeAiSafetyPolicy, isFalse);
      // The identity tab shows the safety note only while this is true.
      final container = ProviderContainer();
      addTearDown(container.dispose);
      expect(container.read(includeAiSafetyPolicyProvider), isFalse);
      expect(systemPromptWithAiSafetyPolicy('My own prompt'), 'My own prompt');
      expect(systemPromptWithAiSafetyPolicy(null), isNull);
      final json = <Map<String, dynamic>>[
        {'role': 'system', 'content': 'My own prompt'},
        {'role': 'user', 'content': 'Hello'},
      ];
      expect(identical(jsonMessagesWithAiSafetyPolicy(json), json), isTrue);
      final chat = <ChatMessage>[
        const ChatMessage(role: 'system', content: 'My own prompt'),
      ];
      expect(identical(chatMessagesWithAiSafetyPolicy(chat), chat), isTrue);
      final request = buildStreamRequest(
        modelId: 'openai/test',
        messages: chat,
      );
      final sent = request['messages'] as List;
      expect(sent, hasLength(1));
      expect(sent.single['content'], 'My own prompt');
    },
    skip: includeAiSafetyPolicy,
  );
}
