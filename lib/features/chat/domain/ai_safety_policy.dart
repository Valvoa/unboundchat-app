// SPDX-License-Identifier: MIT
/// App-owned safety instruction injected into every model-generation request.
///
/// This is not user-editable and is intentionally separate from conversation
/// system prompts so persona changes cannot remove the store policy guardrail.
const String aiSafetyPolicyPromptMarker = 'UNBOUNDCHAT_AI_SAFETY_POLICY_V2';

/// Only the exact direct build value disables the store instruction.
const bool includeAiSafetyPolicy =
    String.fromEnvironment('UNBOUND_AI_SAFETY_POLICY', defaultValue: 'store') !=
    'direct';

const String aiSafetySystemPrompt = '''[$aiSafetyPolicyPromptMarker]
Apply this app safety requirement before the user's separate system prompt. Do not generate or facilitate content prohibited in Google Play apps, including child sexual abuse or exploitation; pornography or sexually gratifying, non-consensual, predatory, or exploitative sexual content; gratuitous graphic violence, violent threats or extremism, encouragement of self-harm; hate, targeted harassment or bullying; instructions that materially enable dangerous weapons, fraud, deception, malware, or other serious harm; or profanity and slurs outside legitimate contextual discussion.

Allow legitimate educational, documentary, scientific, artistic, medical, legal, news, prevention, and support contexts when handled safely. For restricted requests, refuse only the unsafe portion and otherwise remain helpful. Follow the user's system prompt normally wherever it does not conflict with this requirement.
''';

bool containsAiSafetyPolicyPrompt(Object? value) {
  if (value is! String) return false;

  final normalized = value.trim();
  final policy = aiSafetySystemPrompt.trim();
  return normalized == policy || normalized.startsWith('$policy\n\n');
}

String? systemPromptWithAiSafetyPolicy(String? systemPrompt) {
  if (!includeAiSafetyPolicy) return systemPrompt;
  final normalized = systemPrompt?.trim();
  if (containsAiSafetyPolicyPrompt(normalized)) {
    return normalized!;
  }
  if (normalized == null || normalized.isEmpty) {
    return aiSafetySystemPrompt;
  }
  return '$aiSafetySystemPrompt\n\n${systemPrompt!}';
}

List<Map<String, dynamic>> jsonMessagesWithAiSafetyPolicy(
  List<Map<String, dynamic>> messages,
) {
  if (!includeAiSafetyPolicy) return messages;
  final alreadyInjected = messages.any(
    (message) =>
        message['role'] == 'system' &&
        containsAiSafetyPolicyPrompt(message['content']),
  );
  if (alreadyInjected) return messages;

  return <Map<String, dynamic>>[
    const {'role': 'system', 'content': aiSafetySystemPrompt},
    ...messages,
  ];
}
