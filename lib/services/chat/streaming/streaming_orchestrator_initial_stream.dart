// SPDX-License-Identifier: MIT
part of 'streaming_orchestrator.dart';

extension StreamingOrchestratorInitialStream on StreamingOrchestrator {
  /// Build the initial stream for a session's first call. Provider
  /// dispatch plus the one-shot setup logging (ZDR, web search, free
  /// tier). On unavailable services, returns null after writing
  /// `session.error`.
  Future<({Stream<StreamingChunk> stream, bool isFreeTier})?>
  createInitialStream({
    required StreamingSession session,
    required UnifiedModel model,
    required List<ChatMessage> messages,
    required ModelSettings modelSettings,
    required bool webSearchEnabled,
    required List<Map<String, dynamic>>? tools,
  }) async {
    _requireRetentionRecipient(enabled: session.zdrEnabled, model: model);
    if (model.provider == ApiProviderType.openRouter) {
      final service = await session.readOnly(
        () => _ref.read(asyncOpenRouterServiceProvider.future),
      );
      if (service == null) {
        final availability = await session.readOnly(
          () => _ref.read(freeTierOpenRouterServiceProvider.future),
        );
        session.startFailure =
            availability.availability == FreeTierAvailability.exhausted
            ? StreamingStartFailure.freeTierExhausted
            : StreamingStartFailure.freeTierUnavailable;
        _logger.event(
          LogEvents.chatCredentialBlocked,
          fields: {'provider': LogValue.name(ApiProviderType.openRouter)},
        );
        session.error = session.startFailure!.name;
        return null;
      }

      _requireRetentionRecipient(
        enabled: session.zdrEnabled,
        model: model,
        freeTier: service.isFreeTier,
      );
      final isFreeTier = await session.readOnly(
        () => _ref.read(isFreeTierModeProvider.future),
      );

      final zdrEnabled = session.zdrEnabled;
      if (zdrEnabled) {
        _logger.event(
          LogEvents.chatPrivacyModeObserved,
          fields: {
            'zdrEnabled': LogValue.flag(true),
            'provider': LogValue.name(ApiProviderType.openRouter),
          },
        );
      }

      final webSearchSettings = _ref.read(webSearchSettingsProvider);
      if (webSearchEnabled) {
        _logger.event(
          LogEvents.chatWebSearchRequestObserved,
          fields: {
            'engine': LogValue.token(
              webSearchSettings.engineOverride ?? 'auto',
            ),
            'contextSize': LogValue.token(webSearchSettings.searchContextSize),
          },
        );
      }

      if (!await _preparePaidDispatch(session, isFreeTier: isFreeTier)) {
        return null;
      }
      session.chatClient = service;
      return (
        stream: service.streamMessage(
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: session.transferOperation,
          requestIsCurrent: session.requestIsCurrent,
          modelId: model.id,
          messages: messages,
          temperature: modelSettings.temperature,
          maxTokens: modelSettings.maxTokens,
          reasoningEffort: modelSettings.reasoningEffort,
          topP: modelSettings.topP,
          topK: modelSettings.topK,
          minP: modelSettings.minP,
          topA: modelSettings.topA,
          frequencyPenalty: modelSettings.frequencyPenalty,
          presencePenalty: modelSettings.presencePenalty,
          repetitionPenalty: modelSettings.repetitionPenalty,
          seed: modelSettings.seed,
          stopSequences: modelSettings.stopSequences,
          supportsImageGeneration: model.supportsImageGeneration,
          zdrEnabled: zdrEnabled,
          webSearchEnabled: webSearchEnabled,
          webSearchSettings: webSearchSettings,
          tools: tools,
          cancelToken: session.beginProviderRequest(),
        ),
        isFreeTier: isFreeTier,
      );
    } else if (model.provider == ApiProviderType.chatGpt) {
      final service = await session.readOnly(
        () => _ref.read(asyncCodexServiceProvider.future),
      );
      if (service == null) {
        session.startFailure = StreamingStartFailure.credentialMissing;
        session.error = 'Sign in to ChatGPT first';
        return null;
      }
      session.chatClient = service;
      return (
        stream: service.streamMessage(
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: session.transferOperation,
          requestIsCurrent: session.requestIsCurrent,
          modelId: model.id,
          messages: messages,
          tools: tools,
          webSearchEnabled: webSearchEnabled,
          reasoningEffort: modelSettings.reasoningEffort,
          cancelToken: session.beginProviderRequest(),
        ),
        isFreeTier: false,
      );
    } else if (model.provider == ApiProviderType.openAi) {
      final service = await session.readOnly(
        () => _ref.read(asyncOpenAIServiceProvider.future),
      );
      if (service == null) {
        _logger.event(
          LogEvents.chatCredentialBlocked,
          fields: {'provider': LogValue.name(ApiProviderType.openAi)},
        );
        session.startFailure = StreamingStartFailure.credentialMissing;
        session.error = 'OpenAI API key not configured';
        return null;
      }
      final openAIMessages = ProviderMessageConverter.toOpenAI(messages);
      if (!await _preparePaidDispatch(session)) return null;
      session.chatClient = service;
      return (
        stream: service.streamMessage(
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: session.transferOperation,
          requestIsCurrent: session.requestIsCurrent,
          modelId: model.id,
          messages: openAIMessages,
          temperature: modelSettings.temperature,
          maxTokens: modelSettings.maxTokens,
          reasoningEffort: modelSettings.reasoningEffort,
          cancelToken: session.beginProviderRequest(),
        ),
        isFreeTier: false,
      );
    } else if (model.provider == ApiProviderType.google) {
      final service = await session.readOnly(
        () => _ref.read(asyncGeminiServiceProvider.future),
      );
      if (service == null) {
        _logger.event(
          LogEvents.chatCredentialBlocked,
          fields: {'provider': LogValue.name(ApiProviderType.google)},
        );
        session.startFailure = StreamingStartFailure.credentialMissing;
        session.error = 'Google API key not configured';
        return null;
      }

      String? systemPrompt;
      final chatMessages = <GeminiChatMessage>[];
      for (final m in messages) {
        if (m.role == 'system') {
          systemPrompt = m.content;
        } else {
          final geminiRole = m.role == 'assistant' ? 'model' : m.role;
          chatMessages.add(
            GeminiChatMessage(
              role: geminiRole,
              sourceData: m.sourceData,
              content: m.content,
              images: m.images
                  .map(
                    (img) => GeminiImageAttachment(
                      base64Data: img.base64Data,
                      mimeType: img.mimeType,
                    ),
                  )
                  .toList(),
              files: m.files
                  .map(
                    (f) => GeminiFileAttachment(
                      base64Data: f.base64Data,
                      mimeType: f.mimeType,
                      fileName: f.fileName,
                    ),
                  )
                  .toList(),
            ),
          );
        }
      }

      if (!await _preparePaidDispatch(session)) return null;
      session.chatClient = service;
      return (
        stream: _withGeminiFailover(
          session: session,
          model: model,
          messages: messages,
          modelSettings: modelSettings,
          primary: service.streamMessage(
            transferPurpose: AiTransferPurpose.chat,
            transferOperation: session.transferOperation,
            requestIsCurrent: session.requestIsCurrent,
            modelId: model.id,
            messages: chatMessages,
            systemPrompt: systemPrompt,
            temperature: modelSettings.temperature,
            maxTokens: modelSettings.maxTokens,
            cancelToken: session.beginProviderRequest(),
          ),
        ),
        isFreeTier: false,
      );
    } else if (model.provider == ApiProviderType.selfHosted) {
      final slashIndex = model.id.indexOf('/');
      if (slashIndex == -1) {
        _logger.event(
          LogEvents.chatProviderDispatchBlocked,
          fields: {
            'phase': LogValue.token('model_id_invalid'),
            'provider': LogValue.name(ApiProviderType.selfHosted),
            'modelId': LogValue.token(model.id),
          },
        );
        session.startFailure = StreamingStartFailure.providerUnavailable;
        session.error = 'Invalid self-hosted model ID';
        return null;
      }
      final endpointId = model.id.substring(0, slashIndex);
      final actualModelId = model.id.substring(slashIndex + 1);

      final service = await session.readOnly(
        () => _ref.read(selfHostedServiceProvider(endpointId).future),
      );
      if (service == null) {
        _logger.event(
          LogEvents.chatProviderDispatchBlocked,
          fields: {
            'phase': LogValue.token('endpoint_unavailable'),
            'provider': LogValue.name(ApiProviderType.selfHosted),
            'endpointId': LogValue.ref(LogRef.uuid(endpointId)),
          },
        );
        session.startFailure = StreamingStartFailure.providerUnavailable;
        session.error = 'Self-hosted endpoint not available';
        return null;
      }

      final selfHostedMessages = ProviderMessageConverter.toSelfHosted(
        messages,
      );

      if (!await _preparePaidDispatch(session)) return null;
      session.chatClient = service;
      return (
        stream: service.streamMessage(
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: session.transferOperation,
          requestIsCurrent: session.requestIsCurrent,
          modelId: actualModelId,
          messages: selfHostedMessages,
          sourceData: {for (final message in messages) ...message.sourceData},
          temperature: modelSettings.temperature,
          maxTokens: modelSettings.maxTokens,
          reasoningEffort: modelSettings.reasoningEffort,
          topP: modelSettings.topP,
          topK: modelSettings.topK,
          frequencyPenalty: modelSettings.frequencyPenalty,
          presencePenalty: modelSettings.presencePenalty,
          tools: tools,
          cancelToken: session.beginProviderRequest(),
        ),
        isFreeTier: false,
      );
    }

    _logger.event(
      LogEvents.chatProviderDispatchBlocked,
      fields: {'provider': LogValue.name(model.provider)},
    );
    session.startFailure = StreamingStartFailure.unknown;
    session.error = 'Unknown provider: ${model.provider}';
    return null;
  }
}
