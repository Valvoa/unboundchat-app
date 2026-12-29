// SPDX-License-Identifier: MIT
part of 'chat_sender.dart';

extension _ChatSenderAudio on ChatSender {
  Future<void> _sendAudio(
    AppLocalizations l10n,
    String audioPath,
    List<PickedAttachment> attachments, {
    required void Function(int conversationId) onHandoff,
    String content = '',
    PickedAttachment? attachedAudio,
  }) async {
    AppLogger.instance.event(
      LogEvents.chatAudioSendObserved,
      fields: {
        'phase': LogValue.token('caption_admitted'),
        'captionCharCount': LogValue.count(content.runes.length),
        'recorded': LogValue.flag(attachedAudio == null),
      },
    );
    final capturedIdentity = container.read(localDataIdentityProvider);
    final reader = container.read(
      identityPinnedReaderProvider(capturedIdentity),
    );
    final admissionBarrier = reader.read(localDataWorkAdmissionBarrierProvider);
    final admissionGeneration = admissionBarrier.graphGeneration;
    bool ownerIsCurrent() =>
        reader.isCurrent &&
        admissionBarrier.isCurrentGeneration(
          capturedIdentity,
          admissionGeneration,
        );
    void requireOwner() {
      reader.read(localDataIdentityProvider);
      admissionBarrier.requireGeneration(capturedIdentity, admissionGeneration);
    }

    final attachmentRepo = reader.read(attachmentRepositoryProvider);
    final analytics = reader.read(engagementAnalyticsServiceProvider);
    final transferOperation = tryCaptureAiTransferOperation(
      container,
      expectedIdentity: capturedIdentity,
    );
    try {
      requireOwner();
      admissionBarrier.acquire(capturedIdentity).release();
    } on LocalDataWorkAdmissionException {
      showSnackBar(message: l10n.aiResponseFailed, kind: SnackBarKind.error);
      return;
    }
    if (await _isCurrentHermesConversation()) {
      showSnackBar(
        message: l10n.audioTranscriptionNotAvailable,
        kind: SnackBarKind.error,
      );
      return;
    }
    AppLogger.instance.event(
      LogEvents.chatAudioSendTrace,
      fields: {
        'phase': LogValue.token('invoked'),
        'attachmentCount': LogValue.count(attachments.length),
      },
    );
    final selectedModel = reader.read(selectedModelProvider);
    if (selectedModel == null) {
      AppLogger.instance.event(
        LogEvents.chatAudioSendBlocked,
        fields: {'phase': LogValue.token('model_selection')},
      );
      showSnackBar(message: l10n.pleaseSelectModelFirst);
      return;
    }
    try {
      await _ensureBudgetAdmission(l10n);
    } on BudgetExceededException catch (error) {
      showSnackBar(message: error.message, kind: SnackBarKind.warning);
      return;
    }

    // Read the saved helper before deciding whether audio is available.
    await reader.read(helperModelSettingsProvider.notifier).waitForLoad();
    final helperSettings = reader.read(helperModelSettingsProvider);
    final hasTranscriptionHelper =
        helperSettings.audioTranscriptionEnabled &&
        helperSettings.audioTranscriptionModelKey != null;

    if (!selectedModel.supportsAudio && !hasTranscriptionHelper) {
      AppLogger.instance.event(
        LogEvents.chatAudioSendBlocked,
        fields: {
          'phase': LogValue.token('capability_check'),
          'modelId': LogValue.token(selectedModel.id),
          'supportsAudio': LogValue.flag(selectedModel.supportsAudio),
          'hasTranscriptionHelper': LogValue.flag(hasTranscriptionHelper),
        },
      );
      showSnackBar(
        message: l10n.audioTranscriptionNotAvailable,
        kind: SnackBarKind.error,
      );
      return;
    }

    final conversationRepo = reader.read(conversationRepositoryProvider);
    final currentConversationId = getConversationId();
    final currentConversation = currentConversationId == null
        ? null
        : await conversationRepo.getConversation(currentConversationId);
    final audioRoute = reader
        .read(agentRuntimeFacadeProvider)
        .routeFor(conversation: currentConversation, model: selectedModel);
    reader.read(agentEngagementProvider)(switch (audioRoute) {
      RuntimeRoute.v2Plain => 'chat_turn_plain',
      RuntimeRoute.v2Agent => 'chat_turn_agent',
      RuntimeRoute.hermesRelay => 'chat_turn_hermes',
      RuntimeRoute.imageGenerationLegacy => 'chat_turn_image',
    });
    final sendZdr = _readEntitledSendToggles().zdr;
    final plainWebSearch =
        audioRoute == RuntimeRoute.v2Plain &&
        reader.read(runtimePlainWebSearchProvider);

    if (!await _reviewChatTransfers(
      l10n,
      selectedModel,
      [?attachedAudio, ...attachments],
      recordedAudio: true,
      agent: true,
      runtimeWebSearch: plainWebSearch,
      transferOperation: transferOperation,
    )) {
      return;
    }

    AppLogger.instance.event(
      LogEvents.chatAudioSendTrace,
      fields: {
        'phase': LogValue.token('model_selected'),
        'plainWebSearch': LogValue.flag(plainWebSearch),
        'modelId': LogValue.token(selectedModel.id),
      },
    );

    final messageRepo = reader.read(messageRepositoryProvider);

    // Read and encode audio file
    final audioFile = File(audioPath);
    if (!await audioFile.exists()) {
      AppLogger.instance.event(
        LogEvents.chatAudioSendBlocked,
        fields: {'phase': LogValue.token('audio_file_missing')},
      );
      return;
    }

    final primaryDurationLimit = attachedAudio == null
        ? FilePickerService.maxAudioDuration
        : FilePickerService.maxAttachedAudioDuration;
    final fileSize = await audioFile.length();
    if (fileSize > FilePickerService.maxDocumentSize) {
      showSnackBar(
        message: l10n.audioAttachmentLimitExceeded(
          primaryDurationLimit.inSeconds,
          FilePickerService.maxDocumentSize ~/ (1024 * 1024),
        ),
        kind: SnackBarKind.error,
      );
      return;
    }
    AppLogger.instance.event(
      LogEvents.chatAudioSendTrace,
      fields: {
        'phase': LogValue.token('audio_file_read'),
        'byteCount': LogValue.count(fileSize),
      },
    );
    final audioBytes = await FilePickerService.readAudioBytes(audioPath);
    if (audioBytes.length > FilePickerService.maxDocumentSize) {
      showSnackBar(
        message: l10n.audioAttachmentLimitExceeded(
          primaryDurationLimit.inSeconds,
          FilePickerService.maxDocumentSize ~/ (1024 * 1024),
        ),
        kind: SnackBarKind.error,
      );
      return;
    }
    final recordedFormat = audioPath.split('.').last.toLowerCase();
    if (attachedAudio == null &&
        !_attachmentEncoder.hasSpeech(audioBytes, recordedFormat)) {
      showSnackBar(message: l10n.noSpeechDetected, kind: SnackBarKind.warning);
      return;
    }
    if (attachedAudio != null) {
      final duration = await FilePickerService.audioDuration(
        audioBytes,
        attachedAudio.mimeType,
      );
      if (duration == null) {
        showSnackBar(
          message: l10n.fileTypeNotSupported(
            selectedModel.name,
            attachedAudio.name,
          ),
          kind: SnackBarKind.error,
        );
        return;
      }
      if (duration > primaryDurationLimit) {
        AppLogger.instance.event(
          LogEvents.chatAudioSendBlocked,
          fields: {
            'phase': LogValue.token('duration_limit'),
            'durationSeconds': LogValue.count(duration.inSeconds),
            'limitSeconds': LogValue.count(primaryDurationLimit.inSeconds),
            'errorCode': LogValue.errorCode(
              AppErrorCode.attachmentMetadataInvalid,
            ),
            'errorRuntimeType': LogValue.errorType(
              ArgumentError('audio_duration_limit'),
            ),
          },
        );
        showSnackBar(
          message: l10n.audioAttachmentLimitExceeded(
            primaryDurationLimit.inSeconds,
            FilePickerService.maxDocumentSize ~/ (1024 * 1024),
          ),
          kind: SnackBarKind.error,
        );
        return;
      }
    }
    final additionalAudio = [
      for (final item in attachments.where(
        (item) => item.type == AttachmentType.audio,
      ))
        (attachment: item, file: File(item.path)),
    ];
    var totalAudioBytes = fileSize;
    for (final item in additionalAudio) {
      totalAudioBytes += await item.file.length();
      if (totalAudioBytes > FilePickerService.maxDocumentSize) {
        showSnackBar(
          message: l10n.audioAttachmentLimitExceeded(
            FilePickerService.maxAttachedAudioDuration.inSeconds,
            FilePickerService.maxDocumentSize ~/ (1024 * 1024),
          ),
          kind: SnackBarKind.error,
        );
        return;
      }
    }
    final additionalAudioInputs = [
      for (final item in additionalAudio)
        (
          attachment: item.attachment,
          bytes: await FilePickerService.readAudioBytes(item.file.path),
        ),
    ];
    final actualAudioBytes = additionalAudioInputs.fold<int>(
      audioBytes.length,
      (size, input) => size + input.bytes.length,
    );
    if (actualAudioBytes > FilePickerService.maxDocumentSize) {
      showSnackBar(
        message: l10n.audioAttachmentLimitExceeded(
          FilePickerService.maxAttachedAudioDuration.inSeconds,
          FilePickerService.maxDocumentSize ~/ (1024 * 1024),
        ),
        kind: SnackBarKind.error,
      );
      return;
    }
    for (final input in additionalAudioInputs) {
      if (FilePickerService.audioFormat(
            input.attachment.path,
            input.attachment.mimeType,
          ) ==
          null) {
        showSnackBar(
          message: l10n.fileTypeNotSupported(
            selectedModel.name,
            input.attachment.name,
          ),
          kind: SnackBarKind.error,
        );
        return;
      }
      final duration = await FilePickerService.audioDuration(
        input.bytes,
        input.attachment.mimeType,
      );
      if (duration == null ||
          duration > FilePickerService.maxAttachedAudioDuration) {
        showSnackBar(
          message: l10n.audioAttachmentLimitExceeded(
            FilePickerService.maxAttachedAudioDuration.inSeconds,
            FilePickerService.maxDocumentSize ~/ (1024 * 1024),
          ),
          kind: SnackBarKind.error,
        );
        return;
      }
    }
    final base64Audio = base64Encode(audioBytes);
    AppLogger.instance.event(
      LogEvents.chatAudioSendTrace,
      fields: {
        'phase': LogValue.token('audio_encoded'),
        'byteCount': LogValue.count(base64Audio.length),
      },
    );

    // Determine audio format from file extension
    // New captures use WAV; retain M4A mapping for older attachments.
    final audioExtension = audioPath.split('.').last.toLowerCase();
    final audioMimeType =
        attachedAudio?.mimeType ??
        (audioExtension == 'm4a' ? 'audio/mp4' : 'audio/$audioExtension');
    final audioFormat = FilePickerService.audioFormat(audioPath, audioMimeType);
    if (audioFormat == null) {
      showSnackBar(
        message: l10n.fileTypeNotSupported(
          selectedModel.name,
          attachedAudio?.name ?? audioPath.split('/').last,
        ),
        kind: SnackBarKind.error,
      );
      return;
    }
    AppLogger.instance.event(
      LogEvents.chatAudioSendTrace,
      fields: {
        'phase': LogValue.token('audio_format'),
        'format': LogValue.token(audioFormat),
        'mimeType': LogValue.token(audioMimeType),
      },
    );

    final budgetAdmission = await reader
        .read(budgetProvider.notifier)
        .reserveGenerationAdmission(
          identity: capturedIdentity,
          provider: selectedModel.provider,
          modelId: selectedModel.id,
        );
    if (budgetAdmission == null) {
      final budget = reader.read(budgetProvider.notifier);
      showSnackBar(
        message: localizeBudgetWarning(budget.getBudgetWarning(), l10n),
        kind: SnackBarKind.warning,
      );
      return;
    }
    var admissionTransferred = false;
    try {
      // Save as last used model only after this request owns its admission.
      await reader
          .read(lastUsedModelProvider.notifier)
          .setLastUsedModel(selectedModel.uniqueKey);

      // Note: We no longer create AudioAttachment for API - only the transcription
      // text is sent. The audio file is stored locally for playback only.

      // Apply the same first-turn settings as text before the durable handoff.
      final initialized = await _ensureAgentConversation(
        l10n,
        selectedModel,
        initialTitle: 'New Chat',
        isAudioPrivate: () => [
          audioPath,
          for (final item in attachments) item.path,
        ].any(_privateAudioPaths.contains),
      );
      final conversationId = initialized.id;
      final isNewConversation = initialized.isNew;

      final streamingController = reader.read(
        chatStreamingControllerProvider.notifier,
      );

      int? pendingMessageId;
      final copyOperationId = const Uuid().v4();
      late final ({Message message, String path}) handoff;
      try {
        handoff = await reader.read(databaseProvider).transaction(() async {
          // Create user message for the voice recording
          AppLogger.instance.event(
            LogEvents.chatAudioSendTrace,
            fields: {
              'phase': LogValue.token('user_message_create'),
              'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
            },
          );
          final userMessage = await messageRepo.createMessage(
            conversationId: conversationId,
            content: content.isEmpty ? '[Voice message]' : content,
            role: tables.MessageRole.user,
            status: tables.MessageStatus.sent,
            tokenCount: 100, // Estimate for audio
          );
          if (userMessage == null) {
            AppLogger.instance.event(
              LogEvents.chatMessagePersistenceBlocked,
              fields: {
                'phase': LogValue.token('audio_user_message'),
                'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
              },
            );
            throw StateError('Voice handoff parent no longer exists');
          }
          pendingMessageId = userMessage.id;
          AppLogger.instance.event(
            LogEvents.chatAudioSendTrace,
            fields: {
              'phase': LogValue.token('user_message_created'),
              'messageId': LogValue.ref(LogRef.rowId(userMessage.id)),
            },
          );

          // Save audio file as attachment
          AppLogger.instance.event(
            LogEvents.chatAudioSendTrace,
            fields: {'phase': LogValue.token('audio_copy_started')},
          );
          final permanentPath = attachedAudio == null
              ? await filePicker.copyAudioToAppStorage(
                  audioPath,
                  userMessage.id,
                  copyOperationId: copyOperationId,
                )
              : await filePicker.copyToAppStorage(
                  attachedAudio,
                  userMessage.id,
                  copyOperationId: copyOperationId,
                );
          AppLogger.instance.event(
            LogEvents.chatAudioSendTrace,
            fields: {'phase': LogValue.token('audio_copy_ok')},
          );

          // Verify the permanent file exists
          final permanentFile = File(permanentPath);
          final permanentExists = await permanentFile.exists();
          final permanentSize = permanentExists
              ? await permanentFile.length()
              : 0;
          AppLogger.instance.event(
            LogEvents.chatAudioSendTrace,
            fields: {
              'phase': LogValue.token('audio_copy_verified'),
              'exists': LogValue.flag(permanentExists),
              'byteCount': LogValue.count(permanentSize),
            },
          );

          if (!permanentExists || permanentSize != audioBytes.length) {
            throw StateError('Voice handoff copy verification failed');
          }
          await attachmentRepo.createAttachment(
            messageId: userMessage.id,
            filePath: permanentPath,
            fileName:
                attachedAudio?.name ??
                'voice_${DateTime.now().millisecondsSinceEpoch}.$audioExtension',
            type: tables.AttachmentType.audio,
            fileSize: audioBytes.length,
            mimeType: audioMimeType,
          );
          AppLogger.instance.event(
            LogEvents.chatAudioSendTrace,
            fields: {'phase': LogValue.token('audio_attachment_persisted')},
          );

          // Save additional attachments (images/documents) if any
          for (final attachment in attachments) {
            final attachmentPermanentPath = await filePicker.copyToAppStorage(
              attachment,
              userMessage.id,
              copyOperationId: copyOperationId,
            );

            final copied = File(attachmentPermanentPath);
            if (!await copied.exists() ||
                await copied.length() != await File(attachment.path).length()) {
              throw StateError('Voice attachment copy verification failed');
            }
            await attachmentRepo.createAttachment(
              messageId: userMessage.id,
              filePath: attachmentPermanentPath,
              fileName: attachment.name,
              type: tables.AttachmentType.values.byName(attachment.type.name),
              fileSize: attachment.size,
              mimeType: attachment.mimeType,
            );
            AppLogger.instance.event(
              LogEvents.chatAudioSendTrace,
              fields: {
                'phase': LogValue.token('additional_attachment_persisted'),
                'kind': LogValue.name(attachment.type),
                'byteCount': LogValue.count(attachment.size),
              },
            );
          }

          return (message: userMessage, path: permanentPath);
        });
      } catch (error, stackTrace) {
        final id = pendingMessageId;
        // Drift awaits rollback before surfacing ordinary transaction failures.
        // Failed rollback leaves ownership uncertain: retain copies that might
        // still be referenced rather than deleting potentially committed data.
        if (error is CouldNotRollBackException) {
          AppLogger.instance.event(
            LogEvents.chatAttachmentSaveFailed,
            fields: {'phase': LogValue.token('voice_rollback_uncertain')},
          );
        } else if (id != null) {
          try {
            await filePicker.deleteMessageAttachments(
              id,
              copyOperationId: copyOperationId,
            );
          } catch (cleanupError, cleanupStack) {
            AppLogger.instance.event(
              LogEvents.chatAttachmentSaveFailed,
              fields: {'phase': LogValue.token('voice_handoff_cleanup')},
              error: cleanupError,
              stackTrace: cleanupStack,
            );
          }
        }
        Error.throwWithStackTrace(error, stackTrace);
      }
      final userMessage = handoff.message;
      final permanentPath = handoff.path;
      requireOwner();
      AppLogger.instance.event(
        LogEvents.chatAudioSendStarted,
        fields: {
          'phase': LogValue.token('durable_handoff'),
          'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
          'messageId': LogValue.ref(LogRef.rowId(userMessage.id)),
        },
      );
      onHandoff(conversationId);
      // The composer may disappear as soon as durable acceptance is reported.
      if (isMounted()) {
        scroll.pendingScrollToUserMessageId = userMessage.id;
        scroll.scrollToBottom(
          isStreaming: reader.read(chatStreamingControllerProvider).isStreaming,
        );
      }

      // Track engagement analytics (first message milestone + daily count)
      runDetachedAction(
        event: LogEvents.analyticsEngagementMilestonePersistDegraded,
        action: () => analytics.recordFirstMessage(),
      );
      _observeHandledFuture(
        analytics.incrementMessages(),
        LogEvents.analyticsEngagementRpcDegraded,
      );
      // Track voice input feature usage
      _observeHandledFuture(
        analytics.recordFeature('voice_input'),
        LogEvents.analyticsEngagementRpcDegraded,
      );

      // Invalidate attachments provider to refresh UI
      container.invalidate(messageAttachmentsProvider(userMessage.id));
      AppLogger.instance.event(
        LogEvents.chatAudioSendTrace,
        fields: {
          'phase': LogValue.token('attachment_provider_invalidated'),
          'messageId': LogValue.ref(LogRef.rowId(userMessage.id)),
        },
      );

      // Transcribe the voice message for better UX:
      // - Shows transcription text below voice bubble
      // - Enables web search to work correctly with voice messages
      // - Provides text for title generation
      void setTranscriptionState(TranscriptionState state) {
        if (!ownerIsCurrent()) return;
        reader.read(transcriptionStateProvider(conversationId).notifier).state =
            state;
      }

      String transcription = '';
      {
        // Transcription follows the account lifetime across widget navigation.
        setTranscriptionState(TranscriptionState.transcribing);

        try {
          AppLogger.instance.event(
            LogEvents.chatAudioSendTrace,
            fields: {'phase': LogValue.token('transcription_started')},
          );
          final transcripts = <String>[];
          final first = await _attachmentEncoder.transcribeAudio(
            audioBytes,
            audioFormat,
            transferOperation: transferOperation,
            parentAdmission: budgetAdmission,
            expectedIdentity: capturedIdentity,
            ownerIsCurrent: ownerIsCurrent,
            validateRecordedSpeech: attachedAudio == null,
          );
          if (first?.isNotEmpty == true) transcripts.add(first!);
          for (final input in additionalAudioInputs) {
            final format = FilePickerService.audioFormat(
              input.attachment.path,
              input.attachment.mimeType,
            );
            if (format == null) continue;
            final result = await _attachmentEncoder.transcribeAudio(
              input.bytes,
              format,
              transferOperation: transferOperation,
              parentAdmission: budgetAdmission,
              expectedIdentity: capturedIdentity,
              ownerIsCurrent: ownerIsCurrent,
              validateRecordedSpeech: false,
            );
            if (result?.isNotEmpty == true) transcripts.add(result!);
          }
          final transcriptionResult =
              transcripts.length == 1 + additionalAudioInputs.length
              ? transcripts.join('\n\n')
              : null;
          if (transcriptionResult != null &&
              transcriptionResult.isNotEmpty &&
              (attachedAudio != null ||
                  _attachmentEncoder.hasSpeech(audioBytes, audioFormat))) {
            transcription = transcriptionResult;
            AppLogger.instance.event(
              LogEvents.chatTranscriptionOk,
              fields: {'charCount': LogValue.count(transcription.length)},
            );

            requireOwner();
            // Update message content with transcription (replaces placeholder)
            await messageRepo.updateContent(
              userMessage.id,
              [
                content,
                transcription,
              ].where((text) => text.trim().isNotEmpty).join('\n\n'),
            );
            AppLogger.instance.event(
              LogEvents.chatAudioSendTrace,
              fields: {'phase': LogValue.token('transcription_persisted')},
            );

            // Force UI refresh to show transcription below voice bubble
            container.invalidate(messagesProvider(conversationId));

            // Mark transcription as completed
            setTranscriptionState(TranscriptionState.completed);
          } else {
            AppLogger.instance.event(
              LogEvents.chatTranscriptionDegraded,
              fields: {'phase': LogValue.token('empty_result')},
            );
            setTranscriptionState(TranscriptionState.failed);
          }
        } on TimeoutException {
          // A deadline gives no answer about the provider's final outcome.
          setTranscriptionState(TranscriptionState.idle);
          await _markVoiceNotSent(
            reader,
            userMessage.id,
            VoiceSendFailure.transcriptionFailed,
            ownerIsCurrent: ownerIsCurrent,
          );
          if (isMounted()) {
            showSnackBar(
              message: l10n.voiceNotSentSnack,
              kind: SnackBarKind.warning,
            );
            streamingController.reset();
          }
          return;
        } on AudioNoSpeechException {
          AppLogger.instance.event(
            LogEvents.chatTranscriptionDegraded,
            fields: {'phase': LogValue.token('no_speech')},
          );
          setTranscriptionState(TranscriptionState.idle);
          await _markVoiceNotSent(
            reader,
            userMessage.id,
            VoiceSendFailure.noSpeech,
            ownerIsCurrent: ownerIsCurrent,
          );
          if (isMounted()) {
            showSnackBar(
              message: l10n.noSpeechDetected,
              kind: SnackBarKind.warning,
            );
            streamingController.reset();
          }
          return;
        } catch (e) {
          AppLogger.instance.event(
            LogEvents.chatTranscriptionDegraded,
            fields: {'phase': LogValue.token('helper_failure')},
            error: e,
          );
          setTranscriptionState(TranscriptionState.failed);
          // Keep the saved audio for playback; the empty transcript below
          // marks the row not sent.
        } finally {
          // Reset transcription state after a short delay so UI can show completion
          Future.delayed(const Duration(milliseconds: 500), () {
            if (!ownerIsCurrent()) return;
            setTranscriptionState(TranscriptionState.idle);
          });
        }
      }
      if (transcription.isEmpty || transcription == '[Voice message]') {
        AppLogger.instance.event(
          LogEvents.chatAudioSendBlocked,
          fields: {'phase': LogValue.token('transcription_unavailable')},
        );
        await _markVoiceNotSent(
          reader,
          userMessage.id,
          VoiceSendFailure.transcriptionFailed,
          ownerIsCurrent: ownerIsCurrent,
        );
        if (isMounted()) {
          showSnackBar(
            message: l10n.voiceNotSentSnack,
            kind: SnackBarKind.warning,
          );
          streamingController.reset();
        }
        return;
      }

      requireOwner();
      final messageText = [
        content,
        transcription,
      ].where((part) => part.trim().isNotEmpty).join('\n\n');
      if (messageText.isNotEmpty) {
        await messageRepo.updateContent(userMessage.id, messageText);
      }
      final runtimeConversation = await conversationRepo.getConversation(
        conversationId,
      );
      final runtimeFacade = reader.read(agentRuntimeFacadeProvider);
      if (runtimeConversation != null &&
          {RuntimeRoute.v2Agent, RuntimeRoute.v2Plain}.contains(
            runtimeFacade.routeFor(
              conversation: runtimeConversation,
              model: selectedModel,
            ),
          )) {
        // The accepted turn outlives its widget, but never its account.
        requireOwner();
        final saved = await attachmentRepo.getAttachmentsForMessage(
          userMessage.id,
        );
        requireOwner();
        admissionTransferred = true;
        final handoffClock = Stopwatch()..start();
        final result = await runtimeFacade.send(
          RuntimeSendRequest(
            conversationId: conversationId,
            isNewConversation: isNewConversation,
            text: messageText,
            attachments: [
              for (final row in saved)
                RuntimeAttachmentInput(
                  sourcePath: row.filePath,
                  fileName: row.fileName,
                  mimeType: row.mimeType ?? 'application/octet-stream',
                  sizeBytes: row.fileSize,
                  isImage: row.type == tables.AttachmentType.image,
                ),
            ],
            model: selectedModel,
            identity: capturedIdentity,
            transferOperation: transferOperation,
            existingUserMessageId: userMessage.id,
            adoptExistingUserMessage: true,
            admissionReservation: budgetAdmission,
            plainWebSearch:
                plainWebSearch &&
                runtimeFacade.routeFor(
                      conversation: runtimeConversation,
                      model: selectedModel,
                    ) ==
                    RuntimeRoute.v2Plain,
          ),
        );
        AppLogger.instance.event(
          result.status == RuntimeSendStatus.started ||
                  result.status == RuntimeSendStatus.queuedAsSteer
              ? LogEvents.chatAudioSendOk
              : LogEvents.chatAudioSendBlocked,
          fields: {
            'phase': LogValue.token('runtime_handoff'),
            'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
            'messageId': LogValue.ref(LogRef.rowId(userMessage.id)),
            'status': LogValue.name(result.status),
            'elapsedMs': LogValue.elapsed(handoffClock.elapsed),
          },
        );
        if (result.status == RuntimeSendStatus.started ||
            result.status == RuntimeSendStatus.queuedAsSteer) {
          if (isNewConversation) notifyConversationCreated(conversationId);
        } else if (isMounted()) {
          showSnackBar(
            message: l10n.aiResponseFailed,
            kind: SnackBarKind.error,
          );
        }
        return;
      }

      final titleUserMessage = messageText.isNotEmpty
          ? messageText
          : 'Voice message';
      final titleAudioPath = transcription.isEmpty ? permanentPath : null;
      final shouldSerializeTitleGeneration =
          isNewConversation &&
          selectedModel.provider == ApiProviderType.openRouter &&
          (await reader.read(
                asyncOpenRouterServiceProvider.future,
              ))?.isFreeTier ==
              true;

      // Skip scroll if widget unmounted (user navigated away)
      if (isMounted()) {
        scroll.scrollToBottom(
          isStreaming: container
              .read(chatStreamingControllerProvider)
              .isStreaming,
        );
      }

      // Get messages for context (apply context message limit)
      final allMessages = await messageRepo.getMessages(conversationId);
      final voiceModelSettings = reader
          .read(modelSettingsProvider.notifier)
          .getSettings(selectedModel.uniqueKey);
      final messages = trimMessagesToLimit(
        allMessages,
        voiceModelSettings.contextMessageLimit,
      );

      // Only image generation reaches this stream after the v2 handoff.
      final zdrEnabled = sendZdr;
      const webSearchEnabled = false;
      String? systemPromptText;
      final chatMessages = <ChatMessage>[];
      final promptRepo = reader.read(systemPromptRepositoryProvider);
      final conversation = await conversationRepo.getConversation(
        conversationId,
      );
      if (conversation?.systemPromptId != null) {
        final systemPrompt = await promptRepo.getPromptById(
          conversation!.systemPromptId!,
        );
        if (systemPrompt != null) {
          systemPromptText = systemPrompt.content;
          chatMessages.add(
            ChatMessage(role: 'system', content: systemPrompt.content),
          );
        }
      }

      // Check if transcription is valid before proceeding
      // We send ONLY the transcription text to the API - NOT the audio file
      // This is because:
      // 1. The audio was already transcribed - sending both is redundant
      // 2. Some models can't handle audio + images + web search simultaneously
      // 3. Transcription text is sufficient for the model to respond correctly
      if (transcription.isEmpty || transcription == '[Voice message]') {
        // Transcription failed - show error and don't send to API
        AppLogger.instance.event(
          LogEvents.chatAudioSendBlocked,
          fields: {'phase': LogValue.token('transcription_unavailable')},
        );
        if (isMounted()) {
          showSnackBar(
            message: l10n.voiceTranscriptionFailed,
            kind: SnackBarKind.error,
          );
          streamingController.reset();
        }
        return;
      }

      try {
        chatMessages.addAll(
          await reader
              .read(chatMessageHistoryBuilderProvider)
              .build(
                messages: messages,
                model: selectedModel,
                expectedIdentity: capturedIdentity,
              ),
        );
        // log-hygiene: ignore surfaced by _showHistoryAttachmentFailure
      } on ChatHistoryAttachmentException catch (error) {
        streamingController.reset();
        _showHistoryAttachmentFailure(l10n, selectedModel, error);
        return;
      } on LocalDataWorkAdmissionException {
        streamingController.reset();
        showSnackBar(message: l10n.aiResponseFailed, kind: SnackBarKind.error);
        return;
      }

      final requestImageCount = chatMessages.fold<int>(
        0,
        (count, message) => count + message.images.length,
      );
      final requestFileCount = chatMessages.fold<int>(
        0,
        (count, message) => count + message.files.length,
      );

      AppLogger.instance.event(
        LogEvents.chatAudioSendTrace,
        fields: {
          'phase': LogValue.token('api_request'),
          'transcriptionChars': LogValue.count(transcription.length),
          'imageCount': LogValue.count(requestImageCount),
          'fileCount': LogValue.count(requestFileCount),
          'modelId': LogValue.token(selectedModel.id),
        },
      );

      // Save request metadata to user message for transparency
      // Create a modified attachments list that includes the audio
      final allAttachments = [
        ...attachments,
        PickedAttachment(
          path: audioPath,
          name: 'voice_message.$audioExtension',
          size: audioBytes.length,
          mimeType: audioMimeType,
          type: AttachmentType.audio,
        ),
      ];
      final requestMetadata = _attachmentEncoder.buildRequestMetadata(
        systemPrompt: systemPromptText,
        modelId: selectedModel.id,
        modelKey: selectedModel.uniqueKey,
        webSearchEnabled: webSearchEnabled,
        zdrEnabled: zdrEnabled,
        attachments: allAttachments,
      );
      await messageRepo.updateRequestMetadata(userMessage.id, requestMetadata);

      // Create placeholder for assistant response
      final assistantMessage = await messageRepo.createMessage(
        conversationId: conversationId,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
        modelId: selectedModel.id,
      );
      if (assistantMessage == null) {
        AppLogger.instance.event(
          LogEvents.chatMessagePersistenceBlocked,
          fields: {
            'phase': LogValue.token('audio_assistant_message'),
            'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
          },
        );
        if (shouldSerializeTitleGeneration) {
          reader
              .read(chatStreamingServiceProvider)
              .triggerTitleGenerationAfterStream(
                session: null,
                conversationId: conversationId,
                userMessage: titleUserMessage,
              );
        }
        streamingController.reset();
        // The composer was cleared on send, so a silent return would look like
        // a successful send. Report the failure as sendText does.
        if (isMounted()) {
          showSnackBar(message: l10n.failedToSend, kind: SnackBarKind.error);
        }
        return;
      }

      // Update UI state only if widget is still mounted
      if (isMounted()) {
        streamingController.markStreamingStarted(modelId: selectedModel.id);
      }

      // Start streaming
      final streamingService = reader.read(chatStreamingServiceProvider);
      try {
        AppLogger.instance.event(
          LogEvents.chatAudioSendTrace,
          fields: {'phase': LogValue.token('stream_started')},
        );
        admissionTransferred = true;
        final session = await streamingService.startStreaming(
          transferOperation: transferOperation,
          conversationId: conversationId,
          assistantMessageId: assistantMessage.id,
          model: selectedModel,
          messages: chatMessages,
          // Use transcription for context if available
          userMessage: transcription.isNotEmpty
              ? transcription
              : '[Voice message]',
          capturedIdentity: capturedIdentity,
          webSearchEnabled: webSearchEnabled,
          tools: null,
          maxToolIterations: 5,
          admissionReservation: budgetAdmission,
        );
        // Keyed sends keep title generation concurrent with the main stream.
        if (isNewConversation &&
            !shouldSerializeTitleGeneration &&
            session != null &&
            !session.isCancelled &&
            session.error == null) {
          _observeHandledFuture(
            streamingService.triggerTitleGeneration(
              recipient: session.titleRecipient,
              transferOperation: transferOperation,
              conversationId: conversationId,
              userMessage: titleUserMessage,
              audioPath: titleAudioPath,
              parentAdmission: budgetAdmission,
              privacyPolicy: session.privacyPolicy,
            ),
            LogEvents.chatTitleGenerationDegraded,
          );
        }

        AppLogger.instance.event(
          LogEvents.chatAudioSendTrace,
          fields: {
            'phase': LogValue.token('stream_session_created'),
            'sessionCreated': LogValue.flag(session != null),
          },
        );

        if (shouldSerializeTitleGeneration) {
          streamingService.triggerTitleGenerationAfterStream(
            transferOperation: transferOperation,
            session: session,
            conversationId: conversationId,
            userMessage: titleUserMessage,
            audioPath: titleAudioPath,
          );
        }

        if (session != null) {
          // Now that the streaming session exists in the service, it's safe
          // to notify the parent that a new conversation was created (see
          // sendText for full reasoning).
          if (isNewConversation) {
            notifyConversationCreated(conversationId);
          }

          attachStreamingObservers();
        }
      } on BudgetExceededException catch (error) {
        if (shouldSerializeTitleGeneration) {
          streamingService.triggerTitleGenerationAfterStream(
            transferOperation: transferOperation,
            session: null,
            conversationId: conversationId,
            userMessage: titleUserMessage,
          );
        }
        await messageRepo.deleteMessage(assistantMessage.id);
        if (isMounted()) {
          streamingController.reset();
          showSnackBar(message: error.message, kind: SnackBarKind.warning);
        }
      } catch (error, stackTrace) {
        if (shouldSerializeTitleGeneration) {
          streamingService.triggerTitleGenerationAfterStream(
            transferOperation: transferOperation,
            session: null,
            conversationId: conversationId,
            userMessage: titleUserMessage,
          );
        }
        AppLogger.instance.event(
          LogEvents.chatAudioSendFailed,
          error: error,
          stackTrace: stackTrace,
        );
        await messageRepo.deleteMessage(assistantMessage.id);
        if (isMounted()) {
          streamingController.reset();
          showSnackBar(
            message: l10n.aiResponseFailed,
            kind: SnackBarKind.error,
          );
        }
      }
    } finally {
      if (!admissionTransferred) budgetAdmission.release();
    }
  }
}

/// Marks an accepted voice row "Not sent" after its transcription failed.
/// The recording stays for playback; the marker keeps the row from the
/// model. A row of a replaced account is left untouched.
Future<void> _markVoiceNotSent(
  IdentityPinnedReader reader,
  int messageId,
  VoiceSendFailure reason, {
  required bool Function() ownerIsCurrent,
}) async {
  var marked = false;
  if (ownerIsCurrent()) {
    final messageRepo = reader.read(messageRepositoryProvider);
    marked = await reader.read(databaseProvider).transaction(() async {
      final row = await messageRepo.getMessage(messageId);
      if (row == null || row.isDeleted || !ownerIsCurrent()) return false;
      await messageRepo.updateRequestMetadata(
        messageId,
        withVoiceSendFailure(row.requestMetadata, reason),
      );
      return messageRepo.updateStatus(messageId, tables.MessageStatus.failed);
    });
  }
  AppLogger.instance.event(
    LogEvents.chatAudioSendBlocked,
    fields: {
      'phase': LogValue.token('voice_not_sent'),
      'reason': LogValue.token(reason.wireName),
      'messageId': LogValue.ref(LogRef.rowId(messageId)),
      'marked': LogValue.flag(marked),
    },
  );
}

/// Entry for attached audio. sendText dispatches here before the generic route.
extension ChatSenderAttachedAudio on ChatSender {
  Future<bool> sendAttachedAudio(
    AppLocalizations l10n,
    String content,
    List<PickedAttachment> attachments, {
    void Function(int conversationId)? onAccepted,
  }) async {
    final audio = attachments.where(
      (item) => item.type == AttachmentType.audio,
    );
    if (audio.isEmpty) return false;
    final primary = audio.first;
    var accepted = false;
    try {
      await _sendAudio(
        l10n,
        primary.path,
        attachments.where((item) => item.path != primary.path).toList(),
        content: content,
        attachedAudio: primary,
        onHandoff: (id) {
          accepted = true;
          try {
            onAccepted?.call(id);
          } catch (error, stackTrace) {
            // Match recorded voice: a UI callback cannot undo a saved handoff.
            AppLogger.instance.event(
              LogEvents.chatAudioSendFailed,
              fields: {'phase': LogValue.token('handoff_callback')},
              error: error,
              stackTrace: stackTrace,
            );
          }
        },
      );
    } catch (error, stack) {
      AppLogger.instance.event(
        LogEvents.chatAudioSendFailed,
        error: error,
        stackTrace: stack,
      );
      if (isMounted()) {
        showSnackBar(message: l10n.failedToSend, kind: SnackBarKind.error);
      }
    }
    return accepted;
  }
}
