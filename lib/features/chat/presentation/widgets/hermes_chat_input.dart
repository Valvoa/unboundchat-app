// SPDX-License-Identifier: MIT
import '../../../e2e/presentation/widgets/agent_identity_scope.dart';
import 'dart:async';
import 'dart:convert';
import 'chat_input/composer_pills.dart';
import 'chat_input/composer_send_shortcut.dart';
import 'chat_input/composer_action_target.dart';

import 'package:flutter/material.dart';
import 'package:desktop_drop/desktop_drop.dart';

import '../../../../core/config/platform_ui.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/storage/owned_file_lock.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../core/local_data/local_data_partition_controller.dart'
    show LocalDataWorkAdmissionException;
import '../../../../l10n/app_localizations.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/lock_overlay.dart';
import '../../../../shared/widgets/composer/hold_to_record_control.dart';
import '../../../../shared/widgets/composer/media_draft_tray.dart';
import '../../../../shared/widgets/composer/recording_overlay.dart';
import '../../../hermes/hermes_command_catalog.dart';
import '../../../hermes/hermes_messenger.dart';
import '../../../hermes/hermes_media.dart';
import '../../../hermes/hermes_rich_message.dart';
import '../../domain/hermes_display_text.dart';
import '../controllers/hermes_send_lifetime.dart';
import '../controllers/send_acknowledgement.dart';
import '../../../../shared/widgets/open_rail/kit/composer_card_frame.dart';
import 'chat_input/send_slot.dart';
import 'chat_reading_column.dart';
import 'hermes_command_autocomplete.dart';
import 'hermes_delivery_status.dart';
import 'hermes_command_help_sheet.dart';

// The media half of this composer — picked drafts, their encrypted-vault
// holds, the hold-to-record take and the batch send — lives in this part.
// A `part`, not a sibling library: every import the Hermes surface uses stays
// declared here, where the kernel architecture test reads them.
// The transcript half of this surface lives in `hermes_message_history.dart`.
// It is re-exported so every existing import of this file keeps resolving
// `HermesMessageHistory` and its controller.
export 'hermes_message_history.dart';

part 'hermes_chat_input_media.dart';
part 'hermes_chat_input_drop.dart';
part 'hermes_chat_input_long_text.dart';

/// The single action the composer's trailing slot offers right now.
///
/// One slot, one face: an empty draft records, a draft sends, an in-flight
/// send waits. Two simultaneous controls is the doubled mic-plus-dead-arrow
/// this enum exists to make unrepresentable.
enum _HermesComposerAction { mic, send, sending }

/// Isolated text, file and voice composer for Hermes messenger conversations.
///
/// Its inputs are deliberately simple values and callbacks. Keeping provider
/// reads out of this widget prevents local-AI, billing, file, and audio state
/// from entering the Hermes surface through a shared composer dependency.
class HermesChatInput extends StatefulWidget {
  const HermesChatInput({
    super.key,
    required this.onSend,
    this.mediaPicker,
    this.attachmentController,
    this.voiceRecorder,
    this.onSendMedia,
    this.onMediaBatchSettled,
    this.onIntentChanged,
    this.interactionRevision = 0,
    this.accountIdentity,
    this.sendScope,
    this.isRouteCurrent,
    this.enabled = true,
    this.disabledMessage,
    this.disabledActionLabel,
    this.onDisabledAction,
    this.disabledActionBusy = false,
    this.blockedReviewMessageId,
    this.deliveryDiagnostics,
    this.onReview,
    this.replyTargetLocalMessageId,
    this.replyTarget,
    this.onCancelReply,
    this.focusRequest = 0,
    this.focusPrefill,
    this.initialText,
    this.onTextChanged,
  });

  final Future<void> Function(String text) onSend;
  final HermesMediaPickerPort? mediaPicker;
  final HermesChatAttachmentController? attachmentController;
  final HermesVoiceRecorderPort? voiceRecorder;
  final Future<void> Function(HermesStoredMedia asset, String caption)?
  onSendMedia;

  /// Opens a saved first-message route after media admission and hold release.
  final VoidCallback? onMediaBatchSettled;
  final VoidCallback? onIntentChanged;
  final int interactionRevision;
  final Object? accountIdentity;
  final Object? sendScope;
  final bool Function()? isRouteCurrent;
  final bool enabled;
  final String? disabledMessage;

  /// One recovery action beside [disabledMessage], such as Restore for an
  /// archived chat. Shown only when both are set.
  final String? disabledActionLabel;
  final VoidCallback? onDisabledAction;

  /// Keeps the recovery action visible while preventing another request.
  final bool disabledActionBusy;
  final int? blockedReviewMessageId;
  final HermesConversationDelivery? deliveryDiagnostics;
  final ValueChanged<int>? onReview;
  final int? replyTargetLocalMessageId;
  final HermesConversationMessage? replyTarget;
  final VoidCallback? onCancelReply;
  final int focusRequest;
  final String? focusPrefill;

  /// The owner's draft, shown without focus when the composer is created.
  final String? initialText;

  /// The person's own edits only; the composer's own clears are not reported.
  final ValueChanged<String>? onTextChanged;

  @override
  State<HermesChatInput> createState() => _HermesChatInputState();
}

class _HermesChatInputState extends State<HermesChatInput>
    with _HermesComposerMedia, _HermesComposerLongText {
  @override
  final _controller = TextEditingController();
  final _focusNode = FocusNode();
  late final HermesCommandAutocompleteController _commandSuggestions;
  final Object _fallbackAccountIdentity = Object();
  final Object _fallbackUiOwner = Object();
  late HermesSendLifetime _sendLifetime;
  late final ComposerSendShortcut _sendShortcut;
  late final AppLifecycleListener _lifecycleListener;
  HermesSendAttempt? _activeAttempt;
  Timer? _mailboxRetry;
  bool Function()? _mailboxIntentCurrent;
  String? _mailboxRetryText;
  bool _mailboxRefused = false;
  int _mailboxFailures = 0;

  void _clearMailboxRefusal() {
    _mailboxRetry?.cancel();
    _mailboxRetry = null;
    _mailboxRefused = false;
    _mailboxIntentCurrent = null;
    _mailboxRetryText = null;
    _mailboxFailures = 0;
  }

  bool _isMailboxFull(Object error) {
    if (error is HermesRuntimeNotReadyException) {
      return _isMailboxFull(error.cause);
    }
    if (error is HermesSendAdmissionException) {
      return _isMailboxFull(error.cause);
    }
    return error is LoggableError &&
        error.errorCode == AppErrorCode.hermesMailboxFull;
  }

  @override
  void _attachmentsChanged() {
    _composerRevision++;
    _clearMailboxRefusal();
  }

  void _rememberMailboxIntent() {
    final account = _accountIdentity;
    final uiOwner = _uiOwner;
    final revision = _composerRevision;
    final interaction = widget.interactionRevision;
    final reply = widget.replyTargetLocalMessageId;
    final text = _controller.text.trim();
    _mailboxRetryText = text;
    // Keep the original refusal's intent across route/lifecycle pauses. Never
    // recapture a newer composer merely because foreground admission returns.
    _mailboxIntentCurrent = () =>
        _ownsRawUi(account, uiOwner) &&
        revision == _composerRevision &&
        interaction == widget.interactionRevision &&
        reply == widget.replyTargetLocalMessageId &&
        text == _controller.text.trim() &&
        _drafts.isEmpty;
  }

  void _retryWhenMailboxHasRoom() {
    _mailboxRetry?.cancel();
    _mailboxRetry = null;
    final intentCurrent = _mailboxIntentCurrent;
    final text = _mailboxRetryText;
    if (intentCurrent == null || text == null || !intentCurrent()) return;
    final route = ModalRoute.of(context);
    final inputAllowed = LockOverlay.captureInputAdmission(context);
    final seconds = (30 * (1 << (_mailboxFailures++).clamp(0, 4))).clamp(
      30,
      300,
    );
    _mailboxRetry = Timer(Duration(seconds: seconds), () {
      _mailboxRetry = null;
      if (!intentCurrent() ||
          !inputAllowed() ||
          (WidgetsBinding.instance.lifecycleState != null &&
              WidgetsBinding.instance.lifecycleState !=
                  AppLifecycleState.resumed) ||
          !(route?.isCurrent ?? true) ||
          !(widget.isRouteCurrent?.call() ?? true) ||
          !widget.enabled) {
        return;
      }
      if (_mediaBusy) {
        _retryWhenMailboxHasRoom();
        return;
      }
      // Replay only the refused text snapshot, never the general Send handler
      // that can upload newly staged files or convert long text into a file.
      unawaited(_sendText(text));
    });
  }

  @override
  int _composerRevision = 0;

  @override
  Object get _accountIdentity =>
      widget.accountIdentity ?? _fallbackAccountIdentity;

  @override
  Object get _uiOwner => widget.sendScope ?? _fallbackUiOwner;

  @override
  void initState() {
    super.initState();
    // A programmatic value fires no `onChanged`, so it is never reported back.
    if (widget.initialText case final text? when text.isNotEmpty) {
      _controller.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
    }
    widget.attachmentController?._host = this;
    _lifecycleListener = AppLifecycleListener(
      onStateChange: (state) {
        if (state != AppLifecycleState.resumed) {
          _mailboxRetry?.cancel();
          _mailboxRetry = null;
        } else if (_mailboxRefused && !_sending && widget.enabled) {
          _retryWhenMailboxHasRoom();
        }
        if (mounted) setState(() {});
      },
    );
    _sendLifetime = _newSendLifetime(_accountIdentity);
    _sendShortcut = ComposerSendShortcut(
      controller: _controller,
      focusNode: _focusNode,
      suggestionsOpen: () => _commandSuggestions.isOpen,
      canSend: () =>
          _composerAction(_controller.text, holdInFlight: _holdInFlight) ==
              _HermesComposerAction.send &&
          _canSend(_controller.text),
      send: () => unawaited(_send()),
    );
    _focusNode.addListener(_focusChanged);
    _commandSuggestions = HermesCommandAutocompleteController(
      text: _controller,
      focusNode: _focusNode,
      isEnabled: () =>
          AgentIdentityScope.profileOf(context).capabilities.slashCommands &&
          widget.enabled &&
          !_sending &&
          !_mediaBusy &&
          _drafts.isEmpty &&
          _activeRecorder == null,
    );
  }

  void _focusChanged() {
    if (mounted) setState(() {});
  }

  HermesSendLifetime _newSendLifetime(Object accountIdentity) =>
      HermesSendLifetime(
        accountIdentity: accountIdentity,
        onOutstandingChanged: () {
          if (mounted) setState(() {});
        },
      );

  @override
  void didUpdateWidget(covariant HermesChatInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.accountIdentity != widget.accountIdentity ||
        !identical(oldWidget.sendScope, widget.sendScope)) {
      _diagnosticWarningKey = null;
    }
    if (oldWidget.accountIdentity != widget.accountIdentity ||
        !identical(oldWidget.sendScope, widget.sendScope) ||
        oldWidget.replyTargetLocalMessageId !=
            widget.replyTargetLocalMessageId ||
        oldWidget.interactionRevision != widget.interactionRevision) {
      _clearMailboxRefusal();
    }
    if (!widget.enabled) {
      _mailboxRetry?.cancel();
      _mailboxRetry = null;
    } else if (!oldWidget.enabled &&
        _mailboxRefused &&
        _mailboxRetry == null &&
        !_sending) {
      _retryWhenMailboxHasRoom();
    }
    if (oldWidget.attachmentController != widget.attachmentController) {
      if (oldWidget.attachmentController?._host == this) {
        oldWidget.attachmentController?._host = null;
      }
      widget.attachmentController?._host = this;
    }
    final oldAccountIdentity =
        oldWidget.accountIdentity ?? _fallbackAccountIdentity;
    if (!widget.enabled && oldWidget.enabled) _cancelMedia();
    if (oldAccountIdentity != _accountIdentity) {
      _cancelMedia();
      _composerRevision++;
      _sendLifetime.dispose();
      _sendLifetime = _newSendLifetime(_accountIdentity);
      _controller.clear();
      _activeAttempt = null;
      _sending = false;
    } else {
      final oldUiOwner = oldWidget.sendScope ?? _fallbackUiOwner;
      if (!identical(oldUiOwner, _uiOwner)) {
        _cancelMedia();
        _composerRevision++;
        _sendLifetime.detachUiOwner(oldUiOwner);
        _activeAttempt = null;
        _sending = false;
      }
    }
    if (oldWidget.replyTargetLocalMessageId !=
            widget.replyTargetLocalMessageId ||
        oldWidget.focusRequest != widget.focusRequest) {
      _composerRevision++;
    }
    if (oldWidget.focusRequest != widget.focusRequest) {
      // Only prefill a composer with nothing to lose. `_composerRevision` was
      // just bumped, so an in-flight send has already lost intent ownership in
      // `_handleSettlement` and can no longer clear what we write here.
      final prefill = widget.focusPrefill;
      if (prefill != null &&
          prefill.isNotEmpty &&
          _controller.text.trim().isEmpty &&
          _drafts.isEmpty &&
          !_sending) {
        _controller.value = TextEditingValue(
          text: prefill,
          selection: TextSelection.collapsed(offset: prefill.length),
        );
      }
      final accountIdentity = _accountIdentity;
      final uiOwner = _uiOwner;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_ownsUi(accountIdentity, uiOwner)) _focusNode.requestFocus();
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The route is read first, unconditionally: it is what registers the
    // dependency that calls this back when the composer stops being current.
    // Guarding the read behind the media state means a composer that was idle
    // on its first dependency pass is never told it lost the route.
    final lostRoute = ModalRoute.of(context)?.isCurrent == false;
    // Staged files count as well as a pick in flight: a composer the user has
    // navigated away from must not keep imported-but-unsent files in the vault.
    if (lostRoute && (_mediaBusy || _drafts.isNotEmpty)) _cancelMedia();
    if (!lostRoute &&
        _mailboxRefused &&
        _mailboxRetry == null &&
        !_sending &&
        widget.enabled) {
      _retryWhenMailboxHasRoom();
    }
  }

  @override
  void dispose() {
    if (widget.attachmentController?._host == this) {
      widget.attachmentController?._host = null;
    }
    _lifecycleListener.dispose();
    _cancelMedia();
    runDetachedAction(
      event: LogEvents.chatRecordingSubscriptionCleanupDegraded,
      within: InteractionBudgets.storage,
      action: _recorderPort.dispose,
    );
    _amplitude.dispose();
    _clearMailboxRefusal();
    _sendLifetime.dispose();
    _sendShortcut.dispose();
    _commandSuggestions.dispose();
    _controller.clear();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final trimmed = _controller.text.trim();
    if (trimmed.runes.length > hermesMaximumTextCharacters) {
      if (_sending || _mediaBusy || !widget.enabled) return;
      await _sendLongText(trimmed);
      return;
    }
    if (_drafts.isNotEmpty) {
      await _sendMediaBatch();
      if (mounted && _drafts.isEmpty) widget.onMediaBatchSettled?.call();
      return;
    }
    if (_mediaBusy) return;
    await _sendText(trimmed);
  }

  Future<void> _sendText(String text) async {
    final replyTargetLocalMessageId = widget.replyTargetLocalMessageId;
    if (text.isEmpty ||
        _sending ||
        !widget.enabled ||
        _sendLifetime.hasOutstandingPayload(text, replyTargetLocalMessageId)) {
      return;
    }
    _mailboxRetry?.cancel();
    final uiOwner = _uiOwner;
    final attempt = _sendLifetime.begin(
      uiOwner: uiOwner,
      text: text,
      replyTargetLocalMessageId: replyTargetLocalMessageId,
      composerRevision: _composerRevision,
      interactionRevision: widget.interactionRevision,
    );
    _activeAttempt = attempt;
    setState(() => _sending = true);
    final actualSettlement = _observeTextSend(() => widget.onSend(text));
    final trackedSettlement = _sendLifetime.track(
      attempt,
      actualSettlement,
      onSettled: _handleSettlement,
    );
    await waitForSendAcknowledgement(
      trackedSettlement,
      within: InteractionBudgets.storage,
    );
  }

  void _handleSettlement(
    HermesSendAttempt attempt,
    HermesSendSettlement outcome,
  ) {
    if (!_ownsRawUi(attempt.accountIdentity, attempt.uiOwner)) return;
    final ownsIntent = attempt.ownsIntent(
      text: _controller.text.trim(),
      replyTargetLocalMessageId: widget.replyTargetLocalMessageId,
      composerRevision: _composerRevision,
      interactionRevision: widget.interactionRevision,
    );
    if (outcome.accepted && ownsIntent) {
      _clearMailboxRefusal();
      _controller.clear();
    } else if (outcome.error case final error?
        when _ownsUi(attempt.accountIdentity, attempt.uiOwner)) {
      if (ownsIntent && _isMailboxFull(error)) {
        _mailboxRefused = true;
        _rememberMailboxIntent();
        _retryWhenMailboxHasRoom();
      } else {
        _clearMailboxRefusal();
        _showSendFailure(error);
      }
    }
    setState(() {
      if (identical(_activeAttempt, attempt)) {
        _activeAttempt = null;
        _sending = false;
      }
    });
  }

  @override
  bool _ownsUi(Object accountIdentity, Object uiOwner) =>
      _ownsRawUi(accountIdentity, uiOwner) &&
      (ModalRoute.of(context)?.isCurrent ?? true) &&
      (widget.isRouteCurrent?.call() ?? true);

  bool _ownsRawUi(Object accountIdentity, Object uiOwner) =>
      mounted &&
      _accountIdentity == accountIdentity &&
      identical(_uiOwner, uiOwner);

  /// Whether the send affordance is live for [draftText].
  ///
  /// Takes the text rather than reading `_controller` so the caller that
  /// rebuilds on every keystroke is honest about its one dependency.
  bool _canSend(String draftText) {
    final trimmed = draftText.trim();
    return widget.enabled &&
        !_sending &&
        !_sendLifetime.hasOutstandingPayload(
          trimmed,
          widget.replyTargetLocalMessageId,
        ) &&
        !_sendingMedia &&
        (_drafts.isNotEmpty || (!_mediaBusy && trimmed.isNotEmpty));
  }

  /// Which single face the trailing slot wears for [draftText].
  ///
  /// Takes its inputs rather than reading them back out of the tree, for the
  /// same reason [_canSend] does: the caller that re-runs on every keystroke
  /// stays honest about what it depends on.
  ///
  /// [holdInFlight] is not a styling input — it pins the slot to the mic for
  /// the whole take. Typing during a hold (the command autocomplete does
  /// exactly that) would otherwise swap the mic out from under the finger and
  /// unmount the gesture detector the release has to reach.
  _HermesComposerAction _composerAction(
    String draftText, {
    required bool holdInFlight,
  }) {
    if (_sending) return _HermesComposerAction.sending;
    if (holdInFlight) return _HermesComposerAction.mic;
    if (draftText.trim().isNotEmpty || _drafts.isNotEmpty) {
      // A media draft with a blank caption is a send, not a recording.
      return _HermesComposerAction.send;
    }
    // Keep recording discoverable even when admission is unavailable. A tap
    // explains the refusal instead of presenting an empty disabled send.
    return _HermesComposerAction.mic;
  }

  @override
  void _showSendFailure(Object error) {
    if (!mounted) return;
    final l10n = AppLocalizations.of(context)!;
    final isUnavailableReply =
        error is HermesMessengerException &&
        error.reason == HermesMessengerFailure.replyTargetUnavailable;
    AppFeedback.error(
      context,
      isUnavailableReply
          ? l10n.hermesReplyTargetUnavailableFailure
          : l10n.failedToSend,
    );
  }

  void _textChanged(String value) {
    if (_mailboxRefused) setState(_clearMailboxRefusal);
    // No `setState`: the only two things in `build` that depend on the draft
    // text live inside a `ValueListenableBuilder` on `_controller`, which the
    // controller notifies directly. Rebuilding the whole composer (media draft
    // row, reply banner, autocomplete host, `AnimatedContainer`, text field,
    // button row) on the keyboard's critical path is what this avoids.
    _composerRevision++;
    widget.onIntentChanged?.call();
    widget.onTextChanged?.call(value);
  }

  void _cancelReply() {
    widget.onCancelReply?.call();
    _focusNode.requestFocus();
  }

  HermesCommandInsertionResult _insertCommand(
    HermesCommandSpec command,
    Object accountIdentity,
    Object uiOwner, {
    bool fromCurrentSheet = false,
  }) {
    if (!AgentIdentityScope.profileOf(context).capabilities.slashCommands ||
        !_ownsRawUi(accountIdentity, uiOwner) ||
        (!fromCurrentSheet && !(widget.isRouteCurrent?.call() ?? true))) {
      return HermesCommandInsertionResult.stale;
    }
    final value = _controller.value;
    final requiresEmpty = command.requiresEmptyDraft;
    if (requiresEmpty && value.text.isNotEmpty) {
      return HermesCommandInsertionResult.draftMustBeEmpty;
    }
    final prefix = command.insertionText;
    final selection = value.selection;
    final shiftedSelection = selection.isValid
        ? selection.copyWith(
            baseOffset: selection.baseOffset + prefix.length,
            extentOffset: selection.extentOffset + prefix.length,
          )
        : TextSelection.collapsed(offset: prefix.length);
    final composing = value.composing;
    final shiftedComposing = composing.isValid && !composing.isCollapsed
        ? TextRange(
            start: composing.start + prefix.length,
            end: composing.end + prefix.length,
          )
        : TextRange.empty;
    _controller.value = value.copyWith(
      text: '$prefix${value.text}',
      selection: shiftedSelection,
      composing: shiftedComposing,
    );
    _composerRevision++;
    widget.onIntentChanged?.call();
    widget.onTextChanged?.call(_controller.text);
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_ownsUi(accountIdentity, uiOwner)) {
        _focusNode.requestFocus();
      }
    });
    return HermesCommandInsertionResult.inserted;
  }

  /// Replaces a partially typed command with the accepted one.
  ///
  /// The autocomplete only ever fires while the whole draft is that partial
  /// command, so replacing is the insertion this surface needs; it still runs
  /// the same owner and route guard as [_insertCommand] so a stale composer
  /// cannot be written to.
  HermesCommandInsertionResult _replaceDraftWithCommand(
    HermesCommandSpec command,
    Object accountIdentity,
    Object uiOwner,
  ) {
    if (!AgentIdentityScope.profileOf(context).capabilities.slashCommands ||
        !_ownsRawUi(accountIdentity, uiOwner) ||
        !(widget.isRouteCurrent?.call() ?? true)) {
      return HermesCommandInsertionResult.stale;
    }
    final text = command.insertionText;
    _controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _commandSuggestions.dismiss();
    _composerRevision++;
    widget.onIntentChanged?.call();
    widget.onTextChanged?.call(text);
    setState(() {});
    if (!_focusNode.hasFocus) _focusNode.requestFocus();
    return HermesCommandInsertionResult.inserted;
  }

  (int, int?, int, int?, bool?)? _diagnosticWarningKey;

  void _reviewBlockedItem(int messageId) {
    final outboxId = widget.deliveryDiagnostics?.blockedReviewOutboxId;
    AppLogger.instance.event(
      LogEvents.uiHermesOutboxReviewObserved,
      fields: {
        'localMessageId': LogValue.ref(LogRef.rowId(messageId)),
        if (outboxId != null) 'outboxId': LogValue.ref(LogRef.rowId(outboxId)),
        'reason': LogValue.token('composer_warning'),
      },
    );
    widget.onReview!(messageId);
  }

  void _observeWarning(int? messageId, int count) {
    final delivery = widget.deliveryDiagnostics;
    final outboxId = delivery?.blockedReviewOutboxId;
    final claimId = delivery?.claimHeadOutboxId;
    final deleted = delivery?.claimHeadMessageDeleted;
    final key = messageId == null
        ? null
        : (messageId, outboxId, count, claimId, deleted);
    if (_diagnosticWarningKey == key) return;
    _diagnosticWarningKey = key;
    if (messageId == null) return;
    AppLogger.instance.event(
      LogEvents.uiHermesOutboxWarningObserved,
      fields: {
        'count': LogValue.count(count),
        if (outboxId != null) 'outboxId': LogValue.ref(LogRef.rowId(outboxId)),
        'localMessageId': LogValue.ref(LogRef.rowId(messageId)),
        if (claimId != null)
          'claimHeadOutboxId': LogValue.ref(LogRef.rowId(claimId)),
        if (deleted != null) 'claimHeadMessageDeleted': LogValue.flag(deleted),
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    // The gesture, its timers and the recorder state machine live in the
    // shared composer control, so this surface records exactly like the local
    // chat composer does. A `Stack` keeps the mic's gesture detector mounted
    // at zero opacity while the overlay is up, which is what lets the release
    // that ends the hold still reach it.
    return HoldToRecordControl<HermesStoredMedia>(
      port: _recorderPort,
      observer: _HermesComposerMedia._recordingObserver,
      onCompleted: _handleRecordingCompleted,
      builder: (context, recording) => Stack(
        children: [
          Opacity(
            opacity: recording.isRecording ? 0.0 : 1.0,
            child: IgnorePointer(
              ignoring: recording.isRecording,
              child: _buildComposer(context, recording),
            ),
          ),
          if (recording.isRecording)
            Positioned.fill(
              child: ValueListenableBuilder<double>(
                valueListenable: _amplitude,
                builder: (context, amplitude, _) => DecoratedBox(
                  decoration: BoxDecoration(
                    color: context.chroma.canvas,
                    border: Border(
                      top: BorderSide(color: context.chroma.borderSubtle),
                    ),
                  ),
                  child: ChatReadingColumn.composer(
                    child: SizedBox(
                      height: double.infinity,
                      child: ComposerRecordingOverlay(
                        amplitude: amplitude,
                        elapsed: recording.elapsed,
                        cancelArmed: recording.cancelArmed,
                        slideOffset: recording.slideOffset,
                        onHorizontalDragUpdate:
                            recording.onHorizontalDragUpdate,
                        onHorizontalDragEnd: recording.onHorizontalDragEnd,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildComposer(
    BuildContext context,
    ComposerRecordingHandle recording,
  ) {
    final l10n = AppLocalizations.of(context)!;
    final delivery = widget.deliveryDiagnostics;
    final blockedReviewMessageId = delivery == null
        ? widget.blockedReviewMessageId
        : delivery.blockedReviewMessageId;
    final reviewCount = delivery?.needsReviewCount ?? 1;
    _observeWarning(blockedReviewMessageId, reviewCount);
    final commandAccountIdentity = _accountIdentity;
    final commandUiOwner = _uiOwner;
    final canChooseMedia =
        widget.enabled &&
        !_mediaBusy &&
        !_sending &&
        widget.replyTargetLocalMessageId == null;
    // End and cancel use the active hold. Only a new hold needs admission.
    final canRecord = canStartVoice || recording.isHolding;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: context.chroma.canvas,
        border: Border(top: BorderSide(color: context.chroma.borderSubtle)),
      ),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          key: const ValueKey('hermes-composer-scroll'),
          primary: false,
          reverse: true,
          child: ChatReadingColumn.composer(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildMediaDrafts(context, l10n),
                  if (_mailboxRefused)
                    HermesDeliveryStatus(
                      placement: HermesDeliveryPlacement.composer,
                      delivery: HermesMessageDelivery(
                        localMessageId: -1,
                        status: HermesMessageDeliveryStatus.notSent,
                        reasonCode: HermesOutboxReasonCode.mailboxFull,
                        canRetry: !_sending && widget.enabled,
                        canCancel: false,
                      ),
                      onRetry: (_) => unawaited(_send()),
                    ),
                  if (widget.replyTargetLocalMessageId != null)
                    _HermesComposerReplyBanner(
                      target: widget.replyTarget,
                      onCancel: widget.onCancelReply == null
                          ? null
                          : _cancelReply,
                    ),
                  if (widget.disabledMessage case final message?)
                    HermesComposerAvailability(
                      message: message,
                      actionLabel: widget.disabledActionLabel,
                      onAction: widget.onDisabledAction,
                      actionBusy: widget.disabledActionBusy,
                    ),
                  if (blockedReviewMessageId != null)
                    HermesReviewBanner(
                      count: reviewCount,
                      onReview: widget.onReview == null
                          ? null
                          : () => _reviewBlockedItem(blockedReviewMessageId),
                    ),
                  HermesCommandAutocomplete(
                    controller: _commandSuggestions,
                    onSelected: (command) => _replaceDraftWithCommand(
                      command,
                      commandAccountIdentity,
                      commandUiOwner,
                    ),
                  ),
                  ComposerCardFrame(
                    focused: _focusNode.hasFocus && widget.enabled,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Focus(
                          canRequestFocus: false,
                          skipTraversal: true,
                          onKeyEvent: _sendShortcut.handleKeyEvent,
                          child: HermesCommandAutocompleteKeys(
                            controller: _commandSuggestions,
                            onSelected: (command) => _replaceDraftWithCommand(
                              command,
                              commandAccountIdentity,
                              commandUiOwner,
                            ),
                            child: PillTextField(
                              textFieldKey: const ValueKey('hermes-text-field'),
                              controller: _controller,
                              focusNode: _focusNode,
                              // Edits belong to the next draft; submission stays
                              // locked until the saved snapshot settles.
                              enabled: widget.enabled,
                              modelSelected: true,
                              isFocused: _focusNode.hasFocus,
                              hintText: l10n.typeMessage,
                              onChanged: _textChanged,
                              inputFormatters: [_sendShortcut],
                              onSubmitted: (_) => _send(),
                              onTapOutside: (_) => _focusNode.unfocus(),
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(8, 0, 6, 6),
                          child: Row(
                            children: [
                              if (widget.mediaPicker != null)
                                Tooltip(
                                  message: l10n.attachFile,
                                  child: PillIconButton(
                                    icon: AppIcons.add,
                                    onPressed: canChooseMedia
                                        ? _chooseFile
                                        : null,
                                    semanticLabel: l10n.attachFile,
                                    badge: _drafts.isEmpty
                                        ? null
                                        : '${_drafts.length}',
                                    rotateOnPress: true,
                                  ),
                                ),
                              if (AgentIdentityScope.profileOf(
                                context,
                              ).capabilities.slashCommands)
                                HermesCommandHelpButton(
                                  onInsert: (command) => _insertCommand(
                                    command,
                                    commandAccountIdentity,
                                    commandUiOwner,
                                  ),
                                  onCurrentSheetInsert: (command) =>
                                      _insertCommand(
                                        command,
                                        commandAccountIdentity,
                                        commandUiOwner,
                                        fromCurrentSheet: true,
                                      ),
                                ),
                              const Spacer(),
                              // Only this entry depends on the draft text, so
                              // only it rebuilds per keystroke. Every other
                              // input of `canSend` still arrives via `setState`,
                              // which re-runs this builder too.
                              ValueListenableBuilder<TextEditingValue>(
                                valueListenable: _controller,
                                builder: (context, value, _) => _actionSlot(
                                  context,
                                  l10n,
                                  draftText: value.text,
                                  canRecord: canRecord,
                                  recording: recording,
                                ),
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
        ),
      ),
    );
  }

  void _explainVoiceAdmission(AppLocalizations l10n) {
    final reason = _voiceAdmissionReason;
    if (reason != null) _recorderPort.reportRefusal(reason);
    AppFeedback.info(
      context,
      reason == null
          ? l10n.holdToRecord
          : _recorderPort.refusalMessage(reason, l10n),
      placement: ToastPlacement.aboveComposer,
    );
  }

  /// The composer's one trailing action: a fixed 44x44 target whose face
  /// morphs between mic, send and the in-flight spinner.
  ///
  /// The `hermes-send-button` key stays on the target in every state, so it is
  /// always mounted, unique and hit-testable; only the child below it swaps.
  Widget _actionSlot(
    BuildContext context,
    AppLocalizations l10n, {
    required String draftText,
    required bool canRecord,
    required ComposerRecordingHandle recording,
  }) {
    final canSend = _canSend(draftText);
    final action = _composerAction(draftText, holdInFlight: _holdInFlight);
    final face = _actionFace(
      l10n,
      action,
      canSend: canSend,
      canRecord: canRecord,
      recording: recording,
    );
    return ComposerActionTarget(
      key: const ValueKey('hermes-send-button'),
      onActivate: switch (action) {
        _HermesComposerAction.sending => null,
        _HermesComposerAction.send => canSend ? _send : null,
        _HermesComposerAction.mic => () => _explainVoiceAdmission(l10n),
      },
      // An in-flight send is a state, not a morph: the spinner sits outside
      // the switcher so it appears and disappears the instant `_sending`
      // flips, exactly as it did before this slot learned to morph. Leaving it
      // inside would keep a running progress indicator mounted under
      // `hermes-send-button` for the whole switch-out, which the send-lifetime
      // tests read as a send still in flight. Only mic <-> send animates.
      child: action == _HermesComposerAction.sending
          ? face
          : ChatComposerSendSlot(
              showMic: action == _HermesComposerAction.mic,
              mic: face,
              child: face,
            ),
    );
  }

  /// Whether a hold-to-record take currently owns the slot.
  bool get _holdInFlight => _activeRecorder != null;

  Widget _actionFace(
    AppLocalizations l10n,
    _HermesComposerAction action, {
    required bool canSend,
    required bool canRecord,
    required ComposerRecordingHandle recording,
  }) {
    // The key rides the face, never the target above it, so the switcher can
    // never hold two widgets carrying `hermes-send-button`.
    final key = ValueKey(action);
    return switch (action) {
      _HermesComposerAction.sending => SizedBox.square(
        key: key,
        dimension: 20,
        child: const CircularProgressIndicator(strokeWidth: 2),
      ),
      _HermesComposerAction.send => Tooltip(
        key: key,
        message: composerSendTooltip(l10n.sendMessage),
        child: PillSendButton(
          isLoading: false,
          canSend: canSend,
          onSend: _send,
        ),
      ),
      _HermesComposerAction.mic => Tooltip(
        key: key,
        message: l10n.hermesRecordVoice,
        triggerMode: TooltipTriggerMode.manual,
        child: Semantics(
          hint: _voiceAdmissionReason != null && !recording.isHolding
              ? _recorderPort.refusalMessage(_voiceAdmissionReason!, l10n)
              : null,
          child: PillIconButton(
            icon: AppIcons.micNone,
            iconColor: !canStartVoice && !recording.isHolding
                ? context.chroma.textDisabled
                : null,
            semanticLabel: l10n.hermesRecordVoice,
            onTap: () => _explainVoiceAdmission(l10n),
            onLongPressStart: canRecord ? recording.onLongPressStart : null,
            onLongPressMoveUpdate: canRecord
                ? recording.onLongPressMoveUpdate
                : null,
            onLongPressEnd: canRecord ? recording.onLongPressEnd : null,
            onLongPressCancel: canRecord ? recording.onLongPressCancel : null,
          ),
        ),
      ),
    };
  }
}

class _HermesComposerReplyBanner extends StatelessWidget {
  const _HermesComposerReplyBanner({required this.target, this.onCancel});

  final HermesConversationMessage? target;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final colors = Theme.of(context).colorScheme;
    final currentTarget = target;
    final isUser = currentTarget?.message.role == MessageRole.user;
    return Container(
      key: const ValueKey('hermes-reply-banner'),
      margin: const EdgeInsets.only(bottom: AppSpacing.s),
      padding: const EdgeInsetsDirectional.only(start: AppSpacing.m),
      decoration: BoxDecoration(
        color: colors.surfaceContainer,
        borderRadius: AppRadius.rM,
        border: BorderDirectional(
          start: BorderSide(color: context.chroma.accent, width: 3),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.s),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    currentTarget == null
                        ? l10n.hermesOriginalMessageUnavailable
                        : isUser
                        ? l10n.hermesReplyingToYou
                        : l10n.agentReplyingTo(
                            AgentIdentityScope.nameOf(context),
                          ),
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: context.chroma.accentInk,
                    ),
                  ),
                  Text(
                    currentTarget == null
                        ? l10n.hermesOriginalMessageUnavailable
                        : isUser
                        ? currentTarget.message.content
                        : hermesAssistantDisplayText(
                            currentTarget.message.content,
                          ),
                    maxLines: currentTarget == null ? null : 2,
                    overflow: currentTarget == null
                        ? null
                        : TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
          IconButton(
            key: const ValueKey('hermes-cancel-reply'),
            onPressed: onCancel,
            tooltip: l10n.hermesCancelReplyAction,
            icon: const Icon(Icons.close),
          ),
        ],
      ),
    );
  }
}
