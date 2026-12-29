// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';

import '../../../../features/chat/domain/web_search_settings.dart';
import '../../../api/gemini_service.dart';
import '../../../api/model_server_tools.dart';
import '../../../api/openai_service.dart';
import '../../../api/openrouter/openrouter_client.dart';
import '../../../api/streaming_chunk.dart';
import '../../../privacy/ai_transfer_client_admission.dart';
import '../../../privacy/ai_transfer_consent_scope.dart';
import '../contracts/prompt_types.dart';

/// Sends OpenAI API turns through the plain, tool-free path.
class OpenAiPlainModelService implements AgentModelService {
  const OpenAiPlainModelService(this.service);
  final OpenAIService service;
  @override
  AiTransferClientAdmission? get consentAdmission => service.consentAdmission;

  @override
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
  }) => service.streamMessage(
    transferPurpose: transferPurpose,
    transferOperation: transferOperation,
    requestIsCurrent: requestIsCurrent,
    modelId: modelId,
    messages: [
      for (final message in messages)
        OpenAIChatMessage(
          role: message.role,
          content: message.images.isEmpty
              ? message.content
              : [
                  if (message.content.isNotEmpty)
                    {'type': 'text', 'text': message.content},
                  for (final image in message.images)
                    {
                      'type': 'image_url',
                      'image_url': {'url': image.dataUrl},
                    },
                ],
          sourceData: message.sourceData,
        ),
    ],
    temperature: temperature,
    maxTokens: maxTokens,
    reasoningEffort: reasoningEffort,
    cancelToken: cancelToken,
  );
}

/// Sends Google turns through the plain, tool-free path.
class GeminiPlainModelService implements AgentModelService {
  const GeminiPlainModelService(this.service);
  final GeminiService service;
  @override
  AiTransferClientAdmission? get consentAdmission => service.consentAdmission;

  @override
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
  }) => service.streamMessage(
    transferPurpose: transferPurpose,
    transferOperation: transferOperation,
    requestIsCurrent: requestIsCurrent,
    modelId: modelId,
    systemPrompt: messages
        .where((m) => m.role == 'system')
        .map((m) => m.content)
        .join('\n\n'),
    messages: [
      for (final message in messages)
        if (message.role != 'system')
          GeminiChatMessage(
            role: message.role == 'assistant' ? 'model' : 'user',
            content: message.content,
            sourceData: message.sourceData,
            images: [
              for (final image in message.images)
                GeminiImageAttachment(
                  base64Data: image.base64Data,
                  mimeType: image.mimeType,
                ),
            ],
          ),
    ],
    temperature: temperature,
    maxTokens: maxTokens,
    cancelToken: cancelToken,
  );
}
