// SPDX-License-Identifier: MIT
part of 'chat_sender.dart';

/// A replay can only replace an ordinary chat response suffix.
///
/// Rows written by agent runtime v2 pass here: the v2 resend then applies the
/// session rule (no tool ran from the turn onward) before anything changes.
bool isReplayableChatSuffix(List<Message> messages, int startIndex) {
  for (var index = startIndex; index < messages.length; index++) {
    final message = messages[index];
    if (message.role == tables.MessageRole.tool || message.toolCalls != null) {
      return false;
    }
    if (isRuntimeV2MessageRequestMetadata(message.requestMetadata)) continue;
    if (isAgentMessageRequestMetadata(message.requestMetadata)) return false;
  }
  return true;
}

/// Agent runtime v2 send, steer, resend and retry commands for [ChatSender].
///
/// Every chat whose model routes to
/// [RuntimeRoute.v2Agent] or [RuntimeRoute.v2Plain] goes through the
/// [AgentRuntimeFacade]. Hermes relay chats never reach this code, and image
/// generation models keep the legacy stream.
extension ChatSenderRuntimeV2 on ChatSender {
  /// Sends through the v2 runtime when the route calls for it.
  ///
  /// Returns null for image generation, otherwise whether the send or steer
  /// was accepted.
  Future<bool?> _routeRuntimeV2IfNeeded(
    AppLocalizations l10n,
    String content,
    List<PickedAttachment> attachments, {
    required UnifiedModel model,
    required LocalDataIdentity identity,
    required AiTransferConsentOperation? transferOperation,
    int? resendUserMessageId,
    void Function(int conversationId)? onAccepted,
  }) async {
    final conversationId = getConversationId();
    final conversation = conversationId == null
        ? null
        : await container
              .read(conversationRepositoryProvider)
              .getConversation(conversationId);
    final route = container
        .read(agentRuntimeFacadeProvider)
        .routeFor(conversation: conversation, model: model);
    container.read(agentEngagementProvider)(switch (route) {
      RuntimeRoute.v2Plain => 'chat_turn_plain',
      RuntimeRoute.v2Agent => 'chat_turn_agent',
      RuntimeRoute.hermesRelay => 'chat_turn_hermes',
      RuntimeRoute.imageGenerationLegacy => 'chat_turn_image',
    });
    if (!isRuntimeV2SendRoute(route)) {
      if (!model.supportsImageGeneration) {
        showSnackBar(message: l10n.failedToSend, kind: SnackBarKind.error);
        return false;
      }
      // Image models keep the legacy stream. A persisted web-search toggle
      // has no visible control and must not widen this send.
      container.read(webSearchEnabledProvider.notifier).state = false;
      return null;
    }
    if (resendUserMessageId != null) {
      if (conversationId == null) {
        _refuseRuntimeResend(l10n, 'new_conversation');
        return false;
      }
      return _resendRuntimeV2(
        l10n,
        content,
        conversationId: conversationId,
        userMessageId: resendUserMessageId,
        route: route,
        model: model,
        identity: identity,
        transferOperation: transferOperation,
      );
    }
    return _sendRuntimeV2(
      l10n,
      content,
      attachments,
      route: route,
      model: model,
      identity: identity,
      transferOperation: transferOperation,
      onAccepted: onAccepted,
    );
  }

  Future<({int id, bool isNew})> _ensureAgentConversation(
    AppLocalizations l10n,
    UnifiedModel model, {
    String? initialTitle,
    bool Function()? isAudioPrivate,
  }) async {
    final conversationRepo = container.read(conversationRepositoryProvider);
    final currentConversationId = getConversationId();
    if (currentConversationId != null) {
      await conversationRepo.updateLastModel(
        currentConversationId,
        model.id,
        model.provider.name,
      );
      // A pending pick belongs only to the not-yet-created chat it was made
      // in; an existing chat shows and keeps its own stored mode.
      container.read(pendingAgentAutonomyProvider.notifier).state = null;
      return (id: currentConversationId, isNew: false);
    }

    final pendingPrompt = container.read(pendingSystemPromptProvider);
    final conversation = await conversationRepo.createConversation(
      title: initialTitle ?? l10n.newChat,
      modelId: model.id,
      providerId: model.provider.name,
      projectId: getInitialProjectId?.call(),
      isAgentic: false,
    );
    // The mode and privacy picked in the new chat's composer become this
    // chat's override before the run starts, so the first run already uses
    // them.
    final pendingAutonomy = container.read(pendingAgentAutonomyProvider);
    bool privateRequired() =>
        container.read(runtimePendingPrivateChatProvider) ||
        (isAudioPrivate?.call() ?? false);
    Future<void> storeSettings({required bool private}) =>
        conversationRepo.updateAgentSettings(
          conversation.id,
          jsonEncode(
            AgentChatSettingsOverride(
              autonomy: pendingAutonomy,
              privateChat: private ? true : null,
            ).toJson(),
          ),
        );
    var pendingPrivate = privateRequired();
    if (pendingAutonomy != null || pendingPrivate) {
      await storeSettings(private: pendingPrivate);
    }
    // Private can be turned on for a voice message during the write above.
    if (isAudioPrivate != null && !pendingPrivate && privateRequired()) {
      pendingPrivate = true;
      await storeSettings(private: true);
    }
    AppLogger.instance.event(
      LogEvents.settingsSnapshotObserved,
      fields: {
        'entityKind': LogValue.token('new_chat'),
        'conversationId': LogValue.ref(LogRef.rowId(conversation.id)),
        'privateChat': LogValue.flag(pendingPrivate),
        'autonomy': LogValue.token(pendingAutonomy?.name ?? 'default'),
      },
    );
    container.read(pendingAgentAutonomyProvider.notifier).state = null;
    container.read(runtimePendingPrivateChatProvider.notifier).state = false;
    setConversationId(conversation.id);
    lifecycle.setCurrentConversation(conversation.id);
    runDetachedAction(
      event: LogEvents.analyticsEngagementMilestonePersistDegraded,
      action: () => container
          .read(engagementAnalyticsServiceProvider)
          .recordFirstConversation(),
    );

    if (pendingPrompt != null) {
      await conversationRepo.updateSystemPrompt(
        conversation.id,
        pendingPrompt.id,
      );
      container.read(pendingSystemPromptProvider.notifier).state = null;
    } else {
      // Sending needs a database snapshot, independent of UI stream delivery.
      final defaultPrompt = await container
          .read(systemPromptRepositoryProvider)
          .getDefaultPrompt();
      if (defaultPrompt != null) {
        await conversationRepo.updateSystemPrompt(
          conversation.id,
          defaultPrompt.id,
        );
      }
    }
    return (id: conversation.id, isNew: true);
  }

  Future<bool> _sendRuntimeV2(
    AppLocalizations l10n,
    String content,
    List<PickedAttachment> attachments, {
    required RuntimeRoute route,
    required UnifiedModel model,
    required LocalDataIdentity identity,
    required AiTransferConsentOperation? transferOperation,
    void Function(int conversationId)? onAccepted,
    bool allowSteer = true,
  }) async {
    final facade = container.read(agentRuntimeFacadeProvider);
    final skills =
        container.read(runtimeComposerSkillsProvider).value ??
        const <RuntimeComposerSkill>[];
    final submission = resolveRuntimeComposerSubmission(
      text: content,
      intent: container.read(runtimeComposerIntentProvider),
      knownSkills: {for (final skill in skills) skill.name},
    );
    final webSearch =
        route == RuntimeRoute.v2Plain &&
        container.read(runtimePlainWebSearchProvider);
    final activeId = getConversationId();
    if (allowSteer && activeId != null && facade.isTurnActive(activeId)) {
      if (attachments.isNotEmpty || submission.hasCommand) {
        showSnackBar(
          message: l10n.runtimeComposerSteerTextOnly,
          kind: SnackBarKind.info,
        );
        return false;
      }
      try {
        if (await facade.steer(
          conversationId: activeId,
          text: content,
          identity: identity,
          plainWebSearch: webSearch,
        )) {
          _logRuntimeSend(route, submission, 0, steer: true);
          onAccepted?.call(activeId);
          if (isMounted()) scroll.scrollToBottom(isStreaming: true);
          return true;
        }
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.agentRuntimeComposerSendFailed,
          fields: {
            'phase': LogValue.token('steer'),
            'errorRuntimeType': LogValue.errorType(error),
          },
          error: error,
          stackTrace: stackTrace,
        );
        return _failRuntimeSend(l10n);
      }
      // The turn ended between the check and the steer: send it as a turn.
      return _sendRuntimeV2(
        l10n,
        content,
        attachments,
        route: route,
        model: model,
        identity: identity,
        transferOperation: transferOperation,
        onAccepted: onAccepted,
        allowSteer: false,
      );
    }

    final unavailable = <String>[];
    final available = _filterAvailableAttachments(attachments, unavailable);
    if (unavailable.isNotEmpty) {
      _showUnavailableAttachments(l10n, unavailable);
      return false;
    }
    final images = available.where((attachment) => attachment.isImage);
    if (images.isNotEmpty && !model.supportsVision) {
      showSnackBar(
        message: l10n.fileTypeNotSupported(
          model.name,
          images.map((attachment) => attachment.name).join(', '),
        ),
        kind: SnackBarKind.warning,
      );
      return false;
    }
    if (!await _reviewChatTransfers(
      l10n,
      model,
      available,
      agent: true,
      runtimeWebSearch: webSearch,
      transferOperation: transferOperation,
    )) {
      return false;
    }
    try {
      await container
          .read(lastUsedModelProvider.notifier)
          .setLastUsedModel(model.uniqueKey);
      final conversation = await _ensureAgentConversation(l10n, model);
      final result = await facade.send(
        RuntimeSendRequest(
          conversationId: conversation.id,
          isNewConversation: conversation.isNew,
          text: submission.text,
          attachments: [
            for (final attachment in available)
              RuntimeAttachmentInput(
                sourcePath: attachment.path,
                fileName: attachment.name,
                mimeType: attachment.mimeType,
                sizeBytes: attachment.size,
                isImage: attachment.isImage,
              ),
          ],
          model: model,
          identity: identity,
          transferOperation: transferOperation,
          command: submission.command,
          preloadSkills: submission.preloadSkills,
          plainWebSearch: webSearch,
        ),
      );
      return _acceptRuntimeResult(
        l10n,
        result,
        route: route,
        submission: submission,
        attachmentCount: available.length,
        conversationId: conversation.id,
        isNewConversation: conversation.isNew,
        onAccepted: onAccepted,
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeComposerSendFailed,
        fields: {
          'phase': LogValue.token('send'),
          'errorRuntimeType': LogValue.errorType(error),
        },
        error: error,
        stackTrace: stackTrace,
      );
      return _failRuntimeSend(l10n);
    }
  }

  /// Edits or regenerates a v2 turn. Allowed only when no tool ran from that
  /// turn onward. The user row's saved photos and files are sent again; the
  /// caller's attachment list is not trusted for this.
  Future<bool> _resendRuntimeV2(
    AppLocalizations l10n,
    String content, {
    required int conversationId,
    required int userMessageId,
    required RuntimeRoute route,
    required UnifiedModel model,
    required LocalDataIdentity identity,
    required AiTransferConsentOperation? transferOperation,
  }) async {
    final facade = container.read(agentRuntimeFacadeProvider);
    if (facade.isTurnActive(conversationId)) {
      _refuseRuntimeResend(l10n, 'turn_active');
      return false;
    }
    final saved = await container
        .read(attachmentRepositoryProvider)
        .getAttachmentsForMessage(userMessageId);
    if (saved.any(
      (row) =>
          row.type != tables.AttachmentType.image &&
          row.type != tables.AttachmentType.document,
    )) {
      _refuseRuntimeResend(
        l10n,
        'attachments',
        message: l10n.messageResendUnsupportedAttachments,
      );
      return false;
    }
    final unavailable = <String>[];
    final files = _filterAvailableAttachments([
      for (final row in saved)
        PickedAttachment(
          path: row.filePath,
          name: row.fileName,
          size: row.fileSize,
          mimeType: row.mimeType ?? 'application/octet-stream',
          type: row.type == tables.AttachmentType.image
              ? AttachmentType.image
              : AttachmentType.document,
        ),
    ], unavailable);
    if (unavailable.isNotEmpty) {
      _showUnavailableAttachments(l10n, unavailable);
      return false;
    }
    final images = files.where((attachment) => attachment.isImage);
    if (images.isNotEmpty && !model.supportsVision) {
      showSnackBar(
        message: l10n.fileTypeNotSupported(
          model.name,
          images.map((attachment) => attachment.name).join(', '),
        ),
        kind: SnackBarKind.warning,
      );
      return false;
    }
    // An attachment-only turn stores a placeholder, never meant for the model.
    final text = files.isNotEmpty && isAttachmentOnlyMessageContent(content)
        ? ''
        : content;
    final rewinder = container.read(runtimeResendRewinderProvider);
    final plan = await rewinder.plan(
      conversationId: conversationId,
      userMessageId: userMessageId,
    );
    if (!plan.isAllowed) {
      _refuseRuntimeResend(
        l10n,
        plan.status.name,
        message: plan.status == RuntimeResendStatus.usedTools
            ? l10n.runtimeComposerResendUsedTools
            : null,
      );
      return false;
    }
    if (!await _reviewChatTransfers(
      l10n,
      model,
      files,
      agent: true,
      resendUserMessageId: userMessageId,
      transferOperation: transferOperation,
    )) {
      return false;
    }
    final submission = RuntimeComposerSubmission(text: text);
    try {
      final result = await facade.send(
        RuntimeSendRequest(
          conversationId: conversationId,
          isNewConversation: false,
          text: text,
          attachments: [
            for (final attachment in files)
              RuntimeAttachmentInput(
                sourcePath: attachment.path,
                fileName: attachment.name,
                mimeType: attachment.mimeType,
                sizeBytes: attachment.size,
                isImage: attachment.isImage,
              ),
          ],
          model: model,
          identity: identity,
          transferOperation: transferOperation,
          existingUserMessageId: userMessageId,
          plainWebSearch:
              route == RuntimeRoute.v2Plain &&
              container.read(runtimePlainWebSearchProvider),
        ),
      );
      final assistantId = result.assistantMessageId;
      if (result.status == RuntimeSendStatus.started && assistantId != null) {
        // Runtime admission has accepted the replacement; retire its old UI
        // suffix only now, preserving it through every startup refusal.
        final committed = await container
            .read(messageRepositoryProvider)
            .commitUserMessageResend(
              conversationId: conversationId,
              userMessageId: userMessageId,
              assistantMessageId: assistantId,
            );
        if (!committed) {
          AppLogger.instance.event(
            LogEvents.agentRuntimeComposerResendBlocked,
            fields: {'reason': LogValue.token('suffix_commit')},
          );
        }
      }
      return _acceptRuntimeResult(
        l10n,
        result,
        route: route,
        submission: submission,
        attachmentCount: files.length,
        conversationId: conversationId,
        isNewConversation: false,
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeComposerSendFailed,
        fields: {
          'phase': LogValue.token('resend'),
          'errorRuntimeType': LogValue.errorType(error),
        },
        error: error,
        stackTrace: stackTrace,
      );
      return _failRuntimeSend(l10n);
    }
  }

  /// Retries a failed answer through the v2 runtime. Returns false when the
  /// legacy retry applies.
  ///
  /// A turn that failed on a model or provider error continues from its saved
  /// session in the same row, so tool calls it already ran are neither
  /// repeated nor rolled back. Any other failed turn is regenerated, which
  /// the resend rule allows only when no tool ran.
  Future<bool> _retryRuntimeV2IfNeeded(
    AppLocalizations l10n,
    Message failed, {
    AiTransferConsentOperation? transferOperation,
  }) async {
    final isV2Row = isRuntimeV2MessageRequestMetadata(failed.requestMetadata);
    final conversationId = getConversationId();
    if (isV2Row &&
        conversationId != null &&
        await _resumeFailedRuntimeV2(
          l10n,
          failed,
          conversationId: conversationId,
          transferOperation: transferOperation,
        )) {
      return true;
    }
    final model = container.read(selectedModelProvider);
    if (model == null || conversationId == null) {
      if (!isV2Row) return false;
      _refuseRuntimeResend(l10n, 'model_unavailable');
      return true;
    }
    final conversation = await container
        .read(conversationRepositoryProvider)
        .getConversation(conversationId);
    final route = container
        .read(agentRuntimeFacadeProvider)
        .routeFor(conversation: conversation, model: model);
    if (!isRuntimeV2SendRoute(route)) return false;
    final messages = await container
        .read(messageRepositoryProvider)
        .getMessages(conversationId);
    final index = messages.indexWhere((message) => message.id == failed.id);
    final user = index < 0
        ? null
        : messages
              .take(index)
              .where((message) => message.role == tables.MessageRole.user)
              .lastOrNull;
    if (user == null) {
      _refuseRuntimeResend(l10n, 'turn_not_found');
      return true;
    }
    final clearDraft = await _captureRetryDraft(failed);
    if (await sendText(
      l10n,
      user.content,
      const [],
      resendUserMessageId: user.id,
    )) {
      clearDraft();
    }
    return true;
  }

  /// Continues [failed]'s turn when its run is the chat's resumable run.
  /// Returns false when it is not, so the caller regenerates instead.
  Future<bool> _resumeFailedRuntimeV2(
    AppLocalizations l10n,
    Message failed, {
    required int conversationId,
    required AiTransferConsentOperation? transferOperation,
  }) async {
    if (failed.status != tables.MessageStatus.failed) return false;
    final runSyncId = agentRunSyncIdFromRequestMetadata(failed.requestMetadata);
    if (runSyncId == null) return false;
    final resumable = await container
        .read(runtimeResendRewinderProvider)
        .resumableRunSyncId(conversationId);
    if (resumable != runSyncId) return false;
    final facade = container.read(agentRuntimeFacadeProvider);
    if (facade.isTurnActive(conversationId)) {
      _refuseRuntimeResend(l10n, 'turn_active');
      return true;
    }
    if (!await _reviewRuntimeResume(
      l10n,
      runSyncId,
      conversationId: conversationId,
      transferOperation: transferOperation,
    )) {
      return true;
    }
    final clearDraft = await _captureRetryDraft(failed);
    try {
      final result = await facade.resumeInterrupted(
        conversationId,
        identity: container.read(localDataIdentityProvider),
        transferOperation: transferOperation,
      );
      container.invalidate(runtimeResumableRunSyncIdProvider(conversationId));
      if (result.status == RuntimeSendStatus.started) {
        clearDraft();
        AppLogger.instance.event(
          LogEvents.agentRuntimeComposerSendOk,
          fields: {
            'route': LogValue.token('v2_resume'),
            'steer': LogValue.flag(false),
            'hasCommand': LogValue.flag(false),
            'preloadCount': LogValue.count(0),
            'attachmentCount': LogValue.count(0),
          },
        );
        if (isMounted()) scroll.scrollToBottom(isStreaming: true);
        return true;
      }
      _showRuntimeSendRefusal(l10n, result.status, hasCommand: false);
      AppLogger.instance.event(
        LogEvents.agentRuntimeComposerSendBlocked,
        fields: {
          'route': LogValue.token('v2_resume'),
          'status': LogValue.token(result.status.name),
          'hasCommand': LogValue.flag(false),
        },
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeComposerSendFailed,
        fields: {
          'phase': LogValue.token('resume'),
          'errorRuntimeType': LogValue.errorType(error),
        },
        error: error,
        stackTrace: stackTrace,
      );
      _failRuntimeSend(l10n);
    }
    return true;
  }

  /// Apple platforms review the resumed run's own model before any content
  /// leaves the device, as the activity card's Resume does.
  Future<bool> _reviewRuntimeResume(
    AppLocalizations l10n,
    String runSyncId, {
    required int conversationId,
    required AiTransferConsentOperation? transferOperation,
  }) async {
    if (!container.read(aiTransferConsentApplePlatformProvider)) return true;
    final review = reviewTransfers;
    if (review == null || !isMounted()) return false;
    final repository = container.read(agentRunRepositoryProvider);
    final run = await repository.getRunBySyncId(runSyncId);
    final metadata = run == null
        ? const <String, dynamic>{}
        : repository.decodeMetadata(run.metadata);
    final provider = metadata['modelProvider'];
    final modelId = metadata['modelId'];
    if (provider is! String || modelId is! String) {
      _failRuntimeSend(l10n);
      return false;
    }
    final identity = container.read(localDataIdentityProvider);
    return review(
      [
        AiTransferReviewRequest(
          modelKey: '$provider:$modelId',
          purpose: AiTransferPurpose.agent,
          data: Set.of(AiTransferData.values),
          zdr: metadata['zdrEnabled'] == true,
        ),
      ],
      () =>
          isMounted() &&
          getConversationId() == conversationId &&
          container.read(localDataIdentityProvider) == identity &&
          isAiTransferOperationCurrent(container, transferOperation),
    );
  }

  bool _acceptRuntimeResult(
    AppLocalizations l10n,
    RuntimeSendResult result, {
    required RuntimeRoute route,
    required RuntimeComposerSubmission submission,
    required int attachmentCount,
    required int conversationId,
    required bool isNewConversation,
    void Function(int conversationId)? onAccepted,
  }) {
    switch (result.status) {
      case RuntimeSendStatus.started:
      case RuntimeSendStatus.queuedAsSteer:
        _logRuntimeSend(
          route,
          submission,
          attachmentCount,
          steer: result.status == RuntimeSendStatus.queuedAsSteer,
        );
        // The parent may replace the composer when a new chat is announced,
        // so the composer is cleared first.
        onAccepted?.call(conversationId);
        scroll.pendingScrollToUserMessageId = result.userMessageId;
        if (isMounted()) scroll.scrollToBottom(isStreaming: true);
        runDetachedAction(
          event: LogEvents.analyticsEngagementMilestonePersistDegraded,
          action: () => container
              .read(engagementAnalyticsServiceProvider)
              .recordFirstMessage(),
        );
        _observeHandledFuture(
          container
              .read(engagementAnalyticsServiceProvider)
              .incrementMessages(),
          LogEvents.analyticsEngagementRpcDegraded,
        );
        if (isNewConversation) notifyConversationCreated(conversationId);
        return true;
      case RuntimeSendStatus.blockedBudget:
      case RuntimeSendStatus.blockedConsent:
      case RuntimeSendStatus.serviceUnavailable:
      case RuntimeSendStatus.unsupportedModel:
      case RuntimeSendStatus.persistenceFailed:
        _showRuntimeSendRefusal(
          l10n,
          result.status,
          admissionFailure: result.admissionFailure,
          hasCommand: submission.hasCommand,
        );
    }
    AppLogger.instance.event(
      LogEvents.agentRuntimeComposerSendBlocked,
      fields: {
        'route': LogValue.token(route.name),
        'status': LogValue.token(result.status.name),
        'hasCommand': LogValue.flag(submission.hasCommand),
      },
    );
    return false;
  }

  void _logRuntimeSend(
    RuntimeRoute route,
    RuntimeComposerSubmission submission,
    int attachmentCount, {
    required bool steer,
  }) {
    AppLogger.instance.event(
      LogEvents.agentRuntimeComposerSendOk,
      fields: {
        'route': LogValue.token(route.name),
        'steer': LogValue.flag(steer),
        'hasCommand': LogValue.flag(submission.command != null),
        'preloadCount': LogValue.count(submission.preloadSkills.length),
        'attachmentCount': LogValue.count(attachmentCount),
      },
    );
  }

  /// Explains why the runtime did not start a turn it was asked for.
  void _showRuntimeSendRefusal(
    AppLocalizations l10n,
    RuntimeSendStatus status, {
    AiTransferAdmissionFailure? admissionFailure,
    required bool hasCommand,
  }) {
    switch (status) {
      case RuntimeSendStatus.started:
      case RuntimeSendStatus.queuedAsSteer:
        return;
      case RuntimeSendStatus.blockedBudget:
        final budget = container.read(budgetProvider.notifier);
        showSnackBar(
          message: localizeBudgetWarning(budget.getBudgetWarning(), l10n),
          kind: SnackBarKind.warning,
        );
      case RuntimeSendStatus.blockedConsent:
        showSnackBar(
          message:
              admissionFailure ==
                  AiTransferAdmissionFailure.retentionUnavailable
              ? l10n.zeroRetentionRequestBlocked
              : l10n.aiSharingReviewFailed,
          kind: SnackBarKind.error,
        );
      case RuntimeSendStatus.serviceUnavailable:
        showSnackBar(
          message: hasCommand
              ? l10n.runtimeComposerCommandUnavailable
              : l10n.agentUnsupportedModelServiceUnavailable,
          kind: SnackBarKind.warning,
        );
      case RuntimeSendStatus.unsupportedModel:
        showSnackBar(
          message: l10n.agentUnsupportedModelTools,
          kind: SnackBarKind.warning,
        );
      case RuntimeSendStatus.persistenceFailed:
        showSnackBar(message: l10n.failedToSend, kind: SnackBarKind.error);
    }
  }

  bool _failRuntimeSend(AppLocalizations l10n) {
    showSnackBar(message: l10n.failedToSend, kind: SnackBarKind.error);
    return false;
  }

  void _refuseRuntimeResend(
    AppLocalizations l10n,
    String reason, {
    String? message,
  }) {
    AppLogger.instance.event(
      LogEvents.agentRuntimeComposerResendBlocked,
      fields: {'reason': LogValue.token(reason)},
    );
    showSnackBar(
      message: message ?? l10n.messageResendUnavailable,
      kind: SnackBarKind.warning,
    );
  }
}
