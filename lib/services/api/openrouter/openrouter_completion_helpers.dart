// SPDX-License-Identifier: MIT
part of 'openrouter_client.dart';

// Non-streaming completion transport implementations; public API wrappers stay
// on OpenRouterService so overriding clients and test doubles retain semantics.
extension _OpenRouterCompletionHelpers on OpenRouterService {
  Future<String> _sendMessage({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    required String modelId,
    required List<ChatMessage> messages,
    double? temperature,
    int? maxTokens,
    bool zdrEnabled = false,
    OpenRouterGenerationCallback? onGeneration,
  }) async {
    _credential.requireValid();
    final recordUsage = SessionLogger.providerUsageRecorder();
    try {
      if (isFreeTier) {
        return await _collectFreeTierMessage(
          transferPurpose: transferPurpose,
          transferOperation: transferOperation,
          requestIsCurrent: requestIsCurrent,
          modelId: modelId,
          messages: messages,
          temperature: temperature,
          maxTokens: maxTokens,
          zdrEnabled: zdrEnabled,
          onGeneration: onGeneration,
        );
      }

      final requestMessages = chatMessagesWithAiSafetyPolicy(messages);
      final response = await _dio.post(
        ApiConstants.openRouterChatEndpoint,
        options: Options(
          extra: {
            aiTransferPurposeOption: transferPurpose,
            aiTransferOperationOption: transferOperation,
            aiTransferRequestCurrentOption: ?requestIsCurrent,
            aiTransferSourceDataOption: {
              for (final message in messages) ...message.sourceData,
            },
          },
        ),
        data: {
          'model': modelId,
          'messages': requestMessages.map((m) => m.toJson()).toList(),
          'temperature': ?temperature,
          'max_tokens': ?maxTokens,
          if (zdrEnabled) 'provider': openRouterZdrProviderPreferences,
        },
      );

      final usage = OpenRouterService._tokenUsageFromResponse(
        response.data['usage'],
      );
      recordUsage(usage);
      onGeneration?.call(response.data['id'] as String?, usage);
      final choices = response.data['choices'] as List;
      if (choices.isEmpty) throw OpenRouterException('No response from model');

      return choices[0]['message']['content'] as String;
    } on DioException catch (e) {
      throw _handleError(e);
    }
  }

  Future<Map<String, dynamic>> _sendJsonMessage({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    required String model,
    required String systemPrompt,
    required String userMessage,
    int? maxTokens,
    bool zdrEnabled = false,
  }) async {
    _credential.requireValid();
    final recordUsage = SessionLogger.providerUsageRecorder();
    try {
      final messages = jsonMessagesWithAiSafetyPolicy([
        {'role': 'system', 'content': systemPrompt},
        {'role': 'user', 'content': userMessage},
      ]);
      final response = await _dio.post(
        ApiConstants.openRouterChatEndpoint,
        options: Options(
          extra: {
            aiTransferPurposeOption: transferPurpose,
            aiTransferOperationOption: transferOperation,
            aiTransferRequestCurrentOption: ?requestIsCurrent,
          },
        ),
        data: {
          'model': model,
          if (zdrEnabled) 'provider': openRouterZdrProviderPreferences,
          'messages': messages,
          'temperature': 0.3,
          'max_tokens': maxTokens ?? 500,
          'response_format': {'type': 'json_object'},
        },
      );

      recordUsage(
        OpenRouterService._tokenUsageFromResponse(response.data['usage']),
      );
      final choices = response.data['choices'] as List;
      if (choices.isEmpty) {
        throw OpenRouterException('No response from model');
      }

      final text = choices[0]['message']['content'] as String;
      try {
        return jsonDecode(text) as Map<String, dynamic>;
      } catch (e) {
        // Model returned non-JSON despite response_format=json — wrap raw text.
        AppLogger.instance.event(
          LogEvents.apiJsonMessageDecodeTrace,
          fields: _openRouterFields(phase: 'raw_text_fallback'),
          error: e,
        );
        return {'raw': text};
      }
    } on DioException catch (e) {
      throw _handleError(e);
    }
  }
}
