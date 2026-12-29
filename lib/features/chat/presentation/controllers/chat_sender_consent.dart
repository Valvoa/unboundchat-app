// SPDX-License-Identifier: MIT
part of 'chat_sender.dart';

/// Builds a content-free foreground bundle before rows, transcription, search,
/// title generation, or an agent run can start. Final clients still re-admit
/// every request; this review never substitutes for that transport fence.
extension _ChatSenderConsent on ChatSender {
  Future<bool> _reviewChatTransfers(
    AppLocalizations l10n,
    UnifiedModel model,
    List<PickedAttachment> attachments, {
    required AiTransferConsentOperation? transferOperation,
    bool recordedAudio = false,
    bool agent = false,
    bool runtimeWebSearch = false,
    int? resendUserMessageId,
    int? failedMessageId,
  }) async {
    if (!container.read(aiTransferConsentApplePlatformProvider)) return true;
    final review = reviewTransfers;
    if (review == null || !isMounted()) return false;
    final conversationId = getConversationId();
    final identity = container.read(localDataIdentityProvider);
    if (!isAiTransferOperationCurrent(container, transferOperation)) {
      showSnackBar(
        message: l10n.aiSharingReviewFailed,
        kind: SnackBarKind.error,
      );
      return false;
    }
    await container.read(helperModelSettingsProvider.notifier).waitForLoad();
    final helpers = container.read(helperModelSettingsProvider);
    final toggles = _readEntitledSendToggles();
    final selected = container.read(selectedModelProvider)?.uniqueKey;
    final settings = container.read(modelSettingsProvider);
    bool current() =>
        isMounted() &&
        isAiTransferOperationCurrent(container, transferOperation) &&
        getConversationId() == conversationId &&
        container.read(localDataIdentityProvider) == identity &&
        container.read(selectedModelProvider)?.uniqueKey == selected &&
        identical(container.read(helperModelSettingsProvider), helpers) &&
        identical(container.read(modelSettingsProvider), settings) &&
        _readEntitledSendToggles() == toggles;
    if (!current()) return false;
    try {
      final allMessages = conversationId == null
          ? <Message>[]
          : await container
                .read(messageRepositoryProvider)
                .getMessages(conversationId);
      final savedMessages = agent
          ? allMessages
          : selectChatContextMessages(
              allMessages,
              container
                  .read(modelSettingsProvider.notifier)
                  .getSettings(model.uniqueKey)
                  .contextMessageLimit,
              resendUserMessageId: resendUserMessageId,
              failedMessageId: failedMessageId,
              pendingUserMessage:
                  resendUserMessageId == null && failedMessageId == null,
              includeHistory:
                  !model.supportsImageGeneration ||
                  recordedAudio ||
                  failedMessageId != null,
            );
      final hasToolHistory = savedMessages.any(
        (item) =>
            item.role == tables.MessageRole.tool || item.toolCalls != null,
      );
      final hasMemoryHistory = savedMessages.any(
        (item) =>
            item.toolCalls != null &&
            ChatMessage.parseToolCallsJson(item.toolCalls!).any((call) {
              final function = call['function'];
              return function is Map &&
                  function['name'] is String &&
                  (function['name'] as String).startsWith('memory_');
            }),
      );
      final allAttachments = <PickedAttachment>[...attachments];
      final retainedLastTurnAttachments = <PickedAttachment>[];
      final lastUserIndex = savedMessages.lastIndexWhere(
        (message) => message.role == tables.MessageRole.user,
      );
      final retainedLastTurnIds =
          (failedMessageId == null && resendUserMessageId == null) ||
              lastUserIndex < 0
          ? <int>{}
          : savedMessages
                .skip(lastUserIndex)
                .map((message) => message.id)
                .toSet();
      if (conversationId != null) {
        final repository = container.read(attachmentRepositoryProvider);
        final saved = [
          for (final message in savedMessages)
            ...await repository.getAttachmentsForMessage(message.id),
        ];
        for (final item in saved) {
          final picked = PickedAttachment(
            path: item.filePath,
            name: item.fileName,
            size: item.fileSize,
            mimeType: item.mimeType ?? 'application/octet-stream',
            type: AttachmentType.values.byName(item.type.name),
          );
          allAttachments.add(picked);
          if (retainedLastTurnIds.contains(item.messageId)) {
            retainedLastTurnAttachments.add(picked);
          }
        }
      }
      if (!current()) return false;
      final binaryFiles = allAttachments.any(
        (item) =>
            item.isDocument &&
            !AttachmentCapabilities.shouldInlineAsText(item, model),
      );
      final currentBinaryFiles =
          [...attachments, ...retainedLastTurnAttachments].any(
            (item) =>
                item.isDocument &&
                !AttachmentCapabilities.shouldInlineAsText(item, model),
          );
      final conditionalFileRoute =
          !agent &&
          model.provider == ApiProviderType.openRouter &&
          binaryFiles &&
          !currentBinaryFiles;
      final data = <AiTransferData>{
        AiTransferData.text,
        AiTransferData.instructions,
        if (savedMessages.length +
                    (resendUserMessageId == null && failedMessageId == null
                        ? 1
                        : 0) >
                1 ||
            savedMessages.any(
              (item) => item.role == tables.MessageRole.assistant,
            ))
          AiTransferData.history,
        if (hasToolHistory) AiTransferData.toolResult,
        if (hasMemoryHistory) AiTransferData.memory,
        if (allAttachments.any((item) => item.isImage) || binaryFiles)
          AiTransferData.image,
        if (allAttachments.any((item) => item.isDocument))
          AiTransferData.document,
        if (attachments.any((item) => item.type == AttachmentType.audio))
          AiTransferData.audio,
        if (agent) ...AiTransferData.values,
      };
      final requests = <AiTransferReviewRequest>[
        AiTransferReviewRequest(
          modelKey: model.uniqueKey,
          purpose: agent ? AiTransferPurpose.agent : AiTransferPurpose.chat,
          data: data,
          binaryFiles: !agent && binaryFiles,
          condition: conditionalFileRoute
              ? AiTransferReviewCondition.earlierFilesIncluded
              : null,
          // The v2 plain-path toggle sends the web plugin with its default
          // (automatic) engine.
          webSearch: runtimeWebSearch,
          zdr: toggles.zdr,
        ),
        if (conditionalFileRoute)
          AiTransferReviewRequest(
            modelKey: model.uniqueKey,
            purpose: AiTransferPurpose.chat,
            data: data,
            webSearch: runtimeWebSearch,
            zdr: toggles.zdr,
            condition: AiTransferReviewCondition.earlierFilesOmitted,
          ),
      ];
      if (helpers.chatNamingEnabled && conversationId == null) {
        // Preserve the existing OpenRouter and explicit OpenAI reviews.
        // Following another chat route must not add a new reason to decline
        // the whole send. The title client still requires its own grant.
        final key = helpers.chatNamingModelKey;
        if ((!helpers.followsChat ||
                model.provider == ApiProviderType.openRouter) &&
            key != null &&
            (key.startsWith('openRouter:') || key.startsWith('openAi:'))) {
          requests.add(
            AiTransferReviewRequest(
              modelKey: key,
              purpose: AiTransferPurpose.title,
              optional: true,
              // Voice sends name the transcript, never the recording.
              data: const {AiTransferData.text, AiTransferData.instructions},
              zdr: toggles.zdr,
            ),
          );
        }
      }
      if ((recordedAudio || agent) && helpers.audioTranscriptionEnabled) {
        final key = helpers.audioTranscriptionModelKey;
        if (key != null) {
          requests.add(
            AiTransferReviewRequest(
              modelKey: key,
              purpose: AiTransferPurpose.transcription,
              optional: !recordedAudio,
              data: const {
                AiTransferData.text,
                AiTransferData.instructions,
                AiTransferData.audio,
              },
              zdr: toggles.zdr,
            ),
          );
        }
      }
      if (agent) {
        for (final toolModel in {model}) {
          if (toolModel.provider != ApiProviderType.openRouter) continue;
          requests.add(
            AiTransferReviewRequest(
              modelKey: toolModel.uniqueKey,
              purpose: AiTransferPurpose.search,
              optional: true,
              data: const {AiTransferData.text, AiTransferData.instructions},
              webSearch: true,
              zdr: toggles.zdr,
            ),
          );
          if (toolModel.supportsVision) {
            requests.add(
              AiTransferReviewRequest(
                modelKey: toolModel.uniqueKey,
                purpose: AiTransferPurpose.ocr,
                optional: true,
                data: const {
                  AiTransferData.text,
                  AiTransferData.instructions,
                  AiTransferData.image,
                },
                zdr: toggles.zdr,
              ),
            );
          }
          if (toolModel.supportsFiles) {
            requests.add(
              AiTransferReviewRequest(
                modelKey: toolModel.uniqueKey,
                purpose: AiTransferPurpose.ocr,
                optional: true,
                data: const {
                  AiTransferData.text,
                  AiTransferData.instructions,
                  AiTransferData.image,
                  AiTransferData.document,
                },
                binaryFiles: true,
                zdr: toggles.zdr,
              ),
            );
          }
        }
      }
      return await review(requests, current) && current();
    } catch (error) {
      reportAiTransferReviewFailure(error, 'chat_transfer_preflight');
      if (isMounted()) {
        showSnackBar(
          message: l10n.aiSharingReviewFailed,
          kind: SnackBarKind.error,
        );
      }
      return false;
    }
  }
}
