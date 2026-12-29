// SPDX-License-Identifier: MIT
import '../../../agent/data/providers/agent_engagement_provider.dart';
import '../../../hermes/hermes_send_provider.dart' show HermesForegroundSend;
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';
import 'package:drift/drift.dart' show CouldNotRollBackException;

import '../../../../shared/providers/connectivity_provider.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/database/database.dart' show Message;
import '../../../../core/database/database_provider.dart';
import '../../../../core/database/tables.dart' as tables;
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/identity_pinned_reader.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../core/metrics/ttfm_metric.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../services/api/openrouter_service.dart'
    show ChatMessage, FileAttachment, ImageAttachment, AiTransferData;
import '../../data/providers/chat_service_providers.dart';
import '../../data/providers/draft_provider.dart';
import '../../../../services/chat/chat_streaming_service.dart';
import '../../../../services/file/attachment_capabilities.dart';
import '../../../../services/file/file_picker_service.dart'
    show AttachmentType, FilePickerService, PickedAttachment;
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_event.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/subscription/subscription_providers.dart';
import '../../../../services/subscription/premium_features.dart';
import '../../../../services/voice/audio_recorder_providers.dart'
    show TranscriptionState, transcriptionStateProvider;
import '../../../agent/data/providers/agent_runtime_provider.dart';
import '../../../agent/data/repositories/agent_run_repository.dart'
    show agentRunRepositoryProvider;
import '../../../agent/data/runtime/agent_runtime_api.dart';
import '../../../agent/data/runtime/runtime_resend_rewinder.dart';
import '../../../agent/domain/runtime/runtime_route.dart';
import '../../domain/runtime_v2_message_metadata.dart';
import '../widgets/chat_input/runtime_composer_intent.dart';
import '../../../agent/domain/agent_chat_settings.dart';
import '../../../hermes/hermes_messenger_provider.dart';
import '../../../models/data/providers/model_settings_provider.dart';
import '../../../models/data/repositories/model_repository.dart';
import '../../../settings/data/providers/budget_provider.dart';
import '../../../settings/data/providers/ai_transfer_review_provider.dart';
import '../../../settings/data/providers/budget_warning_localizer.dart';
import '../../../settings/data/repositories/system_prompt_repository.dart';
import '../../data/repositories/attachment_repository.dart';
import '../../domain/agent_message_metadata.dart';
import '../../domain/message_sentinels.dart';
import '../../domain/voice_send_metadata.dart';
import '../providers/chat_providers.dart';
import '../providers/chat_streaming_controller.dart';
import '../widgets/message_bubble.dart' show messageAttachmentsProvider;
import '../widgets/system_prompt_selector.dart';
import 'attachment_encoder.dart';
import 'chat_scroll_controller.dart';
import 'chat_sender_types.dart';

export 'chat_sender_types.dart';
export '../../data/providers/chat_service_providers.dart'
    show ChatHistoryAttachmentException;

part 'chat_sender_retry.dart';
part 'chat_sender_audio.dart';
part 'chat_sender_consent.dart';
part 'chat_sender_runtime_v2.dart';

void _observeHandledFuture(Future<void> future, LogEvent event) {
  unawaited(
    future.catchError((Object error, StackTrace stackTrace) {
      AppLogger.instance.event(event, error: error, stackTrace: stackTrace);
    }),
  );
}

String localizeChatHistoryAttachmentFailure(
  AppLocalizations l10n,
  UnifiedModel model,
  ChatHistoryAttachmentException error,
) {
  final names = error.fileNames.join(', ');
  return switch (error.reason) {
    ChatHistoryAttachmentFailure.incompatible => l10n.fileTypeNotSupported(
      model.name,
      names,
    ),
    ChatHistoryAttachmentFailure.contextTooLarge => l10n.chatContextTooLarge,
    _ => l10n.attachmentsNoLongerAvailable(names),
  };
}

/// Command class that drives the "send a message" flows on
/// `ChatScreen`. Owns no UI state. Each method is a single-shot
/// command from user intent to streaming session.
///
/// Constructed in `_ChatScreenState.initState` as a `late final`
/// field, mirroring the [ChatAttachmentHandlers] pattern. ChatSender
/// is screen-scoped - one instance per screen state - and torn down
/// implicitly with the state.
///
/// State ownership invariants:
/// - ChatSender does NOT hold streaming state. The source of truth is
///   [chatStreamingControllerProvider]; ChatSender writes through its
///   notifier's public methods (`markStreamingStarted`,
///   `setPreprocessingLabel`, etc.).
/// - ChatSender does NOT own the current conversation id. The screen
///   does; ChatSender reads via [getConversationId] and assigns via
///   [setConversationId]. This keeps `setState` flowing through the
///   widget that actually rebuilds on conversation switch.
/// - ChatSender does NOT call `ScaffoldMessenger` directly. Snackbars are
///   surfaced via a callback so the helper stays testable without a
///   `BuildContext`.
///
/// Mid-send unmount: long-running sends (agent turns, transcription)
/// can outlive the widget - the user can pop the screen while the
/// streaming request is still building. After the first `await` we
/// route through [container] (captured at screen `initState`) rather
/// than [ref], because [WidgetRef] throws once the state is unmounted.
/// The screen captures the container exactly once and hands it to
/// ChatSender at construction.
class ChatSender {
  ChatSender({
    required this.ref,
    required this.container,
    required this.scroll,
    required this.lifecycle,
    required this.filePicker,
    required this.getConversationId,
    required this.setConversationId,
    this.getInitialProjectId,
    required this.notifyConversationCreated,
    required this.attachStreamingObservers,
    required this.isMounted,
    required this.showSnackBar,
    this.onHistoryAttachmentFailure,
    this.reviewTransfers,
    this.prepareHermesSends,
  });

  /// Foreground admission before any content operation; absent UI fails closed
  /// on Apple while non-Apple commands preserve their existing behavior.
  final Future<bool> Function(
    List<AiTransferReviewRequest> requests,
    bool Function() callerIsCurrent,
  )?
  reviewTransfers;
  final Future<HermesForegroundSend?> Function(
    int conversationId,
    bool Function() callerIsCurrent,
  )?
  prepareHermesSends;

  /// WidgetRef of the host state. Valid until the widget unmounts.
  /// Use only in the synchronous prefix of a command (before the
  /// first `await`); switch to [container] afterwards.
  final WidgetRef ref;

  /// Stable [ProviderContainer] handle captured at screen init. Use
  /// for any provider read after the first await - survives mid-send
  /// unmount.
  final ProviderContainer container;

  final ChatScrollController scroll;
  final AppLifecycleService lifecycle;
  final FilePickerService filePicker;

  /// Read the current conversation id from the host. Null when the
  /// screen has not bound to a saved conversation yet (new chat).
  final int? Function() getConversationId;

  /// Project id to attach when this screen creates a brand-new conversation.
  final int? Function()? getInitialProjectId;

  /// Assign the host's current conversation id (typically wraps
  /// `setState(() => _conversationId = id)`). ChatSender also calls
  /// [lifecycle].setCurrentConversation directly - the host's setter
  /// is just for the State's own field.
  final void Function(int id) setConversationId;

  /// Notify the host's parent that a new conversation was created
  /// (wraps `widget.onConversationCreated?.call(id)`). Invoked
  /// strictly AFTER the streaming session has been registered so the
  /// parent's re-key does not abort the send. See the load-bearing
  /// comment in `sendText`.
  final void Function(int id) notifyConversationCreated;

  /// Run the host's `_attachStreamingObservers()` to bind the
  /// controller + terminal-event side-effect listener to the active
  /// session.
  final void Function() attachStreamingObservers;

  /// Whether the host widget is still mounted. Drives gating on
  /// post-await UI work.
  final bool Function() isMounted;

  final ShowSnackBar showSnackBar;

  /// Presents a choice after a missing historical file blocks a send.
  final void Function(
    ChatHistoryAttachmentException error,
    Future<bool> Function(Set<int> excludedAttachmentIds) resend,
  )?
  onHistoryAttachmentFailure;
  late final AttachmentEncoder _attachmentEncoder = AttachmentEncoder(
    ref: ref,
    container: container,
  );

  Future<void> _ensureBudgetAdmission(AppLocalizations l10n) async {
    final budget = container.read(budgetProvider.notifier);
    if (await budget.shouldBlockSending()) {
      throw BudgetExceededException(
        localizeBudgetWarning(budget.getBudgetWarning(), l10n),
      );
    }
  }

  /// Audio files whose send saw Private on before its chat existed.
  final Set<String> _privateAudioPaths = {};

  /// Runs [send] and remembers Private for [audioPaths] if it is on now or is
  /// turned on before the send ends. Turning it off does not undo that, and a
  /// send that is not accepted keeps the choice for a retry of the same files.
  Future<bool> keepPrivateChoice(
    Iterable<String> audioPaths,
    Future<bool> Function() send,
  ) async {
    final paths = audioPaths.toSet();
    if (paths.isEmpty || getConversationId() != null) return send();
    final subscription = ref.listenManual(runtimePendingPrivateChatProvider, (
      _,
      isPrivate,
    ) {
      if (isPrivate) _privateAudioPaths.addAll(paths);
    }, fireImmediately: true);
    try {
      final accepted = await send();
      if (accepted) _privateAudioPaths.removeAll(paths);
      return accepted;
    } finally {
      subscription.close();
    }
  }

  // -- public commands -----------------------------------------------------

  /// Replay a failed response after the user resolves missing history files.
  /// The failed assistant row identifies the user turn to preserve.
  Future<bool> resendAfterHistoryFailure(
    AppLocalizations l10n,
    int failedAssistantMessageId,
    Set<int> excludedAttachmentIds,
  ) async {
    final conversationId = getConversationId();
    if (conversationId == null || !isMounted()) return false;
    final messages = await container
        .read(messageRepositoryProvider)
        .getMessages(conversationId);
    if (!isMounted() || getConversationId() != conversationId) return false;
    final assistantIndex = messages.indexWhere(
      (message) => message.id == failedAssistantMessageId,
    );
    if (assistantIndex < 0) {
      showSnackBar(message: l10n.messageResendUnavailable);
      return false;
    }
    final userTurns = messages
        .take(assistantIndex)
        .where((message) => message.role == tables.MessageRole.user);
    if (userTurns.isEmpty) {
      showSnackBar(message: l10n.messageResendUnavailable);
      return false;
    }
    final user = userTurns.last;
    final userIndex = messages.indexWhere((message) => message.id == user.id);
    if (!isReplayableChatSuffix(messages, userIndex)) {
      showSnackBar(message: l10n.messageResendUnavailable);
      return false;
    }
    return sendText(
      l10n,
      user.content,
      const [],
      resendUserMessageId: user.id,
      excludedAttachmentIds: excludedAttachmentIds,
    );
  }

  /// Send a text message with optional image / document attachments.
  /// Creates the conversation if the host has not bound to one yet,
  /// routes agent and plain turns through runtime v2, and hands image
  /// generation to [chatStreamingServiceProvider]. When
  /// [resendUserMessageId] is supplied, that existing user row and its
  /// attachments are preserved while its response suffix is replaced.
  /// Returns true once the session (or queued agent/Hermes send) is accepted;
  /// it does not wait for the generated response to finish.
  Future<bool> sendText(
    AppLocalizations l10n,
    String content,
    List<PickedAttachment> attachments, {
    String? parentAgentRunSyncId,
    int? resendUserMessageId,
    Set<int> excludedAttachmentIds = const {},
    void Function(int conversationId)? onAccepted,
  }) async {
    container.read(connectivityRefreshProvider)();
    final capturedIdentity = ref.read(localDataIdentityProvider);
    final transferOperation = tryCaptureAiTransferOperation(
      container,
      expectedIdentity: capturedIdentity,
    );
    try {
      container
          .read(localDataWorkAdmissionBarrierProvider)
          .acquire(capturedIdentity)
          .release();
    } on LocalDataWorkAdmissionException {
      showSnackBar(message: l10n.failedToSend, kind: SnackBarKind.error);
      return false;
    }
    final hermesAccepted = await _routeHermesTextIfNeeded(
      l10n,
      content,
      attachments,
    );
    if (hermesAccepted != null) return hermesAccepted;
    if (!isAiTransferOperationCurrent(container, transferOperation)) {
      showSnackBar(
        message: l10n.aiSharingReviewFailed,
        kind: SnackBarKind.error,
      );
      return false;
    }
    final selectedModel = ref.read(selectedModelProvider);
    if (selectedModel == null) {
      showSnackBar(message: l10n.pleaseSelectModelFirst);
      return false;
    }
    try {
      await _ensureBudgetAdmission(l10n);
    } on BudgetExceededException catch (error) {
      showSnackBar(message: error.message, kind: SnackBarKind.warning);
      return false;
    }
    if (resendUserMessageId == null &&
        attachments.any((item) => item.type == AttachmentType.audio)) {
      return sendAttachedAudio(
        l10n,
        content,
        attachments,
        onAccepted: onAccepted,
      );
    }
    final runtimeAccepted = await _routeRuntimeV2IfNeeded(
      l10n,
      content,
      attachments,
      model: selectedModel,
      identity: capturedIdentity,
      transferOperation: transferOperation,
      resendUserMessageId: resendUserMessageId,
      onAccepted: onAccepted,
    );
    if (runtimeAccepted != null) return runtimeAccepted;

    final unavailableAttachmentNames = <String>[];
    var notifiedUnavailableAttachmentCount = 0;
    // Resends hydrate the retained row below after validating its ownership.
    // The picker list supplied by the editor may contain stale local paths.
    final availableAttachments = resendUserMessageId == null
        ? _filterAvailableAttachments(attachments, unavailableAttachmentNames)
        : <PickedAttachment>[];
    final persistableAttachments = <PickedAttachment>[...availableAttachments];

    if (resendUserMessageId == null &&
        content.trim().isEmpty &&
        attachments.isNotEmpty &&
        availableAttachments.isEmpty) {
      _showUnavailableAttachments(l10n, unavailableAttachmentNames);
      return false;
    }

    // Filter attachments by type
    final imageAttachments = availableAttachments
        .where((a) => a.isImage)
        .toList();
    final documentAttachments = availableAttachments
        .where((a) => a.isDocument)
        .toList();
    final hasImages = imageAttachments.isNotEmpty;
    final hasDocuments = documentAttachments.isNotEmpty;

    // Warn if trying to send images to non-vision model
    if (hasImages && !selectedModel.supportsVision) {
      if (isMounted()) {
        showSnackBar(
          message: l10n.fileTypeNotSupported(
            selectedModel.name,
            imageAttachments.map((attachment) => attachment.name).join(', '),
          ),
          kind: SnackBarKind.warning,
        );
      }
      return false;
    }

    if (!await _reviewChatTransfers(
      l10n,
      selectedModel,
      availableAttachments,
      resendUserMessageId: resendUserMessageId,
      transferOperation: transferOperation,
    )) {
      return false;
    }

    final conversationRepo = container.read(conversationRepositoryProvider);
    final messageRepo = container.read(messageRepositoryProvider);

    // Convert image attachments to base64
    final List<ImageAttachment> images = [];
    if (hasImages && selectedModel.supportsVision) {
      for (final attachment in imageAttachments) {
        try {
          final file = File(attachment.path);
          final bytes = await file.readAsBytes();
          final base64Data = base64Encode(bytes);
          images.add(
            ImageAttachment(
              base64Data: base64Data,
              mimeType: attachment.mimeType,
            ),
          );
        } catch (e) {
          persistableAttachments.remove(attachment);
          _markAttachmentUnavailable(unavailableAttachmentNames, attachment);
          AppLogger.instance.event(
            LogEvents.chatAttachmentReadDegraded,
            fields: {'kind': LogValue.token('image')},
            error: e,
          );
        }
      }
    }

    // Filter and convert document attachments based on model capabilities
    final List<FileAttachment> files = [];
    var inlinedTextContent = '';
    if (hasDocuments) {
      final allowedExts = AttachmentCapabilities.allowedDocumentExtensions(
        selectedModel,
      );
      final rejectedNames = <String>[];

      for (final attachment in documentAttachments) {
        final ext = attachment.name.split('.').last.toLowerCase();
        if (!allowedExts.contains(ext)) {
          rejectedNames.add(attachment.name);
          persistableAttachments.remove(attachment);
          continue;
        }

        try {
          // Text-based files on models without native file support
          // are inlined into the message text.
          // .docx files are always converted to text client-side.
          if (AttachmentCapabilities.shouldInlineAsText(
            attachment,
            selectedModel,
          )) {
            final textContent = await _attachmentEncoder.extractInlineText(
              attachment,
            );
            inlinedTextContent +=
                '\n\n--- ${attachment.name} ---\n$textContent\n--- end ${attachment.name} ---\n';
          } else {
            final file = File(attachment.path);
            final bytes = await file.readAsBytes();
            final base64Data = base64Encode(bytes);
            files.add(
              FileAttachment(
                base64Data: base64Data,
                mimeType: attachment.mimeType,
                fileName: attachment.name,
              ),
            );
          }
        } catch (e) {
          persistableAttachments.remove(attachment);
          _markAttachmentUnavailable(unavailableAttachmentNames, attachment);
          AppLogger.instance.event(
            LogEvents.chatAttachmentReadFailed,
            fields: {'kind': LogValue.token('document')},
            error: e,
            localErrorDetail: true,
          );
        }
      }

      if (rejectedNames.isNotEmpty && isMounted()) {
        showSnackBar(
          message: l10n.fileTypeNotSupported(
            selectedModel.name,
            rejectedNames.join(', '),
          ),
          kind: SnackBarKind.warning,
        );
      }

      AppLogger.instance.event(
        LogEvents.chatAttachmentFilterTrace,
        fields: {
          'modelId': LogValue.token(selectedModel.id),
          'provider': LogValue.name(selectedModel.provider),
          'supportsFiles': LogValue.flag(selectedModel.supportsFiles),
          'total': LogValue.count(documentAttachments.length),
          'sent': LogValue.count(files.length),
          'inlined': LogValue.flag(inlinedTextContent.isNotEmpty),
          'rejected': LogValue.count(rejectedNames.length),
        },
      );
    }

    _showUnavailableAttachments(l10n, unavailableAttachmentNames);
    notifiedUnavailableAttachmentCount = unavailableAttachmentNames.length;
    if (unavailableAttachmentNames.isNotEmpty) {
      return false;
    }
    if (resendUserMessageId == null &&
        content.trim().isEmpty &&
        attachments.isNotEmpty &&
        persistableAttachments.isEmpty) {
      return false;
    }

    final budgetAdmission = await container
        .read(budgetProvider.notifier)
        .reserveGenerationAdmission(
          identity: capturedIdentity,
          provider: selectedModel.provider,
          modelId: selectedModel.id,
        );
    if (budgetAdmission == null) {
      final budget = container.read(budgetProvider.notifier);
      showSnackBar(
        message: localizeBudgetWarning(budget.getBudgetWarning(), l10n),
        kind: SnackBarKind.warning,
      );
      return false;
    }
    var admissionTransferred = false;
    var accepted = false;
    final start = _ChatStartCleanup(this, l10n, selectedModel);
    try {
      // Save as last used model only after this request owns its admission.
      await ref
          .read(lastUsedModelProvider.notifier)
          .setLastUsedModel(selectedModel.uniqueKey);

      // Create conversation if needed
      final isNewConversation = getConversationId() == null;
      int conversationId;
      if (isNewConversation) {
        // Get pending system prompt (if user selected one before sending)
        final pendingPrompt = container.read(pendingSystemPromptProvider);

        // Use 'New Chat' as default title - title generation will update it
        final conversation = await conversationRepo.createConversation(
          title: 'New Chat',
          modelId: selectedModel.id,
          providerId: selectedModel.provider.name,
          projectId: getInitialProjectId?.call(),
        );
        conversationId = conversation.id;
        setConversationId(conversationId);
        // NOTE: notifyConversationCreated is intentionally deferred until
        // after streamingService.startStreaming(...) returns. The router-owned
        // desktop workspace replaces ChatScreen on conversationId changes, so
        // firing the callback here would unmount this widget mid-send
        // and the silent `if (!_isStreaming) return` gate further down would
        // abort the send. See plan: research-agent-report-and-sleepy-starfish.

        // Track this new conversation as currently open
        lifecycle.setCurrentConversation(conversationId);

        // Track first conversation milestone
        runDetachedAction(
          event: LogEvents.analyticsEngagementMilestonePersistDegraded,
          action: () => container
              .read(engagementAnalyticsServiceProvider)
              .recordFirstConversation(),
        );

        // Set the pending system prompt on the new conversation
        if (pendingPrompt != null) {
          await conversationRepo.updateSystemPrompt(
            conversation.id,
            pendingPrompt.id,
          );
          // Clear the pending prompt
          container.read(pendingSystemPromptProvider.notifier).state = null;
        } else {
          // Apply default system prompt if one is set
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
      } else {
        conversationId = getConversationId()!;
        // Update the conversation's model if user changed it
        await conversationRepo.updateLastModel(
          conversationId,
          selectedModel.id,
          selectedModel.provider.name,
        );
      }

      if (resendUserMessageId != null && isNewConversation) {
        showSnackBar(
          message: l10n.messageResendUnavailable,
          kind: SnackBarKind.warning,
        );
        return false;
      }

      // Create user message (store text content, attachments are handled separately)
      String messageContent = content;
      if (content.isEmpty && persistableAttachments.isNotEmpty) {
        final hasPersistableImages = persistableAttachments.any(
          (a) => a.isImage,
        );
        final hasPersistableDocuments = persistableAttachments.any(
          (a) => a.isDocument,
        );
        if (hasPersistableImages && hasPersistableDocuments) {
          messageContent = '[Files attached]';
        } else if (hasPersistableDocuments) {
          messageContent = '[Document attached]';
        } else if (hasPersistableImages) {
          messageContent = '[Image attached]';
        }
      }

      // Estimate tokens for user message (~4 chars per token)
      final userTokens = (messageContent.length / 4).ceil();
      final userMessage = resendUserMessageId == null
          ? await messageRepo.createMessage(
              conversationId: conversationId,
              content: messageContent,
              role: tables.MessageRole.user,
              status: tables.MessageStatus.sent,
              tokenCount: userTokens,
            )
          : await messageRepo.prepareUserMessageForResend(
              conversationId: conversationId,
              userMessageId: resendUserMessageId,
              content: messageContent,
              tokenCount: userTokens,
            );
      if (userMessage == null) {
        AppLogger.instance.event(
          LogEvents.chatMessagePersistenceBlocked,
          fields: {
            'phase': LogValue.token('user_message'),
            'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
            'isResend': LogValue.flag(resendUserMessageId != null),
          },
        );
        if (resendUserMessageId != null) {
          showSnackBar(message: l10n.messageResendUnavailable);
        } else {
          showSnackBar(message: l10n.failedToSend, kind: SnackBarKind.error);
        }
        return false;
      }

      // The retained row owns its attachments; never copy them again or trust
      // editor paths. Build only this turn because image requests omit history.
      final retainedImageTurn = resendUserMessageId == null
          ? null
          : (await _historyBuilder().build(
              messages: [userMessage],
              model: selectedModel,
              expectedIdentity: capturedIdentity,
              excludedAttachmentIds: excludedAttachmentIds,
              contentOverrides: {userMessage.id: content},
            )).single;

      // Track engagement analytics (first message milestone + daily count)
      if (resendUserMessageId == null) {
        runDetachedAction(
          event: LogEvents.analyticsEngagementMilestonePersistDegraded,
          action: () => container
              .read(engagementAnalyticsServiceProvider)
              .recordFirstMessage(),
        );
        // Local TTFM metric: duration only, one-shot, fresh installs only.
        _observeHandledFuture(
          TtfmMetric.markFirstMessageSent(),
          LogEvents.performanceTtfmMarkTrace,
        );
        _observeHandledFuture(
          container
              .read(engagementAnalyticsServiceProvider)
              .incrementMessages(),
          LogEvents.analyticsEngagementRpcDegraded,
        );
      }

      // Save attachments to database (copy to permanent storage first)
      final attachmentRepo = container.read(attachmentRepositoryProvider);
      var persistedAttachmentCount = 0;
      var persistedImageAttachment = false;
      var persistedDocumentAttachment = false;
      if (resendUserMessageId == null) {
        for (final attachment in persistableAttachments) {
          try {
            // Copy file to permanent app storage
            final permanentPath = await filePicker.copyToAppStorage(
              attachment,
              userMessage.id,
            );

            await attachmentRepo.createAttachment(
              messageId: userMessage.id,
              filePath: permanentPath,
              fileName: attachment.name,
              type: attachment.isImage
                  ? tables.AttachmentType.image
                  : tables.AttachmentType.document,
              fileSize: attachment.size,
              mimeType: attachment.mimeType,
            );
            persistedAttachmentCount++;
            persistedImageAttachment |= attachment.isImage;
            persistedDocumentAttachment |= attachment.isDocument;
          } catch (e) {
            _markAttachmentUnavailable(unavailableAttachmentNames, attachment);
            AppLogger.instance.event(
              LogEvents.chatAttachmentPersistDegraded,
              fields: {'kind': LogValue.name(attachment.type)},
              error: e,
            );
          }
        }
      }
      if (unavailableAttachmentNames.length >
          notifiedUnavailableAttachmentCount) {
        _showUnavailableAttachments(
          l10n,
          unavailableAttachmentNames
              .skip(notifiedUnavailableAttachmentCount)
              .toList(),
        );
        return false;
      }

      // Invalidate attachments provider to refresh UI
      if (persistedAttachmentCount > 0) {
        container.invalidate(messageAttachmentsProvider(userMessage.id));
        // Track attachment feature usage
        if (persistedImageAttachment) {
          _observeHandledFuture(
            container
                .read(engagementAnalyticsServiceProvider)
                .recordFeature('image_attachment'),
            LogEvents.analyticsEngagementRpcDegraded,
          );
        }
        if (persistedDocumentAttachment) {
          _observeHandledFuture(
            container
                .read(engagementAnalyticsServiceProvider)
                .recordFeature('document_attachment'),
            LogEvents.analyticsEngagementRpcDegraded,
          );
        }
      }

      final titleUserMessage = content.isNotEmpty ? content : messageContent;
      final shouldSerializeTitleGeneration =
          isNewConversation &&
          selectedModel.provider == ApiProviderType.openRouter &&
          (await container.read(
                asyncOpenRouterServiceProvider.future,
              ))?.isFreeTier ==
              true;

      // Track the user message ID for scroll-to-question after streaming
      scroll.pendingScrollToUserMessageId = userMessage.id;

      if (isMounted()) {
        final state = container.read(chatStreamingControllerProvider);
        scroll.scrollToBottom(isStreaming: state.isStreaming);
        start.begin();
      }

      // Image generation is the only stream outside runtime v2. It takes only
      // the current user turn and never advertises chat tools or web search.
      final zdrEnabled = _readEntitledSendToggles().zdr;
      const webSearchEnabled = false;
      final apiContent = inlinedTextContent.isNotEmpty
          ? '$content$inlinedTextContent'
          : content;
      final chatMessages = <ChatMessage>[
        retainedImageTurn ??
            ChatMessage(
              role: 'user',
              content: apiContent,
              sourceData: {
                if (inlinedTextContent.isNotEmpty) AiTransferData.document,
              },
              images: images,
              files: files,
            ),
      ];
      final preStartState = container.read(chatStreamingControllerProvider);

      // If user cancelled during preprocessing, abort
      if (!preStartState.isStreaming) {
        AppLogger.instance.event(
          LogEvents.chatMessageSendBlocked,
          fields: {
            'phase': LogValue.token('post_preprocessing'),
            'mounted': LogValue.flag(isMounted()),
            'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
          },
        );
        return false;
      }

      // Save request metadata to user message for transparency
      final requestMetadata = _attachmentEncoder.buildRequestMetadata(
        systemPrompt: null,
        modelId: selectedModel.id,
        modelKey: selectedModel.uniqueKey,
        webSearchEnabled: webSearchEnabled,
        zdrEnabled: zdrEnabled,
        attachments: attachments,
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
            'phase': LogValue.token('assistant_message'),
            'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
          },
        );
        if (shouldSerializeTitleGeneration) {
          container
              .read(chatStreamingServiceProvider)
              .triggerTitleGenerationAfterStream(
                session: null,
                conversationId: conversationId,
                userMessage: titleUserMessage,
              );
        }
        start.fail(l10n.failedToSend);
        return false;
      }

      // Start streaming via the service (continues in background)
      final streamingService = container.read(chatStreamingServiceProvider);
      StreamingSession? session;
      try {
        admissionTransferred = true;
        session = await streamingService.startStreaming(
          transferOperation: transferOperation,
          conversationId: conversationId,
          assistantMessageId: assistantMessage.id,
          model: selectedModel,
          messages: chatMessages,
          userMessage: content,
          capturedIdentity: capturedIdentity,
          settings: null,
          webSearchEnabled: webSearchEnabled,
          tools: null,
          maxToolIterations: 5,
          admissionReservation: budgetAdmission,
          onStreamStarted: resendUserMessageId == null
              ? null
              : () async {
                  final committed = await messageRepo.commitUserMessageResend(
                    conversationId: conversationId,
                    userMessageId: resendUserMessageId,
                    assistantMessageId: assistantMessage.id,
                  );
                  if (!committed) {
                    AppLogger.instance.event(
                      LogEvents.chatMessagePersistenceBlocked,
                      fields: {
                        'phase': LogValue.token('resend_suffix_commit'),
                        'conversationId': LogValue.ref(
                          LogRef.rowId(conversationId),
                        ),
                      },
                    );
                    throw StateError('Unable to commit the resend branch');
                  }
                },
        );
        // log-hygiene: ignore surfaced by _ChatStartCleanup.finish
      } on LocalDataWorkAdmissionException {
        if (shouldSerializeTitleGeneration) {
          streamingService.triggerTitleGenerationAfterStream(
            session: null,
            conversationId: conversationId,
            userMessage: titleUserMessage,
          );
        }
        await messageRepo.deleteMessage(assistantMessage.id);
        start.fail(l10n.failedToSend);
        return false;
        // log-hygiene: ignore surfaced by _ChatStartCleanup.finish
      } on BudgetExceededException {
        if (shouldSerializeTitleGeneration) {
          streamingService.triggerTitleGenerationAfterStream(
            session: null,
            conversationId: conversationId,
            userMessage: titleUserMessage,
          );
        }
        await messageRepo.deleteMessage(assistantMessage.id);
        start.failBudget();
        return false;
      }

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
            parentAdmission: budgetAdmission,
            privacyPolicy: session.privacyPolicy,
          ),
          LogEvents.chatTitleGenerationDegraded,
        );
      }

      if (shouldSerializeTitleGeneration) {
        streamingService.triggerTitleGenerationAfterStream(
          session: session,
          conversationId: conversationId,
          userMessage: titleUserMessage,
        );
      }

      if (start.acceptSession(session)) {
        accepted = true;
        // Clear the submitted composer while its new conversation is still
        // attached; notifying the parent below may replace that widget.
        onAccepted?.call(conversationId);
        // Now that the streaming session exists in the service, it's safe to
        // notify the parent that a new conversation was created. The parent
        // re-keys ChatScreen, the OLD widget unmounts, the NEW widget's
        // _attachStreamingObservers() picks up the active session via the
        // broadcast streams on StreamingSession.
        if (isNewConversation) {
          notifyConversationCreated(conversationId);
        }

        if (isMounted()) {
          attachStreamingObservers();
        }
        start.handedOver = true;
      }
    } on ChatHistoryAttachmentException catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.chatMessageHistoryRebuildDegraded,
        fields: {
          'phase': LogValue.token('image_resend'),
          'reason': LogValue.name(error.reason),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            AppErrorCode.attachmentMetadataInvalid,
          ),
        },
        error: error,
        stackTrace: stackTrace,
      );
      start.silent = true;
      _showHistoryAttachmentFailure(
        l10n,
        selectedModel,
        error,
        resend: (excluded) => sendText(
          l10n,
          content,
          const [],
          parentAgentRunSyncId: parentAgentRunSyncId,
          resendUserMessageId: resendUserMessageId,
          excludedAttachmentIds: {...excludedAttachmentIds, ...excluded},
          onAccepted: onAccepted,
        ),
      );
    } catch (error, stackTrace) {
      start.handleError(error, stackTrace);
      if (!start.started && isMounted()) {
        showSnackBar(message: start.message!, kind: start.kind);
      }
    } finally {
      start.finish();
      if (!admissionTransferred) budgetAdmission.release();
    }
    return accepted;
  }

  List<PickedAttachment> _filterAvailableAttachments(
    List<PickedAttachment> attachments,
    List<String> unavailableNames,
  ) {
    final available = <PickedAttachment>[];
    for (final attachment in attachments) {
      if (File(attachment.path).existsSync()) {
        available.add(attachment);
        continue;
      }

      _markAttachmentUnavailable(unavailableNames, attachment);
      AppLogger.instance.event(
        LogEvents.chatAttachmentAvailabilityDegraded,
        fields: {'kind': LogValue.name(attachment.type)},
      );
    }
    return available;
  }

  Future<bool> _isCurrentHermesConversation() async {
    final conversationId = getConversationId();
    if (conversationId == null) return false;
    final conversation = await container
        .read(conversationRepositoryProvider)
        .getConversation(conversationId);
    // Despite the legacy helper name, callers use this as the fail-closed
    // gate before retry and audio work. Only a proven active local row may
    // continue into those paths.
    return conversation == null ||
        conversation.isDeleted ||
        conversation.kind != tables.ConversationKind.local;
  }

  Future<bool?> _routeHermesTextIfNeeded(
    AppLocalizations l10n,
    String content,
    List<PickedAttachment> attachments,
  ) async {
    final identity = container.read(localDataIdentityProvider);
    final conversationId = getConversationId();
    if (conversationId == null) return null;
    final conversation = await container
        .read(conversationRepositoryProvider)
        .getConversation(conversationId);
    if (conversation == null || conversation.isDeleted) {
      showSnackBar(message: l10n.failedToSend, kind: SnackBarKind.error);
      return false;
    }
    if (conversation.kind != tables.ConversationKind.hermesRelay) return null;

    container.read(agentEngagementProvider)('chat_turn_hermes');
    normalizeHermesComposerState(container);
    if (attachments.isNotEmpty) {
      showSnackBar(message: l10n.failedToSend, kind: SnackBarKind.warning);
      return false;
    }
    var accepted = false;
    bool current() =>
        isMounted() &&
        getConversationId() == conversationId &&
        container.read(localDataIdentityProvider) == identity;
    try {
      final transfer = await prepareHermesSends?.call(conversationId, current);
      if (transfer == null || !current()) return false;
      final queued = await transfer.queue(
        () => container
            .read(hermesMessengerRepositoryProvider)
            .queueText(conversationId: conversationId, text: content),
      );
      accepted = true;
      scroll.pendingScrollToUserMessageId = queued.localMessageId;
      scroll.scrollToBottom(isStreaming: false);
    } on HermesMessengerException {
      if (current()) {
        showSnackBar(message: l10n.failedToSend, kind: SnackBarKind.error);
      }
    }
    return accepted;
  }

  void _markAttachmentUnavailable(
    List<String> unavailableNames,
    PickedAttachment attachment,
  ) {
    if (!unavailableNames.contains(attachment.name)) {
      unavailableNames.add(attachment.name);
    }
  }

  void _showUnavailableAttachments(
    AppLocalizations l10n,
    List<String> unavailableNames,
  ) {
    if (unavailableNames.isEmpty || !isMounted()) return;
    showSnackBar(
      message: l10n.attachmentsNoLongerAvailable(unavailableNames.join(', ')),
      kind: SnackBarKind.warning,
    );
  }

  ChatMessageHistoryBuilder _historyBuilder() =>
      container.read(chatMessageHistoryBuilderProvider);

  void _showHistoryAttachmentFailure(
    AppLocalizations l10n,
    UnifiedModel model,
    ChatHistoryAttachmentException error, {
    Future<bool> Function(Set<int>)? resend,
  }) {
    if (!isMounted()) return;
    if (error.reason == ChatHistoryAttachmentFailure.missing &&
        error.attachmentIds.isNotEmpty &&
        resend != null &&
        onHistoryAttachmentFailure != null) {
      scheduleMicrotask(() => onHistoryAttachmentFailure!(error, resend));
      return;
    }
    showSnackBar(
      message: localizeChatHistoryAttachmentFailure(l10n, model, error),
      kind: SnackBarKind.warning,
    );
  }

  /// Send an audio (voice recording) message with optional attachments.
  ///
  /// Transcribes the audio via the configured helper model, stores the
  /// audio file as an attachment, and sends ONLY the transcription text
  /// to the chat model - never the raw audio. This avoids the cost of
  /// re-transcribing remotely and works around models that reject
  /// audio+images+web-search combinations.
  Future<bool> sendAudio(
    AppLocalizations l10n,
    String audioPath,
    List<PickedAttachment> attachments, {
    void Function(int conversationId)? onAccepted,
  }) async {
    container.read(connectivityRefreshProvider)();
    var handedOver = false;
    try {
      await _sendAudio(
        l10n,
        audioPath,
        attachments,
        onHandoff: (conversationId) {
          handedOver = true;
          try {
            onAccepted?.call(conversationId);
          } catch (error, stackTrace) {
            // UI callback failure cannot undo the committed recording or prevent
            // the owned preparation future from releasing its composer guard.
            AppLogger.instance.event(
              LogEvents.chatAudioSendFailed,
              fields: {'phase': LogValue.token('handoff_callback')},
              error: error,
              stackTrace: stackTrace,
            );
          }
        },
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.chatAudioSendFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (isMounted()) {
        showSnackBar(
          message: handedOver ? l10n.aiResponseFailed : l10n.failedToSend,
          kind: SnackBarKind.error,
        );
      }
    }
    return handedOver;
  }
}
