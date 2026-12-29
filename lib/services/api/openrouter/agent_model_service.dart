// SPDX-License-Identifier: MIT
part of 'openrouter_client.dart';

/// Minimal model-turn contract shared by OpenRouter and account-backed Codex.
/// Agent runs own their tool loop; a provider only streams one model turn.
abstract class AgentModelService {
  AiTransferClientAdmission? get consentAdmission;

  Stream<StreamingChunk> streamMessage({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    required String modelId,
    required List<ChatMessage> messages,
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
    WebSearchSettings? webSearchSettings,
    List<Map<String, dynamic>>? tools,
    List<ModelServerTool>? serverTools,
    void Function(ModelServerToolActivity)? onServerToolActivity,
    PromptCacheDirectives? promptCache,
    bool captureProviderReplay = false,
    CancelToken? cancelToken,
  });
}
