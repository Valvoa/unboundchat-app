// SPDX-License-Identifier: MIT
part of 'chat_screen.dart';

/// UI admission is independent of durable streaming ownership. A retained
/// hidden route cannot acquire content or select a model for its successor.
extension _ChatUiLifetime on _ChatScreenState {
  void _recordFirstMessageFrame(int messageCount) {
    ChatTransitionDiagnostics.messagesReady(
      context,
      engine: 'local',
      messageCount: messageCount,
    );
  }

  Iterable<String> _audioPaths(List<PickedAttachment> attachments) =>
      attachments
          .where((item) => item.type == AttachmentType.audio)
          .map((item) => item.path);

  Future<bool> _sendText(
    AppLocalizations l10n,
    String content,
    List<PickedAttachment> attachments, {
    void Function(int conversationId)? onAccepted,
    int? resendUserMessageId,
  }) => _chatSender.keepPrivateChoice(
    _audioPaths(attachments),
    () => _sendWithFreeTierAdmission(
      l10n,
      () => _chatSender.sendText(
        l10n,
        content,
        attachments,
        onAccepted: onAccepted,
        resendUserMessageId: resendUserMessageId,
      ),
    ),
  );

  void _initializeUiOwnership() {
    _uiSubscriptions.add(
      ref.listenManual(localDataIdentityProvider, (_, _) {
        _uiGeneration++;
      }),
    );
    _uiSubscriptions.add(
      ref.listenManual(localDataPartitionAccessProvider, (_, _) {
        _uiGeneration++;
      }),
    );
    _uiSubscriptions.add(
      ref.listenManual(selectedModelKeyProvider, (_, _) {
        _modelChoiceRevision++;
      }),
    );
    _uiSubscriptions.add(
      ref.listenManual(pendingSystemPromptProvider, (_, _) {
        _promptChoiceRevision++;
      }),
    );
  }

  void _updateUiRoute() {
    final route = ModalRoute.of(context);
    final current = route?.isCurrent ?? true;
    if (route != _uiRoute || current != _uiRouteCurrent) {
      final returning = !_uiRouteCurrent && current;
      _uiGeneration++;
      _uiRoute = route;
      _uiRouteCurrent = current;
      if (returning) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _uiRouteCurrent) _attachStreamingObservers();
        });
      }
    }
  }

  bool Function() _captureUiAdmission() {
    final generation = _uiGeneration;
    final identity = ref.read(localDataIdentityProvider);
    final barrier = ref.read(localDataWorkAdmissionBarrierProvider);
    final graphGeneration = barrier.graphGeneration;
    final conversation = _conversationId;
    final route = _uiRoute;
    final inputAllowed = LockOverlay.captureInputAdmission(context);
    return () =>
        mounted &&
        generation == _uiGeneration &&
        conversation == _conversationId &&
        (route?.isCurrent ?? true) &&
        inputAllowed() &&
        barrier.isCurrentGeneration(identity, graphGeneration) &&
        ref.read(localDataIdentityProvider) == identity &&
        ref.read(localDataPartitionAccessProvider) ==
            LocalDataPartitionAccess.ready;
  }

  Widget _shortcutScope(Widget child) => RuntimeContinuationScope(
    send: (conversationId, text) async {
      if (conversationId != _conversationId || !_captureUiAdmission()()) {
        return false;
      }
      return _sendUiBlock(text);
    },
    child: _OpenConversationReadScope(
      conversationId: _conversationId,
      admitted: _readAdmitted,
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: (_, event) {
          if (event is! KeyDownEvent || !_captureUiAdmission()()) {
            return KeyEventResult.ignored;
          }
          final modifier =
              HardwareKeyboard.instance.isControlPressed ||
              HardwareKeyboard.instance.isMetaPressed;
          if (modifier && event.logicalKey == LogicalKeyboardKey.keyF) {
            _toggleSearch();
            return KeyEventResult.handled;
          }
          if (event.logicalKey == LogicalKeyboardKey.escape && _isSearching) {
            _closeSearch();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: child,
      ),
    ),
  );

  Future<void> _initializeModelForNewChat() async {
    final current = _captureUiAdmission();
    if (!current()) return;
    var modelRevision = _modelChoiceRevision;
    final promptRevision = _promptChoiceRevision;
    final lastUsed = ref.read(lastUsedModelProvider.notifier);
    ref.read(pendingAgentAutonomyProvider.notifier).state = null;
    try {
      await lastUsed.waitForLoad();
      if (!current()) return;
      final fallback = ref.read(lastUsedModelProvider);
      if (_modelChoiceRevision == modelRevision &&
          fallback != null &&
          ref.read(selectedModelKeyProvider) == null) {
        ref.read(selectedModelKeyProvider.notifier).state = fallback;
        modelRevision = _modelChoiceRevision;
      }
      final defaultPrompt = await ref.read(defaultSystemPromptProvider.future);
      if (!current()) return;
      if (promptRevision != _promptChoiceRevision) return;
      ref.read(pendingSystemPromptProvider.notifier).state = defaultPrompt;
      final personaModel = defaultPrompt?.defaultModelKey;
      if (personaModel != null && _modelChoiceRevision == modelRevision) {
        ref.read(selectedModelKeyProvider.notifier).state = personaModel;
      }
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.chatNewChatAdmissionDegraded,
        fields: {
          'phase': LogValue.token('model_initialization'),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
    }
  }

  Future<void> _initializeModelForExistingChat() async {
    final conversationId = _conversationId;
    if (conversationId == null) return;
    final current = _captureUiAdmission();
    if (!current()) return;
    final choiceRevision = _modelChoiceRevision;
    final repository = ref.read(conversationRepositoryProvider);
    try {
      final conversation = await repository.getConversation(conversationId);
      if (!current() || conversation == null) return;
      _admitConversationRead();
      if (_modelChoiceRevision == choiceRevision &&
          conversation.modelId != null &&
          conversation.providerId != null) {
        ref.read(selectedModelKeyProvider.notifier).state =
            '${conversation.providerId}:${conversation.modelId}';
      }
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.chatConversationRecordLoadFailed,
        fields: {'errorRuntimeType': LogValue.errorType(error)},
      );
      return;
    }
  }
}

extension _HermesChatUiLifetime on _HermesChatScreenState {
  DateTime? get _transcriptReadThrough {
    if (!_richMessagesLoaded ||
        _richStreamError != null ||
        _deliveryStreamError != null) {
      return null;
    }
    DateTime? newest;
    for (final entry in _richMessages) {
      if (entry.message.isDeleted) continue;
      final at = entry.message.createdAt;
      if (newest == null || at.isAfter(newest)) newest = at;
    }
    // The activity row and the rich query can arrive in either order. Never
    // advance onto a saved activity whose transcript has not painted yet.
    final activity = widget.conversation.updatedAt;
    return newest != null && newest.isAfter(activity) ? activity : newest;
  }

  // Stable functions keep query emissions from changing every row's inputs.
  // Reply navigation reads the current window, rather than a captured old one.
  ({
    ValueChanged<int> retry,
    ValueChanged<int> cancel,
    ValueChanged<int> sendAgain,
    ValueChanged<int> openReply,
    Future<bool> Function(int, String) button,
  })
  _createHistoryCallbacks() => (
    retry: (id) => unawaited(_retryMessage(id)),
    cancel: (id) => unawaited(_cancelMessage(id)),
    sendAgain: (id) => unawaited(_sendMessageAgain(id)),
    openReply: (id) => _openReplyTarget(id, _projectedSearchableMessages),
    button: (id, text) => _sendMessageButton(id, text),
  );

  void _recordFirstMessageFrame() {
    if (_richMessagesLoaded &&
        _richStreamError == null &&
        _deliveryStreamError == null) {
      ChatTransitionDiagnostics.messagesReady(
        context,
        engine: 'hermesRelay',
        messageCount: _richMessages.length,
      );
    }
  }
}

/// One read owner for every transcript, including a newly created local chat.
class _OpenConversationReadScope extends ConsumerStatefulWidget {
  const _OpenConversationReadScope({
    required this.conversationId,
    required this.admitted,
    required this.child,
    this.hermesReadThrough,
    this.hermesReadBoundary,
  });
  final DateTime? hermesReadThrough;
  final ConversationReadBoundary? hermesReadBoundary;
  final int? conversationId;
  final bool admitted;
  final Widget child;

  @override
  ConsumerState<_OpenConversationReadScope> createState() =>
      _OpenConversationReadScopeState();
}

class _OpenConversationReadScopeState
    extends ConsumerState<_OpenConversationReadScope>
    with WidgetsBindingObserver {
  ModalRoute<dynamic>? _route;
  DateTime? _requestedThrough;
  int? _requestedId;
  ConversationReadBoundary? _requestedBoundary;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
    _scheduleRead();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _scheduleRead();
  }

  void _scheduleRead() {
    final id = widget.conversationId;
    if (id == null || !widget.admitted) return;
    final identity = ref.read(localDataIdentityProvider);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (!mounted ||
          !widget.admitted ||
          widget.conversationId != id ||
          (_route?.isCurrent == false) ||
          (lifecycle != null && lifecycle != AppLifecycleState.resumed) ||
          ref.read(localDataIdentityProvider) != identity ||
          ref.read(localDataPartitionAccessProvider) !=
              LocalDataPartitionAccess.ready ||
          !LockOverlay.captureInputAdmission(context)()) {
        return;
      }
      final conversation = ref.read(liveConversationProvider(id)).value;
      if (conversation == null || conversation.isDeleted) return;
      // A local chat's mark follows only the transcript: the row this scope
      // also rebuilds on is stored by a send before its prompt shows here,
      // so the row's `updatedAt` must not lift the mark onto that prompt.
      // A reply still streaming holds the mark before its exchange until it
      // settles here. The first page rebuilds this scope when it lands;
      // marking before it would send a second cloud merge.
      final page = conversation.kind == tables.ConversationKind.local
          ? ref.read(paginatedMessagesProvider(id))
          : null;
      if (page?.isLoadingInitial ?? false) {
        return;
      }
      final bounds = page == null ? null : _transcriptBounds(page);
      final through = conversation.kind == tables.ConversationKind.hermesRelay
          ? widget.hermesReadThrough
          : ConversationUnread.readThrough(
              conversation,
              newestMessageAt: bounds?.newest,
              inProgressSince: bounds?.inProgressSince,
            );
      if (through == null) return;
      final boundary = page == null
          ? widget.hermesReadBoundary
          : readBoundaryFor(page.messages);
      final readAt = conversation.lastReadAt;
      if (boundary == null && readAt != null && !through.isAfter(readAt)) {
        _requestedThrough = null;
        return;
      }
      if (_requestedId == id &&
          _requestedThrough != null &&
          !through.isAfter(_requestedThrough!) &&
          boundary == _requestedBoundary) {
        return;
      }
      _requestedId = id;
      _requestedThrough = through;
      _requestedBoundary = boundary;
      unawaited(_markRead(conversation, through, boundary));
    });
  }

  Future<void> _markRead(
    Conversation conversation,
    DateTime through,
    ConversationReadBoundary? boundary,
  ) async {
    final marked = await boundedOr<bool>(
      Future<bool>.sync(() async {
        final commands = ref.read(conversationCommandsProvider);
        if (boundary != null && commands is KindAwareConversationCommands) {
          await commands.markReadExact(
            conversation.id,
            kind: conversation.kind,
            boundary: boundary,
            legacyReadThrough: through,
          );
        } else {
          await commands.markRead(
            conversation.id,
            kind: conversation.kind,
            readThrough: through,
          );
        }
        return true;
      }),
      fallback: false,
      within: InteractionBudgets.storage,
      onFailure: LogEvents.chatMarkConversationReadFailed,
    );
    if (mounted &&
        !marked &&
        _requestedId == conversation.id &&
        _requestedThrough == through &&
        _requestedBoundary == boundary) {
      _requestedThrough = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final id = widget.conversationId;
    if (id != null) {
      final conversation = ref.watch(liveConversationProvider(id)).value;
      // Hermes marks follow the successfully painted rich transcript.
      // Starting a native paginator here doubles its reads on every write.
      if (conversation?.kind == tables.ConversationKind.local) {
        ref.watch(
          paginatedMessagesProvider(id).select(
            (page) => (
              bounds: _transcriptBounds(page),
              boundary: readBoundaryFor(page.messages),
            ),
          ),
        );
      }
      _scheduleRead();
    }
    return widget.child;
  }

  /// The transcript's own window, which the screen already keeps live, so
  /// following it costs no extra query.
  static ({DateTime? newest, DateTime? inProgressSince}) _transcriptBounds(
    PaginatedMessagesState page,
  ) => ConversationUnread.transcriptBounds(page.messages);
}
