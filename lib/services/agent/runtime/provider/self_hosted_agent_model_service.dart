// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';

import '../../../api/model_server_tools.dart';
import '../../../api/openrouter/openrouter_client.dart';
import '../../../api/self_hosted_service.dart';
import '../../../api/streaming_chunk.dart';
import '../../../privacy/ai_transfer_client_admission.dart';
import '../../../privacy/ai_transfer_consent_scope.dart';
import '../../../../features/chat/domain/web_search_settings.dart';
import '../contracts/prompt_types.dart';

/// Adapts a tools-capable local endpoint to the shared agent model contract.
class SelfHostedAgentModelService implements AgentModelService {
  const SelfHostedAgentModelService(this.service);
  final SelfHostedService service;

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
    modelId: modelId.contains('/')
        ? modelId.substring(modelId.indexOf('/') + 1)
        : modelId,
    messages: messages.map((message) => message.toJson()).toList(),
    temperature: temperature,
    maxTokens: maxTokens,
    reasoningEffort: reasoningEffort,
    topP: topP,
    topK: topK,
    frequencyPenalty: frequencyPenalty,
    presencePenalty: presencePenalty,
    tools: tools,
    cancelToken: cancelToken,
  );
}
