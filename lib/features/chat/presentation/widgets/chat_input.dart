// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/scenario_keys.dart';
import '../../data/providers/chat_service_providers.dart';
import '../../data/providers/draft_provider.dart';
import '../../../../services/file/attachment_capabilities.dart';
import '../../../../services/file/file_picker_service.dart';
import '../../../../services/helpers/helper_model_notifier.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/voice/audio_recorder_providers.dart'
    show
        audioRecorderServiceProvider,
        recordingAmplitudeProvider,
        transcriptionStateProvider,
        TranscriptionState;
import '../../../../shared/providers/easter_eggs_provider.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../agent/data/providers/agent_runtime_provider.dart';
import '../../../agent/domain/runtime/runtime_route.dart';
import '../../../models/data/repositories/model_repository.dart';
import '../controllers/send_acknowledgement.dart';
import '../helpers/attachment_rejection_feedback.dart';
import '../providers/chat_providers.dart';
import '../../../settings/presentation/screens/helper_models_screen.dart';
import 'add_to_chat_sheet.dart';
import 'attachment_preview.dart';
import 'chat_reading_column.dart';
import 'chat_input/agent_autonomy_chip.dart';
import 'chat_input/chat_recording_adapters.dart';
import 'chat_input/composer_insertion.dart';
import 'chat_input/composer_pills.dart';
import 'chat_input/composer_send_shortcut.dart';
import 'chat_input/runtime_composer_autocomplete.dart';
import 'chat_input/runtime_composer_controls.dart';
import 'chat_input/runtime_composer_intent.dart';
import 'chat_input/send_slot.dart';
import '../../../../shared/widgets/composer/hold_to_record_control.dart';
import '../../../../shared/widgets/composer/recording_indicators.dart';
import '../../../../shared/widgets/composer/recording_overlay.dart';
import '../../../../shared/widgets/open_rail/kit/composer_card_frame.dart';
import '../../../../core/config/app_icons.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import '../../../../core/config/typography.dart';

export 'chat_input/composer_insertion.dart';

/// The single action the composer's trailing slot offers right now.
///
/// One slot, one face: an empty composer records, a draft sends, a running
/// generation stops. A mic and a dead send arrow side by side is what this
/// enum exists to make unrepresentable.
enum _ChatComposerAction { mic, send, stop }

class ChatInput extends ConsumerStatefulWidget {
  /// Resolves when the send is accepted, not when its streamed reply finishes.
  final FutureOr<bool> Function(
    String message,
    List<PickedAttachment> attachments, {
    void Function(int conversationId)? onAccepted,
  })
  onSend;

  /// The handoff callback clears submitted files after durable commit; the
  /// future retains the composer busy guard until preparation is finished.
  final Future<bool> Function(
    String audioPath,
    List<PickedAttachment> attachments, {
    void Function(int conversationId)? onAccepted,
  })?
  onSendAudio;
  final VoidCallback? onStop;
  final bool enabled;

  /// Requests initial composer focus only for explicit navigation handoffs.
  final bool autofocus;
  final bool isLoading;
  final bool modelSelected;
  final int? conversationId;

  /// Project draft scope used only before a conversation has an ID.
  final int? draftProjectId;
  final bool dropTarget;

  /// Route-owned acquisition inbox; a standalone composer owns its own state.
  final Object? attachmentOwner;

  /// Native file/image acquisition alongside the text field's ordinary paste.
  final VoidCallback? onPasteAttachments;

  const ChatInput({
    super.key,
    required this.onSend,
    this.onSendAudio,
    this.onStop,
    this.enabled = true,
    this.autofocus = false,
    this.isLoading = false,
    this.modelSelected = true,
    this.conversationId,
    this.draftProjectId,
    this.dropTarget = false,
    this.attachmentOwner,
    this.onPasteAttachments,
  });

  @override
  ConsumerState<ChatInput> createState() => _ChatInputState();
}

class _ChatInputState extends ConsumerState<ChatInput> {
  final _controller = TextEditingController();
  final _focusNode = FocusNode();

  /// Read from the provider rather than constructed here: the provider-built
  /// instance carries the real local-data identity and the app-lock guard that
  /// stops a picker's pause/resume from re-locking the app.
  late final FilePickerService _filePickerService;
  final List<PickedAttachment> _attachments = [];
  PickedAttachment? _recordingAttachment;
  bool _hasText = false;
  bool _isFocused = false;
  bool _autofocusReceived = false;
  bool _autofocusQueued = false;
  bool _agentSubmitting = false;
  bool _actionFocused = false;
  int _draftRevision = 0;
  int _draftRestoreRevision = 0;
  String _draftText = '';
  bool _restoringDraft = false;
  bool _clearingAcceptedDraft = false;

  /// The chat that the open + sheet changes; null while no sheet is open.
  ValueNotifier<int?>? _sheetConversationId;

  /// The Private choice this composer last showed for a chat not yet created.
  bool _newChatPrivate = false;

  // Recording: the gesture, timers and state machine live in the shared
  // composer control; this composer only supplies the recorder and the
  // diagnostics sink.
  late final ChatRecorderPort _recorderPort;
  static const _recordingObserver = ChatRecordingObserver();

  // Runtime v2 slash suggestions. The gate and the skills list are read
  // lazily from these fields, which the latest build keeps current.
  late final RuntimeComposerAutocompleteController _suggestions;
  late final ComposerSendShortcut _sendShortcut;
  bool _suggestionsEnabled = false;
  List<RuntimeComposerSkill> _skills = const [];

  @override
  void initState() {
    super.initState();
    _filePickerService = ref.read(filePickerServiceProvider);
    _controller.addListener(_onTextChanged);
    _suggestions = RuntimeComposerAutocompleteController(
      text: _controller,
      focusNode: _focusNode,
      isEnabled: () => _suggestionsEnabled,
      skills: () => _skills,
    );
    _sendShortcut = ComposerSendShortcut(
      controller: _controller,
      focusNode: _focusNode,
      suggestionsOpen: () => _suggestions.isOpen,
      canSend: () => _canSend && !widget.isLoading,
      send: _submitSend,
    );
    _focusNode.onKeyEvent = _handleKeyEvent;
    // Track focus state for glow effect
    _focusNode.addListener(_onFocusChanged);
    _recorderPort = ChatRecorderPort(ref);
    // Load draft after frame
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadDraft();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _queueAutofocus();
  }

  void _queueAutofocus() {
    if (_autofocusReceived ||
        _autofocusQueued ||
        !widget.autofocus ||
        !widget.enabled) {
      return;
    }
    _autofocusQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _autofocusQueued = false;
      if (!mounted ||
          _autofocusReceived ||
          !widget.autofocus ||
          !widget.enabled ||
          ModalRoute.of(context)?.isCurrent == false) {
        return;
      }
      // Enabling the field must reach its FocusNode before requesting focus.
      // The route keeps the handoff alive across disabled frames and remounts.
      FocusScope.of(context).autofocus(_focusNode);
    });
  }

  void _onFocusChanged() {
    if (_focusNode.hasFocus) _autofocusReceived = true;
    if (_focusNode.hasFocus != _isFocused) {
      setState(() => _isFocused = _focusNode.hasFocus);
    }
  }

  void _onTextChanged() {
    final textChanged = _draftText != _controller.text;
    if (textChanged) {
      final wasUnbound = _isUnboundWord(_draftText);
      _draftText = _controller.text;
      _draftRevision++;
      if (!wasUnbound && _isUnboundWord(_draftText) && !_restoringDraft) {
        ref.read(easterEggsProvider.notifier).trigger(EggId.word, context);
      }
    }
    final hasText = _controller.text.trim().isNotEmpty;
    if (hasText != _hasText) {
      setState(() => _hasText = hasText);
    }
    // The accepted snapshot already owns persistence cleanup.
    if (textChanged && !_clearingAcceptedDraft && !_restoringDraft) {
      _saveDraft();
    }
  }

  String? get _draftKey =>
      widget.conversationId?.toString() ??
      newChatDraftKey(widget.draftProjectId);

  @override
  void didUpdateWidget(covariant ChatInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    _queueAutofocus();
    if (oldWidget.conversationId == null &&
        widget.conversationId == null &&
        oldWidget.draftProjectId != widget.draftProjectId) {
      // Project filters can reuse this composer. The old slot already has
      // every edit; reset the field without writing it into the next slot.
      _restoringDraft = true;
      try {
        _controller.clear();
        // Keep send revisions increasing across project switches so a late
        // acceptance cannot mistake a newer edit for its submitted text.
        _draftRestoreRevision = _draftRevision;
      } finally {
        _restoringDraft = false;
      }
      _loadDraft();
    }
    final createdId = widget.conversationId;
    if (oldWidget.conversationId == null && createdId != null) {
      _bindOpenSheet(createdId);
    }
  }

  /// Gives a + sheet opened before the chat existed the created chat.
  void _bindOpenSheet(int conversationId) {
    final sheetId = _sheetConversationId;
    if (sheetId == null || sheetId.value != null) return;
    // The sheet is in another part of the tree: notifying it now would throw.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // A sheet closed in the meantime has released its notifier.
      if (identical(_sheetConversationId, sheetId)) {
        sheetId.value = conversationId;
      }
    });
  }

  void _loadDraft() {
    if (!mounted) return;
    final draft = ref.read(draftProvider.notifier).getDraft(_draftKey);
    _restoreDraft(draft);
  }

  void _restoreDraft(String draft) {
    if (mounted &&
        _draftRevision == _draftRestoreRevision &&
        draft.isNotEmpty &&
        _controller.text.isEmpty) {
      _restoringDraft = true;
      try {
        _controller.value = TextEditingValue(
          text: draft,
          selection: TextSelection.collapsed(offset: draft.length),
        );
      } finally {
        _restoringDraft = false;
      }
    }
  }

  static bool _isUnboundWord(String text) =>
      text.length <= 32 && text.trim().toLowerCase() == 'unbound';

  void _saveDraft() {
    ref.read(draftProvider.notifier).updateDraft(_draftKey, _controller.text);
  }

  @override
  void dispose() {
    _recorderPort.disposed = true;
    _sendShortcut.dispose();
    _suggestions.dispose();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// A picked command either becomes a chip (Deep research, a skill) or is
  /// written into the draft so its argument can follow (`/learn `).
  void _selectSuggestion(RuntimeComposerSuggestion suggestion) {
    final intent = ref.read(runtimeComposerIntentProvider.notifier);
    switch (suggestion.builtin) {
      case RuntimeComposerBuiltin.deepResearch:
        intent.state = const RuntimeDeepResearchIntent();
        _controller.clear();
      case RuntimeComposerBuiltin.learn ||
          RuntimeComposerBuiltin.refine ||
          RuntimeComposerBuiltin.personality:
        final text = '${suggestion.literal} ';
        _controller.value = TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        );
      case null:
        intent.state = RuntimeSkillIntent(suggestion.name);
        _controller.clear();
    }
    _focusNode.requestFocus();
  }

  /// Stops the chat's running v2 turn (the composer's empty-draft face).
  void _stopRuntimeTurn() {
    final conversationId = widget.conversationId;
    if (conversationId == null) return;
    unawaited(
      runGuardedAction<void>(
        context,
        event: LogEvents.agentRuntimeComposerStopFailed,
        action: () => ref.read(agentRuntimeFacadeProvider).stop(conversationId),
        failureMessage: (l10n) => l10n.hermesStopNotConfirmed,
      ),
    );
  }

  bool get _canSend =>
      (_hasText || _attachments.isNotEmpty) &&
      widget.enabled &&
      !_agentSubmitting;

  /// Suggestions and paste retain priority over the shared desktop shortcut.
  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    final composing = _controller.value.composing;
    if (composing.isValid && !composing.isCollapsed) {
      // The shared guard still ignores composition, but observes key release
      // so the next committed draft is not mistaken for a held shortcut.
      return _sendShortcut.handleKeyEvent(node, event);
    }
    if (widget.enabled &&
        event is KeyDownEvent &&
        SingleActivator(
          LogicalKeyboardKey.keyV,
          meta: PlatformUI.isMacOS,
          control: !PlatformUI.isMacOS,
        ).accepts(event, HardwareKeyboard.instance)) {
      widget.onPasteAttachments?.call();
      // Keep text paste in the field's own editing actions.
      return KeyEventResult.ignored;
    }
    // The v2 slash panel owns arrows, Enter, Tab and Escape while it is
    // open, including on a tablet's hardware keyboard.
    if (_suggestionsEnabled) {
      final handled = handleRuntimeComposerSuggestionKey(
        _suggestions,
        event,
        _selectSuggestion,
      );
      if (handled == KeyEventResult.handled) return handled;
    }

    return _sendShortcut.handleKeyEvent(node, event);
  }

  void _submitSend() {
    if (!_canSend || widget.isLoading) return;
    setState(() => _agentSubmitting = true);
    final watch = Stopwatch()..start();
    final acknowledged = Completer<void>();
    final settlement = _send(onAcknowledged: () => acknowledged.complete())
        .catchError((Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            chatSendFailureEvent(error),
            fields: {
              ...failureReasonFields(
                error,
                fallbackCode: AppErrorCode.chatSendFailed,
              ),
              'elapsedMs': LogValue.elapsed(watch.elapsed),
              'accepted': LogValue.flag(acknowledged.isCompleted),
            },
            error: error,
            stackTrace: stackTrace,
          );
          // A follow-up error cannot undo the durable handoff.
          if (!acknowledged.isCompleted &&
              mounted &&
              (ModalRoute.of(context)?.isCurrent ?? true)) {
            AppFeedback.error(
              context,
              AppLocalizations.of(context)!.failedToSend,
            );
          }
        });
    unawaited(
      waitForSendAcknowledgement(
        Future.any([settlement, acknowledged.future]),
      ).whenComplete(() {
        if (mounted) setState(() => _agentSubmitting = false);
      }),
    );
  }

  Future<void> _send({required VoidCallback onAcknowledged}) async {
    final submittedRevision = _draftRevision;
    final submittedText = _controller.text;
    final text = submittedText.trim();
    final submittedAttachments = List<PickedAttachment>.of(_attachments);
    final submittedIntent = ref.read(runtimeComposerIntentProvider);
    final recording = submittedAttachments
        .where((item) => identical(item, _recordingAttachment))
        .firstOrNull;
    final sendAudio = widget.onSendAudio;
    final sendingAudio = recording != null && sendAudio != null && text.isEmpty;

    final submittedDraftKey = _draftKey;
    final drafts = ref.read(draftProvider.notifier);
    final submittedDraft = drafts.captureSubmittedDraft(submittedDraftKey);
    // An agent composer opened while this is marked cannot carry the text.
    final settled = widget.conversationId == null
        ? drafts.markSending(submittedDraftKey)
        : null;
    var handoffHandled = false;
    void clearAcceptedSnapshot([int? acceptedConversationId]) {
      if (handoffHandled) return;
      handoffHandled = true;
      onAcknowledged();
      if (!sendingAudio) {
        runDetachedAction(
          event: LogEvents.settingsPersistFailed,
          within: InteractionBudgets.storage,
          fields: {'phase': LogValue.token('chat_draft_clear')},
          action: submittedDraft.clear,
        );
      }
      settled?.call();
      if (!mounted ||
          !submittedDraft.isCurrent() ||
          (_draftKey != submittedDraftKey &&
              (acceptedConversationId == null ||
                  widget.conversationId != acceptedConversationId))) {
        return;
      }
      if (!sendingAudio &&
          submittedIntent != null &&
          ref.read(runtimeComposerIntentProvider) == submittedIntent) {
        ref.read(runtimeComposerIntentProvider.notifier).state = null;
      }
      if (!sendingAudio && _draftRevision == submittedRevision) {
        _clearingAcceptedDraft = true;
        try {
          _controller.clear();
        } finally {
          _clearingAcceptedDraft = false;
        }
      }
      setState(() {
        if (submittedAttachments.any(
          (item) => identical(item, _recordingAttachment),
        )) {
          _recordingAttachment = null;
        }
        _attachments.removeWhere(
          (candidate) => submittedAttachments.any(
            (submitted) => identical(candidate, submitted),
          ),
        );
      });
      _focusNode.requestFocus();
    }

    final bool accepted;
    try {
      accepted = sendingAudio
          ? await sendAudio(
              recording.path,
              submittedAttachments
                  .where((item) => !identical(item, recording))
                  .toList(),
              onAccepted: clearAcceptedSnapshot,
            )
          : await widget.onSend(
              text,
              submittedAttachments,
              onAccepted: clearAcceptedSnapshot,
            );
    } finally {
      settled?.call();
    }
    if (accepted) clearAcceptedSnapshot();
    if (!mounted ||
        !submittedDraft.isCurrent() ||
        _draftKey != submittedDraftKey) {
      return;
    }
    _focusNode.requestFocus();
    if (accepted) await ref.read(audioCueServiceProvider).playSend();
  }

  void _removeAttachment(PickedAttachment attachment) {
    if (identical(attachment, _recordingAttachment)) {
      _recordingAttachment = null;
    }
    final discard = attachment.onDiscard;
    if (!_attachments.remove(attachment)) return;
    setState(() {});
    // A submitted snapshot may still be reading its files until handoff.
    if (!_agentSubmitting && discard != null) {
      runDetachedAction(
        event: LogEvents.storageTemporaryFileCleanupDegraded,
        within: InteractionBudgets.storage,
        action: discard,
      );
    }
  }

  void _showAddToChatSheet() {
    final model = ref.read(selectedModelProvider);
    final route = ref.read(runtimeComposerRouteProvider);
    if (widget.conversationId != null) _newChatPrivate = false;
    final sheetId = ValueNotifier<int?>(widget.conversationId);
    _sheetConversationId = sheetId;
    final closed = showAppSheet<void>(
      context: context,
      builder: (context) => AddToChatSheet(
        onPickImage: _pickImagesAfterSheetClose,
        onTakePhoto: _takePhotoAfterSheetClose,
        onPickDocument: () => _pickDocumentsAfterSheetClose(model),
        model: model,
        extraActions: [
          // Deep research needs tools (search, sub-agents), so tool-less
          // models do not offer it.
          if (route == RuntimeRoute.v2Agent)
            RuntimeDeepResearchAction(
              onSelected: () {
                if (!mounted) return;
                ref.read(runtimeComposerIntentProvider.notifier).state =
                    const RuntimeDeepResearchIntent();
                _focusNode.requestFocus();
              },
            ),
          ValueListenableBuilder<int?>(
            valueListenable: sheetId,
            builder: (_, conversationId, _) => RuntimePrivateChatSwitchRow(
              conversationId: conversationId,
              shownUntilRead: _newChatPrivate,
            ),
          ),
        ],
      ),
    );
    // The sheet can outlive this composer, so it releases its own notifier.
    unawaited(
      closed.whenComplete(() {
        if (identical(_sheetConversationId, sheetId)) {
          _sheetConversationId = null;
        }
        sheetId.dispose();
      }),
    );
  }

  void _showAudioTranscriptionUnavailableSnackBar(AppLocalizations l10n) {
    if (!mounted) return;

    final navigator = Navigator.of(context);

    AppFeedback.show(
      context,
      message: l10n.audioTranscriptionNotAvailable,
      level: FeedbackLevel.warning,
      placement: ToastPlacement.aboveComposer,
      actionLabel: l10n.setUp,
      onAction: () {
        if (!navigator.mounted) return;
        navigator.push(
          platformPageRoute(builder: (_) => const HelperModelsScreen()),
        );
      },
    );
  }

  /// [acquire] appends the files it refuses to its `rejections` argument.
  Future<void> _acquireAttachments(
    String source,
    Future<List<PickedAttachment>> Function(
      List<AttachmentRejection> rejections,
    )
    acquire,
  ) async {
    if (!mounted) return;
    final elapsed = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.chatAttachmentActionStarted,
      fields: {'action': LogValue.token(source)},
    );
    try {
      final rejections = <AttachmentRejection>[];
      final attachments = await acquire(rejections);
      AppLogger.instance.event(
        attachments.isEmpty
            ? LogEvents.chatAttachmentActionCancelled
            : LogEvents.chatAttachmentActionOk,
        fields: {
          'action': LogValue.token(source),
          'count': LogValue.count(attachments.length),
          'elapsed': LogValue.elapsed(elapsed.elapsed),
        },
      );
      if (!mounted) return;
      _addAttachments(attachments, rejections: rejections);
    } on Object catch (error) {
      final code = error is PlatformException ? error.code : null;
      final permissionDenied = const {
        'camera_access_denied',
        'photo_access_denied',
        'camera_access_restricted',
        'photo_access_restricted',
        'permission_denied',
        'storage_access_denied',
      }.contains(code);
      AppLogger.instance.event(
        LogEvents.chatAttachmentActionFailed,
        fields: {
          'action': LogValue.token(source),
          'state': LogValue.token(
            permissionDenied
                ? 'permission_denied'
                : code == 'no_available_camera'
                ? 'camera_unavailable'
                : 'picker_failed',
          ),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.operationFileSystemFailed,
          ),
          'elapsed': LogValue.elapsed(elapsed.elapsed),
        },
        error: error,
      );
      if (!mounted) return;
      final l10n = AppLocalizations.of(context)!;
      AppFeedback.warning(
        context,
        code == 'no_available_camera'
            ? l10n.cameraUnavailable
            : permissionDenied
            ? l10n.attachmentPermissionRecovery
            : l10n.agentFailureRecoveryRetryLater,
        placement: ToastPlacement.aboveComposer,
      );
    }
  }

  // These callbacks run after AddToChatSheet has closed. Acquisition never
  // clears the draft or existing attachments, including on cancellation.
  Future<void> _pickImagesAfterSheetClose() => _acquireAttachments(
    'photos',
    (rejections) =>
        _filePickerService.pickMultipleImages(rejections: rejections),
  );

  Future<void> _takePhotoAfterSheetClose() =>
      _acquireAttachments('camera', (_) async {
        final image = await _filePickerService.pickImage(ImageSource.camera);
        return image == null ? [] : [image];
      });

  Future<void> _pickDocumentsAfterSheetClose(UnifiedModel? model) =>
      _acquireAttachments('files', (rejections) {
        final allowedExts = AttachmentCapabilities.allowedDocumentExtensions(
          model,
        ).toList();
        return _filePickerService.pickDocuments(
          allowedExtensions: allowedExts.isNotEmpty ? allowedExts : null,
          rejections: rejections,
        );
      });

  /// [rejections] are the files refused while acquiring [newAttachments];
  /// they join the same notice, so one round never shows two.
  void _addAttachments(
    List<PickedAttachment> newAttachments, {
    List<AttachmentRejection> rejections = const [],
  }) {
    if (newAttachments.isEmpty && rejections.isEmpty) return;

    // Check for duplicates and file size limits
    final validAttachments = <PickedAttachment>[];
    final errors = <String>[];
    if (rejections.isNotEmpty && mounted) {
      final l10n = AppLocalizations.of(context)!;
      errors.addAll(rejections.map((r) => attachmentRejectionLine(l10n, r)));
    }

    for (final attachment in newAttachments) {
      // Check if already added
      if (_attachments.contains(attachment)) continue;

      // Validate file size
      final error = _filePickerService.validateFileSize(attachment);
      if (error != null) {
        errors.add('${attachment.name}: $error');
        continue;
      }

      validAttachments.add(attachment);
    }

    // The request keeps only the newest images, so a message holds at most
    // this many photos; the first ones picked win. Other files are not counted.
    final room =
        AttachmentCapabilities.maxImagesPerMessage -
        _attachments.where((a) => a.isImage).length;
    final accepted = <PickedAttachment>[];
    var imagesTaken = 0;
    var skipped = 0;
    for (final attachment in validAttachments) {
      if (attachment.isImage) {
        if (imagesTaken >= room) {
          skipped++;
          continue;
        }
        imagesTaken++;
      }
      accepted.add(attachment);
    }

    if (mounted && (errors.isNotEmpty || skipped > 0)) {
      final l10n = AppLocalizations.of(context)!;
      final limit = skipped > 0 ? l10n.photosPerMessageLimit(skipped) : null;
      if (errors.isNotEmpty) {
        // Show errors using persistent banner for better visibility. A later
        // toast would clear this banner, so the photo limit joins it.
        final sizeError = errors.length == 1
            ? errors.first
            : l10n.agentFileAddFailures(errors.join('\n'));
        AppFeedback.error(
          context,
          limit == null ? sizeError : '$sizeError\n$limit',
        );
      } else {
        AppFeedback.warning(context, limit!);
      }
    }

    if (accepted.isNotEmpty) {
      setState(() {
        _attachments.addAll(accepted);
      });
    }
  }

  /// Deliver a released recording. Mirrors the tail of the old
  /// `_stopRecording`: a missing path or a composer without an audio handler
  /// is the same visible outcome it always was.
  void _handleRecordingCompleted(String? audioPath) {
    if (audioPath != null && widget.onSendAudio != null) {
      AppLogger.instance.event(
        LogEvents.chatRecordingStateTrace,
        fields: {
          'phase': LogValue.token('send_audio'),
          'hasAudio': LogValue.flag(true),
          'attachmentCount': LogValue.count(_attachments.length),
        },
      );
      // Retain the recording as an existing attachment before admission. A
      // denied/failed preflight leaves it available for the Send action.
      final extension = audioPath.split('.').last.toLowerCase();
      setState(() {
        final attachment = PickedAttachment(
          path: audioPath,
          name: 'voice_message.$extension',
          size: 0, // The sender reads the actual file size before persistence.
          mimeType: extension == 'm4a' ? 'audio/mp4' : 'audio/$extension',
          type: AttachmentType.audio,
        );
        _recordingAttachment = attachment;
        _attachments.add(attachment);
      });
      _submitSend();
    } else {
      final noSpeech =
          audioPath == null &&
          ref.read(audioRecorderServiceProvider).lastRecordingHadNoSpeech;
      AppLogger.instance.event(
        noSpeech
            ? LogEvents.chatRecordingStopDegraded
            : LogEvents.chatRecordingStopFailed,
        fields: {
          'reason': LogValue.token(
            noSpeech
                ? 'no_speech'
                : audioPath == null
                ? 'audio_result_missing'
                : 'audio_handler_missing',
          ),
          'errorCode': LogValue.errorCode(
            noSpeech
                ? AppErrorCode.recordingNoSpeech
                : audioPath == null
                ? AppErrorCode.recordingAudioMissing
                : AppErrorCode.recordingHandlerMissing,
          ),
          'errorRuntimeType': LogValue.errorType(null),
          'phase': LogValue.name(ComposerRecordingPhase.stopping),
          'hasAudio': LogValue.flag(audioPath != null),
          'hasAudioHandler': LogValue.flag(widget.onSendAudio != null),
        },
      );
      AppFeedback.warning(
        context,
        noSpeech
            ? AppLocalizations.of(context)!.noSpeechDetected
            : AppLocalizations.of(context)!.voiceRecordingInterrupted,
        placement: ToastPlacement.aboveComposer,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    ref.listen<String>(conversationDraftProvider(_draftKey), (previous, draft) {
      // Retry clears the same draft owner as the original send. Only mirror
      // that clear if the field still holds the exact prior snapshot.
      if (draft.isEmpty && previous == _controller.text && previous != '') {
        _clearingAcceptedDraft = true;
        try {
          _controller.clear();
        } finally {
          _clearingAcceptedDraft = false;
        }
      } else {
        _restoreDraft(draft);
      }
    });
    if (widget.conversationId == null) {
      _newChatPrivate = ref.watch(runtimePendingPrivateChatProvider);
    }
    final selectedModel = ref.watch(selectedModelProvider);
    final supportsAudio = selectedModel?.supportsAudio ?? false;

    // Check if a helper transcription model is configured
    final helperSettings = ref.watch(helperModelSettingsProvider);
    final hasTranscriptionHelper =
        helperSettings.audioTranscriptionEnabled &&
        helperSettings.audioTranscriptionModelKey != null;
    final canRecord = supportsAudio || hasTranscriptionHelper;

    final inbox = pendingPasteAttachmentsProvider(
      widget.attachmentOwner ?? this,
    );
    ref.listen<List<PickedAttachment>>(inbox, (previous, next) {
      final rejections = ref.read(inbox.notifier).takeRejections();
      if (next.isNotEmpty || rejections.isNotEmpty) {
        _addAttachments(next, rejections: rejections);
      }
      if (next.isNotEmpty) {
        // Clear the pending attachments after consuming
        ref.read(inbox.notifier).state = [];
      }
    });

    // Watch for suggestion chip prefill text
    ref.listen<String>(suggestionPrefillProvider, (previous, next) {
      if (next.isNotEmpty) {
        _controller.text = next;
        _controller.selection = TextSelection.collapsed(offset: next.length);
        _focusNode.requestFocus();
        ref.read(suggestionPrefillProvider.notifier).state = '';
      }
    });

    ref.listen<String>(composerInsertProvider, (previous, next) {
      if (next.isEmpty) return;
      _controller.value = composerValueWithInsertion(
        _controller.value,
        next,
        useCurrentCaret: _focusNode.hasFocus,
      );
      _focusNode.requestFocus();
      ref.read(composerInsertProvider.notifier).state = '';
    });

    // Watch transcription state for THIS conversation only
    final transcriptionState = ref.watch(
      transcriptionStateProvider(widget.conversationId),
    );
    final isTranscribing =
        transcriptionState == TranscriptionState.transcribing;

    // Amplitude drives the waveform only; the recorder writes it through the
    // port adapter while a hold is in flight.
    final amplitude = ref.watch(recordingAmplitudeProvider);

    // Runtime v2: one agent composer. The route picks the per-model control
    // (permission chip or plain web toggle); an active turn keeps the
    // composer open so typing steers it.
    final runtimeRoute = ref.watch(runtimeComposerRouteProvider);
    final conversationId = widget.conversationId;
    final turnActive =
        conversationId != null &&
        ref.watch(
          runtimeTurnStateProvider(
            conversationId,
          ).select((state) => state.value?.active ?? false),
        );
    _skills = ref.watch(runtimeComposerSkillsProvider).value ?? const [];
    ref.listen(runtimeComposerSkillsProvider, (previous, next) {
      _skills = next.value ?? const [];
      _suggestions.refresh();
    });
    _suggestionsEnabled = widget.enabled && !turnActive;
    final runtime = (route: runtimeRoute, turnActive: turnActive);

    return HoldToRecordControl<String>(
      port: _recorderPort,
      observer: _recordingObserver,
      onCompleted: _handleRecordingCompleted,
      builder: (context, recording) {
        // Use a Stack to keep both normal input and recording overlay in the tree.
        // This ensures the mic button's GestureDetector stays
        // mounted during recording,
        // allowing onLongPressEnd to fire when the user releases their finger.
        return Stack(
          children: [
            // Base layer - always in tree, invisible when recording or transcribing
            // This keeps the GestureDetector active to receive onLongPressEnd
            Opacity(
              opacity: (recording.isRecording || isTranscribing) ? 0.0 : 1.0,
              child: IgnorePointer(
                // Ignore NEW touches when recording/transcribing
                ignoring: recording.isRecording || isTranscribing,
                child: _buildNormalInput(l10n, canRecord, recording, runtime),
              ),
            ),
            // Recording overlay on top when active
            if (recording.isRecording)
              Positioned.fill(
                child: _overlayStrip(
                  ComposerRecordingOverlay(
                    amplitude: amplitude,
                    elapsed: recording.elapsed,
                    cancelArmed: recording.cancelArmed,
                    slideOffset: recording.slideOffset,
                    onHorizontalDragUpdate: recording.onHorizontalDragUpdate,
                    onHorizontalDragEnd: recording.onHorizontalDragEnd,
                  ),
                ),
              ),
            // Transcription overlay when processing audio
            if (isTranscribing)
              Positioned.fill(
                child: _overlayStrip(_buildTranscribingOverlay(l10n)),
              ),
          ],
        );
      },
    );
  }

  Widget _overlayStrip(Widget child) => DecoratedBox(
    decoration: BoxDecoration(
      color: context.chroma.canvas,
      border: Border(top: BorderSide(color: context.chroma.borderSubtle)),
    ),
    child: ChatReadingColumn.composer(
      child: SizedBox(height: double.infinity, child: child),
    ),
  );

  /// The strip fills the pane while its content uses the reading column.
  Widget _buildNormalInput(
    AppLocalizations l10n,
    bool canRecord,
    ComposerRecordingHandle recording,
    ({RuntimeRoute? route, bool turnActive}) runtime,
  ) {
    final turnActive = runtime.turnActive;
    return SizedBox(
      width: double.infinity,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Hints sit above the strip's divider so the attachments always
          // keep the same gap to the input card.
          ChatReadingColumn.composer(
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppLayout.composerStripInset,
              ),
              child: RuntimeComposerAutocomplete(
                controller: _suggestions,
                onSelected: _selectSuggestion,
              ),
            ),
          ),
          DecoratedBox(
            decoration: BoxDecoration(
              color: context.chroma.canvas,
              border: Border(
                top: BorderSide(color: context.chroma.borderSubtle, width: 1),
              ),
            ),
            child: ChatReadingColumn.composer(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    // Start below the 1px divider; the tray owns equal padding
                    // above and below the thumbnails, right up to the card.
                    padding: EdgeInsetsDirectional.fromSTEB(
                      AppLayout.composerStripInset,
                      _attachments.isEmpty ? 0 : 1,
                      AppLayout.composerStripInset,
                      0,
                    ),
                    child: AttachmentPreview(
                      attachments: _attachments,
                      onRemove: _removeAttachment,
                    ),
                  ),
                  SafeArea(
                    top: false,
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(
                        AppLayout.composerStripInset,
                        _attachments.isEmpty ? AppSpacing.s : 0,
                        AppLayout.composerStripInset,
                        AppSpacing.m,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          ComposerCardFrame(
                            focused: _isFocused && widget.enabled,
                            replyActive: widget.isLoading || turnActive,
                            dropTarget: widget.dropTarget,
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _textField(l10n, runtime),
                                RuntimeComposerIntentChip(
                                  enabled: widget.enabled,
                                ),
                                Padding(
                                  padding: const EdgeInsetsDirectional.fromSTEB(
                                    8,
                                    0,
                                    6,
                                    6,
                                  ),
                                  child: Row(
                                    children: [
                                      // A running v2 turn accepts text only.
                                      PillIconButton(
                                        icon: AppIcons.add,
                                        onPressed: widget.enabled && !turnActive
                                            ? _showAddToChatSheet
                                            : null,
                                        tooltip: l10n.addToChat,
                                        semanticKey: const ValueKey(
                                          ScenarioKeys.chatAddToChatButton,
                                        ),
                                        badge: _attachments.isNotEmpty
                                            ? '${_attachments.length}'
                                            : null,
                                        rotateOnPress: true,
                                      ),
                                      if (runtime.route == RuntimeRoute.v2Plain)
                                        RuntimePlainWebToggle(
                                          enabled: widget.enabled,
                                        ),
                                      RuntimePrivateChatIndicator(
                                        conversationId: widget.conversationId,
                                        onOpenSettings:
                                            widget.enabled && !turnActive
                                            ? _showAddToChatSheet
                                            : null,
                                      ),
                                      Expanded(child: _toolRowNote(runtime)),
                                      _actionSlot(
                                        l10n,
                                        canRecord,
                                        recording,
                                        turnActive,
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _toolRowNote(({RuntimeRoute? route, bool turnActive}) runtime) {
    // In Agent Mode the autonomy chip replaces the tool note at the start of
    // the spacer.
    if (runtime.route == RuntimeRoute.v2Agent) {
      return Padding(
        padding: const EdgeInsetsDirectional.symmetric(horizontal: 6),
        child: Align(
          alignment: AlignmentDirectional.centerStart,
          child: AgentAutonomyChip(conversationId: widget.conversationId),
        ),
      );
    }
    final l10n = AppLocalizations.of(context)!;
    final tools = <String>[
      if (runtime.route == RuntimeRoute.v2Plain &&
          ref.watch(runtimePlainWebSearchProvider))
        l10n.webSearch,
    ];
    return Padding(
      padding: const EdgeInsetsDirectional.symmetric(horizontal: 6),
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: AnimatedSwitcher(
          duration: AppMotion.accessible(context, AppMotion.med),
          switchInCurve: AppMotion.easeSpring,
          transitionBuilder: (child, animation) => FadeTransition(
            opacity: animation,
            child: ScaleTransition(
              scale: Tween<double>(begin: .8, end: 1).animate(animation),
              alignment: AlignmentDirectional.centerStart.resolve(
                Directionality.of(context),
              ),
              child: child,
            ),
          ),
          child: tools.isEmpty
              ? const SizedBox.shrink(key: ValueKey('none'))
              : Text(
                  tools.join(' · '),
                  key: ValueKey(tools.join('|')),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.metaMono.copyWith(
                    fontSize: 10.5,
                    color: context.chroma.accentInk,
                  ),
                ),
        ),
      ),
    );
  }

  /// The draft field. With runtime v2 on it also carries the slash-command
  /// keys, and during a running turn it invites steering.
  Widget _textField(
    AppLocalizations l10n,
    ({RuntimeRoute? route, bool turnActive}) runtime,
  ) {
    final field = PillTextField(
      controller: _controller,
      focusNode: _focusNode,
      enabled: widget.enabled,
      modelSelected: widget.modelSelected,
      isFocused: _isFocused,
      hintText: !widget.modelSelected
          ? l10n.selectModelToStart
          : runtime.turnActive
          ? l10n.runtimeComposerSteerHint
          : l10n.typeMessage,
      onSubmitted: widget.enabled ? (_) => _submitSend() : null,
      inputFormatters: [_sendShortcut],
    );
    return field;
  }

  /// Which single face the trailing slot wears.
  ///
  /// Same rule as the Hermes composer, plus this surface's extra stop state:
  /// an empty composer records, a draft sends, a running generation stops.
  ///
  /// [holdInFlight] pins the slot to the mic for the whole take — swapping the
  /// mic out from under the finger would unmount the gesture detector the
  /// release has to reach.
  _ChatComposerAction _composerAction({
    required bool holdInFlight,
    required bool turnActive,
  }) {
    if (holdInFlight) return _ChatComposerAction.mic;
    if (widget.isLoading && widget.onStop != null) {
      return _ChatComposerAction.stop;
    }
    if (_canSend) return _ChatComposerAction.send;
    // A running v2 turn: a draft steers it, an empty composer stops it.
    if (turnActive) return _ChatComposerAction.stop;
    if (!_hasText && _attachments.isEmpty && widget.onSendAudio != null) {
      return _ChatComposerAction.mic;
    }
    // Nothing to send and nothing to record with: a disabled send keeps the
    // slot occupied so the pill row never reflows.
    return _ChatComposerAction.send;
  }

  /// The composer's one trailing action: a fixed slot whose face morphs
  /// between the mic and the send/stop button.
  ///
  /// The slot keeps the same bounds in every state, so the row cannot reflow.
  Widget _actionSlot(
    AppLocalizations l10n,
    bool canRecord,
    ComposerRecordingHandle recording,
    bool turnActive,
  ) {
    if (_agentSubmitting) {
      return Semantics(
        label: l10n.sending,
        liveRegion: true,
        child: SizedBox.square(
          key: const ValueKey(ScenarioKeys.chatSendButton),
          dimension: 44,
          child: Center(
            child: SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                value: AppMotion.reduce(context) ? 1 : null,
              ),
            ),
          ),
        ),
      );
    }
    final action = _composerAction(
      holdInFlight: recording.isRecording,
      turnActive: turnActive,
    );
    // A legacy stream stops through its callback; v2 stops through the facade.
    final showsStop = widget.isLoading || (turnActive && !_canSend);
    final onStop = widget.isLoading ? widget.onStop : _stopRuntimeTurn;
    return ChatComposerSendSlot(
      showMic: action == _ChatComposerAction.mic,
      mic: _micFace(l10n, canRecord, recording),
      // Send and stop share a mounted face so their inner morph can finish.
      child: Focus(
        key: const ValueKey('chat-composer-action-focus'),
        canRequestFocus: showsStop ? onStop != null : _canSend,
        onFocusChange: (focused) => setState(() => _actionFocused = focused),
        onKeyEvent: (node, event) {
          if (event is! KeyDownEvent ||
              (event.logicalKey != LogicalKeyboardKey.enter &&
                  event.logicalKey != LogicalKeyboardKey.numpadEnter &&
                  event.logicalKey != LogicalKeyboardKey.space)) {
            return KeyEventResult.ignored;
          }
          if (showsStop) {
            onStop?.call();
          } else {
            _submitSend();
          }
          return KeyEventResult.handled;
        },
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: _actionFocused
                ? Border.all(color: context.chroma.accent, width: 2)
                : null,
            borderRadius: AppRadius.rM,
          ),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            onTap: showsStop
                ? onStop
                : _canSend
                ? _submitSend
                : null,
            child: Center(
              child: Tooltip(
                message: showsStop || !PlatformUI.isDesktop
                    ? ''
                    : composerSendTooltip(l10n.sendMessage),
                child: PillSendButton(
                  key: const ValueKey('chat-composer-send'),
                  isLoading: showsStop,
                  canSend: _canSend,
                  onSend: _submitSend,
                  onStop: onStop,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The mic face, with every gesture callback it has always carried.
  Widget _micFace(
    AppLocalizations l10n,
    bool canRecord,
    ComposerRecordingHandle recording,
  ) {
    final armed = canRecord && widget.enabled && !widget.isLoading;
    return Opacity(
      key: const ValueKey('chat-composer-mic'),
      opacity: canRecord ? 1.0 : 0.4,
      child: PillIconButton(
        icon: AppIcons.micNone,
        onPressed: null,
        onTap: canRecord
            ? (widget.enabled && !widget.isLoading
                  ? () {
                      AppFeedback.info(
                        context,
                        l10n.holdToRecord,
                        placement: ToastPlacement.aboveComposer,
                      );
                    }
                  : null)
            : () => _showAudioTranscriptionUnavailableSnackBar(l10n),
        onLongPressStart: armed ? recording.onLongPressStart : null,
        onLongPressMoveUpdate: armed ? recording.onLongPressMoveUpdate : null,
        onLongPressEnd: armed ? recording.onLongPressEnd : null,
        onLongPressCancel: armed ? recording.onLongPressCancel : null,
        tooltip: canRecord
            ? l10n.holdToRecord
            : l10n.audioTranscriptionNotAvailable,
      ),
    );
  }

  /// Build the transcription overlay UI — flat card with accent tint.
  Widget _buildTranscribingOverlay(AppLocalizations l10n) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 12),
        child: ComposerCardFrame(
          focused: true,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const PulsingTranscriptionIndicator(),
                const SizedBox(width: 12),
                Text(
                  l10n.transcribingAudio,
                  style: AppTypography.rowTitle.copyWith(
                    color: context.chroma.textPrimary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
