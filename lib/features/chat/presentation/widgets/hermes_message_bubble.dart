// SPDX-License-Identifier: MIT
part of 'hermes_message_history.dart';

class _HermesMessageBubble extends StatefulWidget {
  const _HermesMessageBubble({
    super.key,
    required this.message,
    this.mediaEnabled = false,
    this.mediaExportScope,
    this.delivery,
    this.deliveryKey,
    this.onRetry,
    this.onCancel,
    this.onSendAgain,
    this.onDiscard,
    this.searchTarget,
    this.highlightQuery,
    this.canReply = false,
    this.canReplyListenable,
    this.onReply,
    this.onOpenReplyTarget,
    this.onAnswerPrompt,
    this.onPromptOtherSubmitted,
    this.onPromptSendSelectionText,
    required this.promptOwner,
    this.conversationAddress,
    this.showHeader = true,
    this.cronDelivery,
    this.buttons,
    this.presses = const {},
    this.deliveries = const {},
    this.onSendButton,
    this.uiBlockEnabled = false,
    this.presentation = const HermesAnswerPresentation(),
  });

  /// Whether this message opens a Hermes block and draws the sender header.
  final bool showHeader;
  final bool uiBlockEnabled;
  final HermesCronDelivery? cronDelivery;
  final HermesButtonsExtraction? buttons;
  final Map<int, HermesButtonPress> presses;
  final Map<int, HermesMessageDelivery> deliveries;
  final Future<bool> Function(int, String)? onSendButton;

  /// Classified once here, by the transcript, and shared with the body widget
  /// so the chrome and the body can never disagree about this message.
  final HermesBodyPresentation presentation;

  final HermesConversationMessage message;
  final bool mediaEnabled;
  final HermesMediaExportScope? mediaExportScope;
  final HermesMessageDelivery? delivery;
  final GlobalKey? deliveryKey;
  final ValueChanged<int>? onRetry;
  final ValueChanged<int>? onCancel;
  final ValueChanged<int>? onSendAgain;
  final ValueChanged<int>? onDiscard;
  final SearchNavigationTarget? searchTarget;
  final String? highlightQuery;
  final bool canReply;

  /// Live send admission updates controls without rebuilding the transcript.
  final ValueListenable<bool>? canReplyListenable;
  final ValueChanged<HermesConversationMessage>? onReply;
  final ValueChanged<int>? onOpenReplyTarget;
  final HermesPromptAnswerCallback? onAnswerPrompt;
  final HermesPromptOtherCallback? onPromptOtherSubmitted;
  final HermesPromptSendTextCallback? onPromptSendSelectionText;
  final Object promptOwner;
  final HermesConversationAddress? conversationAddress;

  @override
  State<_HermesMessageBubble> createState() => _HermesMessageBubbleState();
}

class _HermesMessageBubbleState extends State<_HermesMessageBubble> {
  Object? _bodyInputs;
  Widget? _bodyWidget;
  String? _sendSurfaceSource;
  bool _hasSendSurface = false;

  @override
  void didUpdateWidget(covariant _HermesMessageBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.message, widget.message) ||
        !identical(oldWidget.promptOwner, widget.promptOwner) ||
        oldWidget.conversationAddress != widget.conversationAddress) {
      _bodyInputs = null;
      _bodyWidget = null;
    }
  }

  // A status row changes the list's height. Reusing the exact body widget
  // avoids rebuilding Markdown/selection for unchanged text at each layout.
  // Inherited theme, locale and text-scale changes still reach its element.
  bool get _replyAllowed => widget.canReplyListenable?.value ?? true;

  Widget _replyControl(Widget Function(bool) builder) {
    final source = widget.canReplyListenable;
    return source == null
        ? builder(true)
        : ValueListenableBuilder<bool>(
            valueListenable: source,
            builder: (context, allowed, child) => builder(allowed),
          );
  }

  Widget _richContent({
    required String body,
    required SearchNavigationTarget? searchTarget,
    required bool showOriginal,
  }) {
    if (_sendSurfaceSource != body) {
      _sendSurfaceSource = body;
      _hasSendSurface = mayContainUiBlocks(Utf16Sanitizer.repair(body));
    }
    Widget render(bool allowed) => _richContentFor(
      body: body,
      searchTarget: searchTarget,
      showOriginal: showOriginal,
      allowed: allowed,
    );
    return _hasSendSurface ? _replyControl(render) : render(true);
  }

  Widget _richContentFor({
    required bool allowed,
    required String body,
    required SearchNavigationTarget? searchTarget,
    required bool showOriginal,
  }) {
    if (_sendSurfaceSource != body) {
      _sendSurfaceSource = body;
      _hasSendSurface = mayContainUiBlocks(Utf16Sanitizer.repair(body));
    }
    final canSend =
        allowed &&
        _hasSendSurface &&
        !showOriginal &&
        widget.uiBlockEnabled &&
        widget.onSendButton != null;
    final inputs = (
      widget.message,
      widget.promptOwner,
      widget.conversationAddress,
      widget.searchTarget,
      widget.highlightQuery,
      body,
      canSend,
      widget.onSendButton,
      widget.onAnswerPrompt,
      widget.onPromptOtherSubmitted,
      widget.onPromptSendSelectionText,
      widget.presentation,
      widget.cronDelivery,
      widget.buttons,
      showOriginal,
    );
    if (inputs != _bodyInputs) {
      _bodyInputs = inputs;
      _bodyWidget = HermesRichMessageContent(
        message: widget.message,
        promptOwner: widget.promptOwner,
        conversationAddress: widget.conversationAddress,
        searchTarget: searchTarget,
        highlightQuery: widget.highlightQuery,
        contentOverride: body,
        onUiBlockSend: canSend ? _sendUiReply : null,
        onAnswerPrompt: widget.onAnswerPrompt,
        onPromptOtherSubmitted: widget.onPromptOtherSubmitted,
        onPromptSendSelectionText: widget.onPromptSendSelectionText,
        presentation: showOriginal
            ? const HermesAnswerPresentation()
            : widget.presentation,
      );
    }
    return _bodyWidget!;
  }

  /// Whether this message actually carries an attachment.
  ///
  /// The transcript has no media provider of its own — by design, the Hermes
  /// surface must not grow one — so the media bubble, which already watches
  /// that stream, reports the bit back up. It starts false and flips at most
  /// once per message, which is why the body slot below is chosen from
  /// `mediaEnabled` and not from this: a slot that changed widget type when
  /// the answer arrived would remount the reporter and never settle.
  bool _hasMedia = false;

  void _handleHasMedia(bool hasMedia) {
    if (_hasMedia == hasMedia || !mounted) return;
    setState(() => _hasMedia = hasMedia);
  }

  Future<bool> _sendUiReply(String text) async {
    if (!_replyAllowed ||
        !widget.uiBlockEnabled ||
        widget.onSendButton == null) {
      return false;
    }
    if (isHermesStockCommand(text)) {
      final l10n = AppLocalizations.of(context)!;
      final agentName = AgentIdentityScope.nameOf(context);
      final confirmed = await showAppDialog<bool>(
        context: context,
        builder: (context) => SimpleDialog(
          title: Text(l10n.agentButtonConfirmTitle(agentName)),
          contentPadding: const EdgeInsets.all(AppSpacing.l),
          children: [
            Text(l10n.agentButtonConfirmBody(agentName)),
            const SizedBox(height: AppSpacing.m),
            SelectableText(text, style: AppTypography.mono),
            const SizedBox(height: AppSpacing.l),
            OverflowBar(
              alignment: MainAxisAlignment.end,
              spacing: AppSpacing.s,
              children: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: Text(l10n.cancel),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: Text(l10n.hermesButtonConfirmSend),
                ),
              ],
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return false;
    }
    // A new answer or delivery change may arrive while confirmation is open.
    if (!_replyAllowed || !widget.uiBlockEnabled) return false;
    return await widget.onSendButton?.call(widget.message.message.id, text) ??
        false;
  }

  @override
  Widget build(BuildContext context) {
    final message = widget.message;
    final ordinaryMessage = message.message;
    final isUser = ordinaryMessage.role == MessageRole.user;
    final cron = widget.cronDelivery;
    final cleanedBody =
        widget.buttons?.body ?? cron?.body ?? ordinaryMessage.content;
    var body = cleanedBody;
    var searchTarget = widget.searchTarget;
    var showOriginal = false;
    final range = searchTarget?.contentRange;
    if (cron != null && range != null && range is! RenderedSearchTextRange) {
      if (range.start >= cron.bodyStart &&
          range.end <= cron.bodyStart + cron.body.length) {
        searchTarget = SearchNavigationTarget(
          conversationId: searchTarget!.conversationId,
          messageId: searchTarget.messageId,
          query: searchTarget.query,
          contentRange: range.shift(-cron.bodyStart),
        );
      } else {
        body = ordinaryMessage.content;
        showOriginal = true;
      }
    }
    final adjustedRange = searchTarget?.contentRange;
    if (!showOriginal &&
        widget.buttons != null &&
        adjustedRange != null &&
        adjustedRange.end > cleanedBody.length) {
      body = ordinaryMessage.content;
      searchTarget = widget.searchTarget;
      showOriginal = true;
    }
    // Stock machinery, not an answer: it keeps its place in the transcript
    // but loses the chrome that gives a real reply its weight.
    final presentation = widget.presentation;
    // Steps with the model's words between them still read, and act, like an
    // answer: only a bubble of nothing but steps drops the chrome.
    final mixedActivity =
        presentation is HermesActivityPresentation &&
        presentation.activity.hasProse;
    final isActivity =
        presentation is HermesActivityPresentation && !mixedActivity;
    final isLifecycleAck =
        widget.presentation is HermesLifecycleAckPresentation;
    final hasTextBody =
        body.isNotEmpty || message.prompt != null || message.reply != null;
    // Assistant captions stay with their media. User text keeps the ordinary
    // gradient bubble below the attachment.
    final mediaOwnsCaption =
        !isUser && _hasMedia && message.prompt == null && !showOriginal;
    final grouped = !isUser && !isLifecycleAck && !widget.showHeader;
    // Stock's three lifecycle reactions are delivery bookkeeping, not
    // sentiment: the relay sets them on the OWNER's message and never removes
    // `✅`, so drawn as chips they leave a permanent emoji under every answered
    // message. They fold into one glyph in the timestamp row instead.
    // Everything else — an unknown emoji, or any reaction on a Hermes message
    // — still renders exactly as before.
    final foldable = isUser;
    final chipReactions = hermesNonLifecycleReactions(
      message.reactions,
      emojiOf: (reaction) => reaction.emoji,
      foldable: (reaction) =>
          foldable && reaction.actor == HermesReactionActor.hermes,
    );
    final turnGlyph = !isUser || widget.delivery?.recoveryState != null
        ? null
        : _HermesTurnGlyph.resolve(
            context,
            messageId: ordinaryMessage.id,
            status: widget.delivery?.status,
            signal: hermesTurnSignal(
              message.reactions
                  .where(
                    (reaction) => reaction.actor == HermesReactionActor.hermes,
                  )
                  .map((reaction) => reaction.emoji),
            ),
          );
    final time = formatChatMessageTime(context, ordinaryMessage.createdAt);
    final bodyContent = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (message.reply case final reply?) ...[
          _HermesReplyPreview(
            reply: reply,
            onOpen: reply.targetMessage == null
                ? null
                : () => widget.onOpenReplyTarget?.call(reply.targetMessage!.id),
          ),
          const SizedBox(height: AppSpacing.s),
        ],
        if (!isUser && widget.mediaEnabled)
          HermesMediaBubble(
            localMessageId: ordinaryMessage.id,
            exportScope: widget.mediaExportScope,
            caption: mediaOwnsCaption ? body : '',
            captionFormat: message.textFormat,
            onHasMedia: _handleHasMedia,
          ),
        if (!mediaOwnsCaption && (body.isNotEmpty || message.prompt != null))
          _richContent(
            body: body,
            searchTarget: searchTarget,
            showOriginal: showOriginal,
          ),
      ],
    );
    final content = PlatformUI.isDesktop
        ? bodyContent
        : SelectionArea(child: bodyContent);
    return Align(
      alignment: isUser
          ? AlignmentDirectional.centerEnd
          : AlignmentDirectional.centerStart,
      child: Container(
        constraints: BoxConstraints(
          maxWidth: isUser
              ? (PlatformUI.isDesktop
                    ? math.min(MediaQuery.sizeOf(context).width * 0.86, 720)
                    : MediaQuery.sizeOf(context).width * 0.86)
              : double.infinity,
        ),
        margin: EdgeInsetsDirectional.only(
          start: isUser ? 48 : 0,
          end: AppSpacing.s,
          // A grouped continuation sits close to the message it continues;
          // the gap that separates blocks is carried by the block opener.
          top: grouped ? 0 : AppSpacing.xs,
          bottom: AppSpacing.xs,
        ),
        child: Column(
          crossAxisAlignment: isUser
              ? CrossAxisAlignment.end
              : CrossAxisAlignment.start,
          children: [
            if (!isUser &&
                (!isLifecycleAck || cron?.jobId != null) &&
                widget.showHeader)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.s),
                child: Semantics(
                  container: cron?.jobId != null,
                  label: cron?.jobId == null
                      ? null
                      : '${AgentIdentityScope.nameOf(context)}, ${AppLocalizations.of(context)!.hermesScheduledDeliveryLabel(cron!.jobName)}',
                  excludeSemantics: cron?.jobId != null,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const HermesSenderMark(),
                      const SizedBox(width: AppSpacing.s),
                      Text(
                        AgentIdentityScope.nameOf(context),
                        style: AppTypography.supporting.copyWith(
                          color: context.chroma.textTertiary,
                        ),
                      ),
                      if (cron?.jobId != null) ...[
                        Text(
                          ' · ',
                          style: AppTypography.supporting.copyWith(
                            color: context.chroma.textTertiary,
                          ),
                        ),
                        Icon(
                          AppIcons.schedule,
                          size: 12,
                          color: context.chroma.textTertiary,
                        ),
                        const SizedBox(width: AppSpacing.xs),
                        Flexible(
                          child: Text(
                            cron!.jobName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.supporting.copyWith(
                              color: context.chroma.textTertiary,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            if (isUser && widget.mediaEnabled)
              HermesMediaBubble(
                localMessageId: ordinaryMessage.id,
                exportScope: widget.mediaExportScope,
                sending:
                    widget.delivery?.status ==
                    HermesMessageDeliveryStatus.sending,
                onHasMedia: _handleHasMedia,
              ),
            if (isUser && hasTextBody)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                decoration: BoxDecoration(
                  gradient: context.chroma.bubbleGradient,
                  borderRadius: const BorderRadiusDirectional.only(
                    topStart: Radius.circular(20),
                    topEnd: Radius.circular(20),
                    bottomStart: Radius.circular(20),
                    bottomEnd: Radius.circular(8),
                  ),
                  border: Border.all(color: context.chroma.bubbleBorder),
                ),
                child: content,
              )
            // `mediaEnabled`, not "has media": the media bubble lives inside
            // `content` and must keep the same slot across the frame where it
            // answers whether this message has an attachment at all.
            else if (hasTextBody || widget.mediaEnabled)
              DefaultTextStyle.merge(
                style: AppTypography.chatBody.copyWith(
                  color: context.chroma.textPrimary,
                ),
                child: content,
              ),
            if (!showOriginal && widget.buttons?.rows.isNotEmpty == true)
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.s),
                child: _replyControl(
                  (allowed) => HermesMessageButtonsBar(
                    rows: widget.buttons!.rows,
                    targetLocalMessageId: ordinaryMessage.id,
                    canReply: widget.canReply && allowed,
                    presses: widget.presses,
                    deliveries: widget.deliveries,
                    onSend: widget.onSendButton,
                    onRetry: allowed ? widget.onRetry : null,
                  ),
                ),
              ),
            Padding(
              padding: EdgeInsets.only(
                top: AppSpacing.xs,
                left: isUser ? 0 : AppSpacing.xs,
                right: isUser ? AppSpacing.xs : 0,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    time,
                    style: TextStyle(
                      fontSize: 11,
                      color: context.chroma.textDisabled,
                    ),
                  ),
                  if (turnGlyph != null) ...[
                    const SizedBox(width: AppSpacing.xs),
                    turnGlyph,
                  ],
                ],
              ),
            ),
            // A picture is a message the owner can answer, so the row stays
            // even with an empty caption. `text` is what the row acts on, so
            // passing the caption (empty for a bare picture) is also what
            // drops Copy and the text-Share from it: there is nothing to copy.
            // Saving or sharing the FILE lives on the picture itself — tap for
            // the viewer, long-press for the menu. A prompt card is the
            // exception that gets no row at all: it carries its own buttons,
            // and chips under them read as another set of answers. Reply is
            // for Hermes only — there is no one to send your own words back to.
            if (!isActivity && !isLifecycleAck && message.prompt == null)
              _replyControl(
                (allowed) => HermesMessageActions(
                  messageId: ordinaryMessage.id,
                  isUser: isUser,
                  // Copy and Share act on the words, never on a raw signature.
                  text: mixedActivity
                      ? presentation.activity.proseText
                      : cleanedBody,
                  onReply:
                      allowed &&
                          !isUser &&
                          widget.canReply &&
                          widget.onReply != null
                      ? () => widget.onReply!(message)
                      : null,
                ),
              ),
            if (chipReactions.isNotEmpty)
              _HermesReactionSnapshot(reactions: chipReactions),
            if (isUser && widget.delivery != null) ...[
              const SizedBox(height: AppSpacing.xs),
              _replyControl(
                (allowed) => HermesDeliveryStatus(
                  key: widget.deliveryKey,
                  delivery: widget.delivery!,
                  onRetry: allowed ? widget.onRetry : null,
                  onCancel: widget.onCancel,
                  onSendAgain: allowed ? widget.onSendAgain : null,
                  onDiscard: allowed ? widget.onDiscard : null,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _HermesReplyPreview extends StatelessWidget {
  const _HermesReplyPreview({required this.reply, this.onOpen});

  final HermesReplyReference reply;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final colors = Theme.of(context).colorScheme;
    final target = reply.targetMessage;
    final label = target == null
        ? l10n.hermesOriginalMessageUnavailable
        : target.role == MessageRole.user
        ? l10n.hermesReplyingToYou
        : l10n.agentReplyingTo(AgentIdentityScope.nameOf(context));
    final preview = target == null
        ? l10n.hermesOriginalMessageUnavailable
        : target.role == MessageRole.assistant
        ? hermesAssistantDisplayText(target.content)
        : target.content;
    return Semantics(
      button: onOpen != null,
      label: onOpen == null ? label : l10n.hermesGoToOriginalMessage,
      child: Material(
        color: colors.surfaceContainer,
        borderRadius: AppRadius.rM,
        child: InkWell(
          key: ValueKey('hermes-reply-preview-${reply.relayMessageId}'),
          onTap: onOpen,
          borderRadius: AppRadius.rM,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 44),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.m,
                vertical: AppSpacing.s,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    label,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: context.chroma.accentInk,
                    ),
                  ),
                  Text(
                    preview,
                    maxLines: target == null ? null : 3,
                    overflow: target == null ? null : TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
