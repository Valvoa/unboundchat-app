// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';

import '../../../../../core/local_data/identity_pinned_reader.dart';
import '../../../../../features/models/data/repositories/model_repository.dart';
import '../../../../../features/self_hosted/data/providers/self_hosted_providers.dart';
import '../../../../api/gemini_service.dart';
import '../../../../api/openai_service.dart';
import '../../../../api/openrouter_service.dart';
import '../../../../api/self_hosted_service.dart';
import '../../../../api/streaming_chunk.dart';
import '../../../../privacy/ai_transfer_client_admission.dart';

/// Uses the same provider names and installed clients as the naming helper.
/// Audio conversion stays here because plain agent adapters drop audio parts.
final class AudioTranscriptionRoute {
  const AudioTranscriptionRoute(this.provider, this.modelId, this.client);

  final ApiProviderType provider;
  final String modelId;
  final Object client;

  OpenRouterService? get openRouter => switch (client) {
    final OpenRouterService service => service,
    _ => null,
  };
  bool get isFreeTier => openRouter?.isFreeTier ?? false;
  AiTransferClientAdmission? get consentAdmission => switch (client) {
    final OpenRouterService service => service.consentAdmission,
    final OpenAIService service => service.consentAdmission,
    final GeminiService service => service.consentAdmission,
    final SelfHostedService service => service.consentAdmission,
    _ => null,
  };

  static Future<AudioTranscriptionRoute?> resolve(
    IdentityPinnedReader reader,
    String key,
    UnifiedModel? model,
  ) async {
    final colon = key.indexOf(':');
    if (colon <= 0 || colon == key.length - 1) return null;
    final provider = ApiProviderType.values
        .where((value) => value.name == key.substring(0, colon))
        .firstOrNull;
    // Codex's Responses transport has no audio-input mapping. Do not send a
    // text-only request and mistake its answer for a transcript.
    if (provider == null ||
        !isAudioTranscriptionEligible(
          provider: provider,
          modelId: key.substring(colon + 1),
          supportsAudio: model?.supportsAudio,
        )) {
      return null;
    }
    final modelId = key.substring(colon + 1);
    final Object? client;
    switch (provider) {
      case ApiProviderType.openRouter:
        client = await reader.readFuture(asyncOpenRouterServiceProvider);
      case ApiProviderType.openAi:
        client = await reader.readFuture(asyncOpenAIServiceProvider);
      case ApiProviderType.google:
        client = await reader.readFuture(asyncGeminiServiceProvider);
      case ApiProviderType.selfHosted:
        final slash = modelId.indexOf('/');
        if (slash <= 0 || slash == modelId.length - 1) return null;
        client = await reader.readFuture(
          selfHostedServiceProvider(modelId.substring(0, slash)),
        );
      case ApiProviderType.chatGpt:
        return null;
    }
    return client == null
        ? null
        : AudioTranscriptionRoute(provider, modelId, client);
  }

  Stream<StreamingChunk> streamMessage({
    required AiTransferConsentOperation? transferOperation,
    required bool Function() requestIsCurrent,
    required CancelToken cancelToken,
    required ChatMessage message,
    required int maxTokens,
    required String? reasoningEffort,
    required bool zdrEnabled,
  }) {
    switch (client) {
      case final OpenRouterService service:
        return service.streamMessage(
          transferPurpose: AiTransferPurpose.transcription,
          transferOperation: transferOperation,
          requestIsCurrent: requestIsCurrent,
          cancelToken: cancelToken,
          modelId: modelId,
          messages: [message],
          temperature: 0,
          maxTokens: maxTokens,
          reasoningEffort: reasoningEffort,
          zdrEnabled: zdrEnabled,
        );
      case final OpenAIService service:
        return service.streamMessage(
          transferPurpose: AiTransferPurpose.transcription,
          transferOperation: transferOperation,
          requestIsCurrent: requestIsCurrent,
          cancelToken: cancelToken,
          modelId: modelId,
          messages: [
            OpenAIChatMessage(
              role: message.role,
              content: message.toJson()['content'],
            ),
          ],
          temperature: 0,
          maxTokens: maxTokens,
          reasoningEffort: reasoningEffort,
        );
      case final GeminiService service:
        return service.streamMessage(
          transferPurpose: AiTransferPurpose.transcription,
          transferOperation: transferOperation,
          requestIsCurrent: requestIsCurrent,
          cancelToken: cancelToken,
          modelId: modelId,
          messages: [
            GeminiChatMessage(
              role: message.role,
              content: message.content,
              files: [
                for (final audio in message.audioFiles)
                  GeminiFileAttachment(
                    base64Data: audio.base64Data,
                    mimeType: switch (audio.format) {
                      'mp3' => 'audio/mpeg',
                      '3gp' => 'audio/3gpp',
                      _ => 'audio/${audio.format}',
                    },
                    fileName: 'audio.${audio.format}',
                  ),
              ],
            ),
          ],
          temperature: 0,
          maxTokens: maxTokens,
        );
      case final SelfHostedService service:
        return service.streamMessage(
          transferPurpose: AiTransferPurpose.transcription,
          transferOperation: transferOperation,
          requestIsCurrent: requestIsCurrent,
          cancelToken: cancelToken,
          modelId: modelId.substring(modelId.indexOf('/') + 1),
          messages: [message.toJson()],
          temperature: 0,
          maxTokens: maxTokens,
          reasoningEffort: reasoningEffort,
        );
      default:
        throw StateError('Unsupported transcription route');
    }
  }
}
