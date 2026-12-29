// SPDX-License-Identifier: MIT
part of 'chat_screen.dart';

class ChatScreen extends ConsumerWidget {
  final int? conversationId;
  final HermesEngine? initialAgentEngine;

  /// Project attached when this screen creates a new conversation.
  final int? initialProjectId;

  /// Optional message ID to scroll to (for search navigation)
  final int? scrollToMessageId;

  /// Optional search query to highlight in messages
  final String? highlightSearchQuery;

  /// Optional exact search target produced by global search.
  final SearchNavigationTarget? searchNavigationTarget;

  /// When true, the screen is rendered inside the desktop chat shell
  /// (no Scaffold, no menu button, content widths constrained). The shell
  /// owns the surrounding window chrome and conversation switching state.
  final bool desktopEmbedded;

  /// Fired the moment a new conversation is created internally (when the
  /// user sends the first message in a "new chat"). Lets the desktop shell
  /// keep its `_selectedConversationId` aligned with what's actually
  /// visible — without this, clicking "New Chat" again becomes a no-op
  /// because the parent still thinks it's already showing a fresh chat.
  final ValueChanged<int>? onConversationCreated;

  const ChatScreen({
    super.key,
    this.conversationId,
    this.initialAgentEngine,
    this.initialProjectId,
    this.scrollToMessageId,
    this.highlightSearchQuery,
    this.searchNavigationTarget,
    this.desktopEmbedded = false,
    this.onConversationCreated,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = conversationId;
    if (id == null) {
      final engine = initialAgentEngine;
      return engine == null
          ? _buildLocalChat()
          : NewAgentChatScreen(
              key: ValueKey(engine),
              engine: engine,
              desktopEmbedded: desktopEmbedded,
            );
    }

    return ref
        .watch(liveConversationProvider(id))
        .when(
          data: (conversation) {
            if (conversation == null || conversation.isDeleted) {
              return _RestrictedConversationSurface(
                desktopEmbedded: desktopEmbedded,
                failed: true,
              );
            }
            ChatTransitionDiagnostics.identify(
              context,
              engine: conversation.kind.name,
            );
            return switch (conversation.kind) {
              tables.ConversationKind.local => _buildLocalChat(),
              tables.ConversationKind.hermesRelay => _HermesChatScreen(
                key: ValueKey('hermes-chat-$id'),
                conversation: conversation,
                desktopEmbedded: desktopEmbedded,
                searchNavigationTarget:
                    searchNavigationTarget ??
                    (scrollToMessageId == null
                        ? null
                        : SearchNavigationTarget(
                            conversationId: id,
                            messageId: scrollToMessageId,
                            query: highlightSearchQuery ?? '',
                          )),
              ),
            };
          },
          loading: () =>
              _RestrictedConversationSurface(desktopEmbedded: desktopEmbedded),
          error: (error, stack) {
            AppLogger.instance.event(
              LogEvents.chatConversationLoadFailed,
              fields: asyncReadFailureFields(error),
              error: error,
              stackTrace: stack,
            );
            return _RestrictedConversationSurface(
              desktopEmbedded: desktopEmbedded,
              failed: true,
            );
          },
        );
  }

  Widget _buildLocalChat() => _LocalChatScreen(
    key: ValueKey('local-chat-$conversationId'),
    conversationId: conversationId,
    initialProjectId: initialProjectId,
    scrollToMessageId: scrollToMessageId,
    highlightSearchQuery: highlightSearchQuery,
    searchNavigationTarget: searchNavigationTarget,
    desktopEmbedded: desktopEmbedded,
    onConversationCreated: onConversationCreated,
  );
}

class _HermesChatScreenState extends ConsumerState<_HermesChatScreen>
    with WidgetsBindingObserver {
  void _setRestorePending(bool value) =>
      setState(() => _restorePending = value);

  HermesMessageHistoryController _historyController =
      HermesMessageHistoryController();
  final _attachmentController = HermesChatAttachmentController();
  late final AppLifecycleService _lifecycle;
  late HermesChatScope _hermesScope;
  var _mediaExportScope = HermesMediaExportScope();
  late HermesInteractiveMessengerRoute _interactiveRoute;
  late HermesPromptAnswerCallback _promptAnswerCallback;
  late ValueChanged<HermesNativeControl> _nativeControlCallback;
  late VoidCallback _menuStopCallback;
  _HermesStopSubmission? _stopSubmission;
  var _liveStopFlights = HermesLiveStopFlights();
  ({Object uiOwner, _HermesStopMenuAdmission menu})? _headerStopReservation;
  late ValueChanged<int> _discardCallback;
  late HermesPromptOtherCallback _promptOtherCallback;
  late HermesPromptSendTextCallback _promptSendSelectionCallback;
  final HermesSendContinuationRegistry _sendContinuations =
      HermesSendContinuationRegistry();
  final _HermesUnreadVisit _unreadVisit = _HermesUnreadVisit();
  bool _restorePending = false;
  bool _isSearching = false;
  String _highlightQuery = '';
  SearchNavigationTarget? _searchNavigationTarget;
  StreamSubscription<List<HermesConversationMessage>>?
  _richMessagesSubscription;
  StreamSubscription<HermesConversationDelivery>? _deliverySubscription;
  List<HermesConversationMessage> _richMessages =
      const <HermesConversationMessage>[];
  HermesConversationDelivery _delivery = const HermesConversationDelivery(
    availability: HermesConversationAvailability.unknown,
    messages: <int, HermesMessageDelivery>{},
  );
  // Newest-anchored transcript window; `null` is the whole transcript, which
  // search and out-of-window jumps force because they index every message.
  int? _transcriptWindow = hermesTranscriptWindowSize;
  bool _growingWindow = false;
  // Whether `_richMessages` came from an UNBOUNDED subscription. Search match
  // ordinals address this exact list, so the bar must not be handed the
  // window and then renumber under the user's finger when the full
  // transcript lands a frame later.
  bool _richMessagesAreComplete = false;
  bool _richMessagesLoaded = false;
  // Last reply target the user actually picked, kept so the composer banner
  // can still quote it after it slides out of the newest-anchored window.
  HermesConversationMessage? _replyTargetSnapshot;
  Object? _richStreamError;
  Object? _deliveryStreamError;
  Object _transcriptStreamScope = Object();
  Object _deliveryStreamScope = Object();
  HermesTransientStatusLease? _transientStatusLease;
  HermesTransientStatus? _transientStatus;
  // Status ticks only repaint the existing notice, not the saved transcript.
  final _transientStatusRevision = ValueNotifier<int>(0);
  late final _historyCallbacks = _createHistoryCallbacks();
  final _deliveryRevision = ValueNotifier<int>(0);
  final _connectionStatus = ValueNotifier<({bool? connected, bool catchingUp})>(
    (connected: null, catchingUp: false),
  );
  final _historyDeliveryRevision = ValueNotifier<int>(0);
  final _canReply = ValueNotifier<bool>(true);
  Object _interactionScope = Object();
  int _interactionRevision = 0;
  int _userIntentRevision = 0;
  int? _replyTargetLocalMessageId;
  int _composerFocusRequest = 0;
  String? _composerPrefill;
  bool _stopPending = false;
  bool _nativeControlsOpen = false;
  HermesTransientStatus? _stopPendingEvidence;
  HermesLiveStopState? _stopState;
  HermesTransientStatus? _stopStateEvidence;
  _HermesDeferredSendNavigation? _deferredSendNavigation;
  bool _deferredSendNavigationScheduled = false;

  // `build` runs on every delivery tick, transient-status tick, topology
  // change, search keystroke and MediaQuery change, and each of these
  // projections is O(transcript). `_richMessages` is only ever replaced by a
  // fresh list (the stream listener and the scope reset), so list identity is
  // a sound and cheap invalidation key. The projections stay lazy so a screen
  // that never builds never pays for them.
  final _searchText = SearchMessageTextCache();
  String? _projectionLocale;
  List<HermesConversationMessage>? _projectionSource;
  List<Message> _projectedMessages = const <Message>[];
  List<Message> _projectedSearchableMessages = const <Message>[];
  List<String> _projectedSearchableContents = const <String>[];

  @override
  void initState() {
    super.initState();
    _searchNavigationTarget = widget.searchNavigationTarget;
    _highlightQuery = widget.searchNavigationTarget?.query ?? '';
    _isSearching = _highlightQuery.isNotEmpty;
    if (widget.searchNavigationTarget != null) _transcriptWindow = null;
    _lifecycle = ref.read(appLifecycleServiceProvider);
    _hermesScope = ref.read(hermesChatScopeProvider);
    _interactiveRoute = _hermesScope.interactiveMessengerActions.openRoute(
      widget.conversationId,
      liveStopFlights: _liveStopFlights,
    );
    _bindInteractiveCallbacks(
      _interactionScope,
      _hermesScope,
      _interactiveRoute,
    );
    _startRepositorySubscriptions();
    _startTransientStatusBinding();
    WidgetsBinding.instance.addObserver(this);
    _lifecycle.setCurrentConversation(widget.conversationId);
    _unreadVisit.observe(widget.conversation);
    ref.listenManual<HermesChatScope>(
      hermesChatScopeProvider,
      (previous, next) => _adoptHermesScope(next),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (ModalRoute.of(context)?.isCurrent == false) {
      _mediaExportScope.close();
    } else if (_mediaExportScope.isClosed) {
      _mediaExportScope = HermesMediaExportScope();
    }
  }

  @override
  void didUpdateWidget(covariant _HermesChatScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(
      oldWidget.searchNavigationTarget,
      widget.searchNavigationTarget,
    )) {
      _interactionRevision++;
      _userIntentRevision++;
      _searchNavigationTarget = widget.searchNavigationTarget;
      _highlightQuery = widget.searchNavigationTarget?.query ?? '';
      _isSearching = _highlightQuery.isNotEmpty;
      // A deep link may point at a message older than the window.
      if (widget.searchNavigationTarget != null) _setTranscriptWindow(null);
    }
    _unreadVisit.observe(widget.conversation);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _scheduleDeferredSendNavigation();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cancelRepositorySubscriptions();
    _mediaExportScope.close();
    _sendContinuations.dispose();
    _historyController.dispose();
    _interactiveRoute.close();
    _releaseTransientStatusOwner();
    _transientStatusRevision.dispose();
    _deliveryRevision.dispose();
    _connectionStatus.dispose();
    _historyDeliveryRevision.dispose();
    _canReply.dispose();
    if (_lifecycle.currentOpenConversationId == widget.conversationId) {
      _lifecycle.setCurrentConversation(null);
    }
    super.dispose();
  }

  Future<void> _send(String text) async {
    final uiOwner = _interactionScope;
    final interactionRevision = _interactionRevision;
    final owner = _hermesScope;
    final replyTargetLocalMessageId = _replyTargetLocalMessageId;
    final container = ProviderScope.containerOf(context, listen: false);
    normalizeHermesComposerState(container);
    final transfer = await admitHermesSend(
      context,
      container,
      widget.conversationId,
      throwOnFailure: true,
      callerIsCurrent: () =>
          _isCurrentScope(uiOwner, owner) &&
          interactionRevision == _interactionRevision,
      callerOwnsLifetime: () =>
          _ownsStateLifetime(uiOwner, owner) &&
          _isAppInteractionVisible &&
          interactionRevision == _interactionRevision,
    );
    if (transfer == null ||
        !_isCurrentScope(uiOwner, owner) ||
        interactionRevision != _interactionRevision) {
      throw const HermesSendAdmissionException(
        HermesSendAdmissionStage.lifetime,
        HermesMessengerException(HermesMessengerFailure.gatewayEpochMismatch),
      );
    }
    final queuedOperation = transfer.queue(
      () => replyTargetLocalMessageId == null
          ? owner.messengerRepository.queueText(
              conversationId: widget.conversationId,
              text: text,
            )
          : owner.richRepository.queueReply(
              conversationId: widget.conversationId,
              targetLocalMessageId: replyTargetLocalMessageId,
              text: text,
            ),
    );
    return _sendContinuations
        .track<HermesQueuedText>(
          queuedOperation,
          uiOwner: uiOwner,
          onValue: (queued) {
            if (!_ownsStateLifetime(uiOwner, owner) ||
                interactionRevision != _interactionRevision) {
              return;
            }
            final canPresent = _isCurrentScope(uiOwner, owner);
            setState(() {
              _interactionRevision++;
              _unreadVisit.dismiss();
              _replyTargetSnapshot = null;
              _replyTargetLocalMessageId = null;
              _isSearching = false;
              _highlightQuery = '';
              final navigationTarget = SearchNavigationTarget(
                conversationId: widget.conversationId,
                messageId: queued.localMessageId,
              );
              if (canPresent) {
                _searchNavigationTarget = navigationTarget;
                _deferredSendNavigation = null;
              } else {
                _searchNavigationTarget = null;
                _deferredSendNavigation = _HermesDeferredSendNavigation(
                  uiOwner: uiOwner,
                  owner: owner,
                  interactionRevision: _interactionRevision,
                  target: navigationTarget,
                );
              }
            });
          },
        )
        .then<void>((_) {});
  }

  void _reviewMessage(int localMessageId, List<Message> visibleMessages) {
    final messageIndex = visibleMessages.indexWhere(
      (message) => message.id == localMessageId,
    );
    if (messageIndex < 0) {
      // A newest-anchored window may not hold an older target yet. Load all
      // of it and hand the jump to the history's navigation-target path,
      // which scrolls once the message lands: deferred, never dropped.
      if (_transcriptWindow == null) return;
      _historyController.requestDelivery(localMessageId);
      _setTranscriptWindow(null);
      final target = SearchNavigationTarget(
        conversationId: widget.conversationId,
        messageId: localMessageId,
        query: _highlightQuery,
      );
      setState(() => _searchNavigationTarget = target);
      return;
    }
    _historyController.scrollToMessage(
      messageIndex: messageIndex,
      messageCount: visibleMessages.length,
      duration: AppMotion.accessible(context, AppMotion.standard),
      revealDelivery: true,
    );
  }

  void _selectReply(HermesConversationMessage target) {
    setState(() {
      _interactionRevision++;
      _userIntentRevision++;
      _replyTargetSnapshot = target;
      _replyTargetLocalMessageId = target.message.id;
      _composerFocusRequest++;
      _composerPrefill = null;
    });
  }

  void _cancelReply() {
    setState(() {
      _interactionRevision++;
      _userIntentRevision++;
      _replyTargetSnapshot = null;
      _replyTargetLocalMessageId = null;
      _composerFocusRequest++;
      _composerPrefill = null;
    });
  }

  void _openReplyTarget(int localMessageId, List<Message> visibleMessages) {
    _reviewMessage(localMessageId, visibleMessages);
  }

  void _composerIntentChanged() {
    _interactionRevision++;
  }

  void _bindInteractiveCallbacks(
    Object uiOwner,
    HermesChatScope scope,
    HermesInteractiveMessengerRoute route,
  ) {
    _discardCallback = (id) {
      if (!_isCurrentScope(uiOwner, scope)) return;
      unawaited(_discardUnfinished(id));
    };
    _bindNativeControlCallbacks(uiOwner, scope, route);
    _promptAnswerCallback = (promptLocalMessageId, optionId) =>
        _answerPrompt(promptLocalMessageId, optionId, uiOwner, scope, route);
    _promptOtherCallback = (prefill) =>
        _focusComposerForPromptOther(uiOwner, scope, prefill);
    _promptSendSelectionCallback = (text) =>
        _sendPromptSelection(text, uiOwner, scope, route);
  }

  void _focusComposerForPromptOther(
    Object uiOwner,
    HermesChatScope scope,
    String? prefill,
  ) {
    if (!_isCurrentScope(uiOwner, scope)) return;
    setState(() {
      _composerFocusRequest++;
      _composerPrefill = prefill;
    });
  }

  /// Sends only stock relay Other's typed follow-up as an ordinary message.
  /// Native clarify text travels with the exact request via clarify.respond.
  ///
  /// `false` means this surface no longer owns the interaction, so the card
  /// must keep the text instead of letting it disappear.
  Future<bool> _sendPromptSelection(
    String text,
    Object uiOwner,
    HermesChatScope scope,
    HermesInteractiveMessengerRoute route,
  ) async {
    if (!_isCurrentScope(uiOwner, scope) ||
        !identical(route, _interactiveRoute) ||
        !route.isCurrent) {
      return false;
    }
    await _send(text);
    return true;
  }

  Future<void> _requestLiveStop(
    Object uiOwner,
    HermesChatScope scope,
    HermesInteractiveMessengerRoute route,
    HermesTransientStatus statusEvidence,
  ) async {
    if (_stopPending) return;
    if (!_isCurrentScope(uiOwner, scope) ||
        !identical(route, _interactiveRoute) ||
        !route.isCurrent ||
        !_ownsCurrentStatus(statusEvidence)) {
      return;
    }
    setState(() {
      _stopPending = true;
      _stopPendingEvidence = statusEvidence;
      _stopState = null;
      _stopStateEvidence = null;
    });
    final result = await _stopSubmissionFor(route).submit();
    if (!_ownsStateLifetime(uiOwner, scope) ||
        !identical(_stopPendingEvidence, statusEvidence)) {
      return;
    }
    final ownsResultPresentation =
        identical(route, _interactiveRoute) &&
        route.isCurrent &&
        _ownsCurrentStatus(statusEvidence);
    setState(() {
      _stopPending = false;
      _stopPendingEvidence = null;
      _stopState = ownsResultPresentation ? result.state : null;
      _stopStateEvidence = ownsResultPresentation ? statusEvidence : null;
    });
  }

  bool _ownsCurrentStatus(HermesTransientStatus status) =>
      identical(_transientStatus, status) &&
      status.expiresAt.isAfter(DateTime.now());

  void _retryRepositorySubscriptions() {
    // Fence callbacks from retired listeners before creating either new stream.
    _cancelRepositorySubscriptions();
    _startRepositorySubscriptions();
  }

  void _startRepositorySubscriptions() {
    _startTranscriptSubscription();
    _startDeliverySubscription();
  }

  void _startTranscriptSubscription() {
    AppLogger.instance.event(
      LogEvents.uiHermesChatActionStarted,
      fields: {'action': LogValue.token('transcript_subscribe')},
    );
    final owner = _hermesScope;
    final scope = _transcriptStreamScope;
    bool ownsTranscript() =>
        identical(scope, _transcriptStreamScope) && _ownsRepositoryOwner(owner);
    final limit = _transcriptWindow;
    _richMessagesSubscription = owner.richRepository
        .watchRichConversationMessages(widget.conversationId, limit: limit)
        .listen(
          (messages) {
            if (!ownsTranscript()) {
              return;
            }
            setState(() {
              AppLogger.instance.event(
                LogEvents.uiHermesChatActionOk,
                fields: {
                  'action': LogValue.token('transcript_subscribe'),
                  'count': LogValue.count(messages.length),
                },
              );
              _richMessages = messages;
              _richMessagesLoaded = true;
              _richStreamError = null;
              _growingWindow = false;
              _richMessagesAreComplete = limit == null;
            });
          },
          onError: (Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              LogEvents.chatHermesTranscriptFailed,
              fields: asyncReadFailureFields(error),
              error: error,
              stackTrace: stackTrace,
            );
            if (!ownsTranscript()) {
              return;
            }
            setState(() {
              _richStreamError = error;
              _growingWindow = false;
            });
          },
        );
  }

  void _startDeliverySubscription() {
    final owner = _hermesScope;
    final scope = _deliveryStreamScope;
    bool ownsDelivery() =>
        identical(scope, _deliveryStreamScope) && _ownsRepositoryOwner(owner);
    _deliverySubscription = owner.messengerRepository
        .watchConversationDelivery(widget.conversationId)
        .listen(
          (delivery) {
            if (!ownsDelivery()) {
              return;
            }
            final historyChanged = !sameHermesHistoryDelivery(
              _delivery,
              delivery,
            );
            final recovering = _deliveryStreamError != null;
            final composerChanged =
                _delivery.canQueue != delivery.canQueue ||
                _delivery.availability != delivery.availability ||
                _delivery.blockedReviewMessageId !=
                    delivery.blockedReviewMessageId ||
                _delivery.needsReviewCount != delivery.needsReviewCount;
            _delivery = delivery;
            _deliveryStreamError = null;
            _connectionStatus.value = (
              connected: switch (delivery.availability) {
                HermesConversationAvailability.available => true,
                HermesConversationAvailability.unknown => null,
                _ => false,
              },
              catchingUp: delivery.catchingUp,
            );
            _canReply.value = delivery.canQueue;
            if (composerChanged) _deliveryRevision.value++;
            if (historyChanged) _historyDeliveryRevision.value++;
            if (recovering) setState(() {});
          },
          onError: (Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              LogEvents.chatHermesDeliveryFailed,
              fields: asyncReadFailureFields(error),
              error: error,
              stackTrace: stackTrace,
            );
            if (!ownsDelivery()) {
              return;
            }
            setState(() => _deliveryStreamError = error);
          },
          onDone: () {
            if (ownsDelivery()) _deliverySubscription = null;
          },
        );
  }

  void _scheduleDeferredSendNavigation() {
    final pending = _deferredSendNavigation;
    if (pending == null || _deferredSendNavigationScheduled) return;
    if (!_isCurrentScope(pending.uiOwner, pending.owner)) return;
    _deferredSendNavigationScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _deferredSendNavigationScheduled = false;
      if (!mounted || !identical(_deferredSendNavigation, pending)) return;
      if (!_ownsStateLifetime(pending.uiOwner, pending.owner) ||
          pending.interactionRevision != _interactionRevision) {
        setState(() => _deferredSendNavigation = null);
        return;
      }
      if (!_isCurrentScope(pending.uiOwner, pending.owner)) return;
      setState(() {
        _searchNavigationTarget = pending.target;
        _deferredSendNavigation = null;
      });
    });
  }

  void _adoptHermesScope(HermesChatScope owner) {
    if (identical(owner, _hermesScope)) {
      return;
    }
    _mediaExportScope.close();
    _mediaExportScope = HermesMediaExportScope();
    final previous = _hermesScope;
    final previousInteractiveRoute = _interactiveRoute;
    final accountChanged = previous.identity != owner.identity;
    final repositoryChanged =
        !identical(previous.messengerRepository, owner.messengerRepository) ||
        !identical(previous.richRepository, owner.richRepository);
    final statusChanged =
        !identical(previous.transientStatusStore, owner.transientStatusStore) ||
        !identical(
          previous.statusLeaseCoordinator,
          owner.statusLeaseCoordinator,
        );
    final interactiveChanged = !identical(
      previous.interactiveMessengerActions,
      owner.interactiveMessengerActions,
    );
    if (!accountChanged && !repositoryChanged && !statusChanged) {
      if (!interactiveChanged) return;
      final nextInteractiveRoute = owner.interactiveMessengerActions.openRoute(
        widget.conversationId,
        liveStopFlights: _liveStopFlights,
      );
      setState(() {
        _hermesScope = owner;
        _interactiveRoute = nextInteractiveRoute;
        _bindInteractiveCallbacks(
          _interactionScope,
          owner,
          nextInteractiveRoute,
        );
      });
      previousInteractiveRoute.close();
      return;
    }
    final sharedStatusBoundary =
        identical(previous.transientStatusStore, owner.transientStatusStore) &&
        (repositoryChanged ||
            !identical(
              previous.statusLeaseCoordinator,
              owner.statusLeaseCoordinator,
            ));
    final previousUiOwner = _interactionScope;
    _cancelRepositorySubscriptions();
    _sendContinuations.detachUiOwner(previousUiOwner);
    final previousLease = _transientStatusLease;
    _transientStatusLease = null;
    _liveStopFlights = HermesLiveStopFlights();
    final nextInteractiveRoute = owner.interactiveMessengerActions.openRoute(
      widget.conversationId,
      liveStopFlights: _liveStopFlights,
    );
    final nextUiOwner = Object();
    setState(() {
      _hermesScope = owner;
      _interactiveRoute = nextInteractiveRoute;
      _interactionScope = nextUiOwner;
      _bindInteractiveCallbacks(nextUiOwner, owner, nextInteractiveRoute);
      _richMessages = const <HermesConversationMessage>[];
      _richMessagesLoaded = false;
      _transcriptWindow = hermesTranscriptWindowSize;
      _growingWindow = false;
      _richMessagesAreComplete = false;
      _delivery = const HermesConversationDelivery(
        availability: HermesConversationAvailability.unknown,
        messages: <int, HermesMessageDelivery>{},
      );
      _richStreamError = null;
      _deliveryStreamError = null;
      _canReply.value = true;
      _connectionStatus.value = (connected: null, catchingUp: false);
      _interactionRevision++;
      _clearScopedInteraction();
      _historyController.dispose();
      _historyController = HermesMessageHistoryController();
      _deferredSendNavigation = null;
      _transientStatus = null;
      _stopPending = false;
      _stopPendingEvidence = null;
      _stopState = null;
      _stopStateEvidence = null;
    });
    previousInteractiveRoute.close();
    if (sharedStatusBoundary) {
      previousLease?.close();
      _startTransientStatusBinding();
    } else {
      _startTransientStatusBinding();
      previousLease?.close();
    }
    _startRepositorySubscriptions();
  }

  void _clearScopedInteraction() {
    _searchText.clear();
    _projectionSource = null;
    _interactionRevision++;
    _userIntentRevision++;
    _replyTargetSnapshot = null;
    _replyTargetLocalMessageId = null;
    _isSearching = false;
    _highlightQuery = '';
    _searchNavigationTarget = null;
  }

  void _closeSearch({SearchNavigationTarget? navigationTarget}) {
    setState(() {
      _interactionRevision++;
      _userIntentRevision++;
      _isSearching = false;
      _highlightQuery = '';
      _searchNavigationTarget = navigationTarget;
      _historyController.cancelAnchor();
    });
  }

  void _toggleSearch() {
    if (_isSearching) {
      _closeSearch();
    } else {
      setState(() {
        _interactionRevision++;
        _userIntentRevision++;
        _isSearching = true;
      });
      // Search indexes every message, so it must see the whole transcript.
      // Closing search keeps it loaded: shrinking would yank the scroll.
      _setTranscriptWindow(null);
    }
  }

  Future<void> _openParent(
    _HermesParentTarget target,
    Object uiOwner,
    HermesChatScope scope,
  ) async {
    if (!_isCurrentScope(uiOwner, scope) ||
        ref.read(localDataIdentityProvider) != scope.identity ||
        !identical(
          ref.read(hermesMessengerRepositoryProvider),
          scope.messengerRepository,
        )) {
      return;
    }
    final topology = ref
        .read(hermesCachedManagementTopologyProvider)
        .asData
        ?.value;
    final current = _parentTarget(topology, widget.conversationId);
    if (current != target) return;
    final parentConversationId = _qualifiedParentConversationId(
      topology,
      target,
    );
    if (parentConversationId == null) return;
    final parent = ref
        .read(liveConversationProvider(parentConversationId))
        .asData
        ?.value;
    if (parent == null ||
        parent.isDeleted ||
        parent.kind != tables.ConversationKind.hermesRelay) {
      return;
    }
    final liveMessages = await boundedOr<List<Message>>(
      ref
          .read(messageRepositoryProvider)
          .watchMessages(parentConversationId)
          .first,
      fallback: const [],
      within: InteractionBudgets.storage,
      onFailure: LogEvents.chatMessageListLoadFailed,
      fields: {'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed)},
    );
    if (!mounted ||
        !_isCurrentScope(uiOwner, scope) ||
        ref.read(localDataIdentityProvider) != scope.identity ||
        !identical(
          ref.read(hermesMessengerRepositoryProvider),
          scope.messengerRepository,
        ) ||
        _parentTarget(
              ref.read(hermesCachedManagementTopologyProvider).asData?.value,
              widget.conversationId,
            ) !=
            target ||
        _qualifiedParentConversationId(
              ref.read(hermesCachedManagementTopologyProvider).asData?.value,
              target,
            ) !=
            parentConversationId ||
        liveMessages.isEmpty) {
      return;
    }
    final currentParent = ref
        .read(liveConversationProvider(parentConversationId))
        .asData
        ?.value;
    if (currentParent == null ||
        currentParent.isDeleted ||
        currentParent.kind != tables.ConversationKind.hermesRelay) {
      return;
    }
    final route = ChatRoute(parentConversationId);
    if (PlatformUI.isDesktop) {
      context.goRoute(route);
    } else {
      unawaited(context.pushRoute(route));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    _scheduleDeferredSendNavigation();
    _recordFirstMessageFrame();
    final richMessages = _richMessages;
    final envelopeCache = ref.watch(hermesMessageProjectionCacheProvider);
    final presentationCache = ref.watch(hermesBodyPresentationCacheProvider);
    final mediaEnabled = ref.watch(hermesMediaControlsEnabledProvider);
    final mediaPicker = ref.watch(hermesMediaPickerProvider);
    final voiceRecorder = ref.watch(hermesVoiceRecorderProvider);
    _ensureProjections(richMessages, l10n);
    final messages = _projectedMessages;
    final searchableMessages = _projectedSearchableMessages;
    // Hoisted out of the `LayoutBuilder` closure below so the transcript-wide
    // work runs once per build instead of once per layout pass (every
    // keyboard-height animation frame is a layout pass).
    // Find's full rendered-text index is only needed while its bar is open.
    final searchableContents = _isSearching && _richMessagesAreComplete
        ? _searchableContents(richMessages, l10n)
        : const <String>[];
    final replyTargetLocalMessageId = _replyTargetLocalMessageId;
    final snapshot = _replyTargetSnapshot;
    final oldestLoaded = richMessages.isEmpty ? null : richMessages.first;
    // Prefer the live entry so an edit still shows. Fall back to the picked
    // snapshot ONLY when the target is older than everything loaded, i.e. it
    // slid out of the newest-anchored window. A target missing from INSIDE
    // the loaded range was deleted, and the banner must keep saying so —
    // that warning is what stops a send that would fail.
    final replyTarget = replyTargetLocalMessageId == null
        ? null
        : richMessages
                  .where(
                    (entry) => entry.message.id == replyTargetLocalMessageId,
                  )
                  .firstOrNull ??
              (snapshot != null &&
                      snapshot.message.id == replyTargetLocalMessageId &&
                      _transcriptWindow != null &&
                      oldestLoaded != null &&
                      snapshot.message.createdAt.isBefore(
                        oldestLoaded.message.createdAt,
                      )
                  ? snapshot
                  : null);
    final deletePending = ref.watch(
      conversationListSendBlockedProvider(widget.conversationId),
    );
    final (archived, archiveUnavailable) = _watchArchiveState();

    final parentNavigationUiOwner = _interactionScope;
    final parentNavigationScope = _hermesScope;
    final mediaUiOwner = _interactionScope;
    if (_delivery.availability == HermesConversationAvailability.archived) {
      ref.watch(hermesChatRestoreProvider);
    }
    final mediaScope = _hermesScope;
    final stopUiOwner = _interactionScope;
    final stopScope = _hermesScope;
    final stopInteractiveRoute = _interactiveRoute;
    // Management observes every gateway. This route only consumes its own
    // navigation identities; unrelated availability ticks must stay local.
    final (parentTarget, parentConversationId, fallbackGatewayId) = ref.watch(
      hermesCachedManagementTopologyProvider.select((snapshot) {
        final topology = snapshot.asData?.value;
        final target = _parentTarget(topology, widget.conversationId);
        return (
          target,
          target == null
              ? null
              : _qualifiedParentConversationId(topology, target),
          topology?.gateways
              .where(
                (gateway) => gateway.channels.any(
                  (channel) =>
                      channel.localConversationId == widget.conversationId,
                ),
              )
              .firstOrNull
              ?.gatewayId,
        );
      }),
    );
    final parentConversation = parentConversationId == null
        ? null
        : ref
              .watch(liveConversationProvider(parentConversationId))
              .asData
              ?.value;
    final parentTitle =
        parentConversation != null &&
            !parentConversation.isDeleted &&
            parentConversation.kind == tables.ConversationKind.hermesRelay
        ? (parentConversation.title.trim().isEmpty
              ? l10n.untitled
              : parentConversation.title)
        : null;
    final parentHasLiveMessage =
        parentConversationId != null &&
        (ref
                .watch(messagesProvider(parentConversationId))
                .asData
                ?.value
                .isNotEmpty ??
            false);
    final nativeAddress = ref
        .watch(hermesNativeConversationAddressProvider(widget.conversationId))
        .asData
        ?.value;
    final topBar = _HermesTopBar(
      conversationId: widget.conversationId,
      connectionListenable: _connectionStatus,
      gatewayId: nativeAddress?.gatewayId ?? fallbackGatewayId,
      title: widget.title.trim().isEmpty ? l10n.chat : widget.title,
      connected: switch (_delivery.availability) {
        HermesConversationAvailability.available => true,
        HermesConversationAvailability.unknown => null,
        _ => false,
      },
      catchingUp: _delivery.catchingUp,
      onMenuPressed: widget.desktopEmbedded
          ? null
          : () => Navigator.maybePop(context),
      onSearchPressed: _toggleSearch,
      onEnginePressed: () => openChatEnginePicker(
        context,
        ref,
        conversationId: widget.conversationId,
      ),
      engineLabel: ref
          .watch(hermesConversationEngineLabelProvider(widget.conversationId))
          .value,
      onControlSelected: nativeAddress == null ? null : _nativeControlCallback,
      onStop: _menuStopCallback,
    );
    // Keyboard/composer geometry only changes constraints. Preserve the
    // history widget so those layout passes do not reconstruct the page.
    final history = Expanded(
      child: ValueListenableBuilder<int>(
        valueListenable: _historyDeliveryRevision,
        builder: (context, revision, child) => HermesMessageHistory(
          presentationCache: presentationCache,
          projectionCache: envelopeCache,
          conversationAddress: nativeAddress,
          historyReady: _richMessagesLoaded,
          catchingUp: _delivery.catchingUp,
          mediaExportScope: _mediaExportScope,
          mediaEnabled: mediaEnabled,
          messages: messages,
          richMessages: richMessages,
          controller: _historyController,
          deliveryByMessageId: _delivery.messages,
          onRetry: !deletePending ? _historyCallbacks.retry : null,
          onCancel: _historyCallbacks.cancel,
          onDiscard: !deletePending ? _discardCallback : null,
          onSendAgain: !deletePending ? _historyCallbacks.sendAgain : null,
          searchNavigationTarget: _searchNavigationTarget,
          highlightQuery: _highlightQuery,
          unreadSince: _unreadVisit.dividerSince,
          hasMoreOlder:
              _transcriptWindow != null &&
              richMessages.length >= _transcriptWindow!,
          onLoadOlder: _growTranscriptWindow,
          statusNotice: !_delivery.recoveryReady
              ? l10n.hermesRecoveryBlockedNotice
              : _delivery.hasHistoryGap
              ? l10n.hermesHistoryGapNotice
              : null,
          canReply: !deletePending,
          canReplyListenable: _canReply,
          onReply: _selectReply,
          onSendButton: _historyCallbacks.button,
          onOpenReplyTarget: _historyCallbacks.openReply,
          onAnswerPrompt: _interactiveRoute.ownsAuthority
              ? _promptAnswerCallback
              : null,
          onPromptOtherSubmitted: _promptOtherCallback,
          onPromptSendSelectionText: _promptSendSelectionCallback,
          promptOwner: _interactionScope,
        ),
      ),
    );
    final transcript = LayoutBuilder(
      builder: (context, constraints) {
        const reservedHistoryHeight = AppSpacing.xxl * 3;
        final maxComposerHeight = constraints.maxHeight > reservedHistoryHeight
            ? constraints.maxHeight - reservedHistoryHeight
            : constraints.maxHeight;
        return Column(
          children: [
            if (_isSearching && _richMessagesAreComplete)
              ConversationSearchBar(
                key: ObjectKey(widget.searchNavigationTarget),
                messageContents: searchableContents,
                initialQuery: _highlightQuery,
                initialMessageIndex: searchableMessages.indexWhere(
                  (message) =>
                      message.id == widget.searchNavigationTarget?.messageId,
                ),
                initialRange: _initialHermesSearchRange(
                  searchableMessages,
                  searchableContents,
                ),
                onMatchChanged: (_) {},
                onOccurrenceChanged: (occurrence) {
                  setState(() {
                    _interactionRevision++;
                    _userIntentRevision++;
                    _searchNavigationTarget = occurrence == null
                        ? null
                        : SearchNavigationTarget(
                            conversationId: widget.conversationId,
                            messageId:
                                searchableMessages[occurrence.messageIndex].id,
                            contentRange: occurrence.range,
                            query: _highlightQuery,
                          );
                  });
                },
                onQueryChanged: (query) => setState(() {
                  _interactionRevision++;
                  _userIntentRevision++;
                  _highlightQuery = query;
                  if (query.isEmpty) _searchNavigationTarget = null;
                }),
                onClose: _closeSearch,
              ),
            if (parentTarget != null)
              ChatReadingColumn.measure(
                child: HermesThreadParentLink(
                  title: parentTitle,
                  onOpen: parentTitle == null || !parentHasLiveMessage
                      ? null
                      : () => _openParent(
                          parentTarget,
                          parentNavigationUiOwner,
                          parentNavigationScope,
                        ),
                ),
              ),
            if (_richMessagesLoaded &&
                messages.isEmpty &&
                _richStreamError == null &&
                _deliveryStreamError == null)
              ChatReadingColumn.transcript(
                child: HermesMissedMessagesAtBoundary(
                  conversationId: widget.conversationId,
                  afterMessageId: 0,
                ),
              ),
            if (_retryableStreamError case final error?)
              AsyncError<void>(error, StackTrace.empty).view(
                data: (_) => const SizedBox.shrink(),
                event: _richStreamError != null
                    ? LogEvents.chatHermesTranscriptFailed
                    : LogEvents.chatHermesDeliveryFailed,
                onRetry: _retryRepositorySubscriptions,
              ),
            history,
            ChatReadingColumn.composer(
              child: ValueListenableBuilder<int>(
                valueListenable: _transientStatusRevision,
                builder: (context, revision, child) =>
                    _HermesTransientStatusExit(
                      key: ObjectKey(_interactionScope),
                      notice: switch (_transientStatus) {
                        final status? => _HermesTransientStatusNotice(
                          status: status,
                          onStop:
                              _stopPending ||
                                  !stopInteractiveRoute.isCurrent ||
                                  !status.expiresAt.isAfter(DateTime.now())
                              ? null
                              : () => _requestLiveStop(
                                  stopUiOwner,
                                  stopScope,
                                  stopInteractiveRoute,
                                  status,
                                ),
                          stopPending: _stopPending,
                          stopState: identical(_stopStateEvidence, status)
                              ? _stopState
                              : null,
                        ),
                        null => null,
                      },
                    ),
              ),
            ),
            if (mediaEnabled)
              ChatReadingColumn.composer(
                child: HermesPendingMedia(
                  conversationId: widget.conversationId,
                ),
              ),
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxComposerHeight),
              child: ValueListenableBuilder<int>(
                valueListenable: _deliveryRevision,
                builder: (context, revision, child) => HermesChatInput(
                  attachmentController: _attachmentController,
                  onSend: _send,
                  mediaPicker: mediaPicker,
                  voiceRecorder: voiceRecorder,
                  onSendMedia: (asset, caption) async {
                    final owner = mediaScope;
                    final uiOwner = mediaUiOwner;
                    if (!_isCurrentScope(uiOwner, owner)) {
                      throw StateError('Stale media composer');
                    }
                    final repository = owner.messengerRepository;
                    if (repository is! HermesMediaTransferRepository) {
                      throw StateError('Media unavailable');
                    }
                    final transfer = await admitHermesSend(
                      context,
                      ProviderScope.containerOf(context, listen: false),
                      widget.conversationId,
                      callerIsCurrent: () => _isCurrentScope(uiOwner, owner),
                      callerOwnsLifetime: () =>
                          _ownsStateLifetime(uiOwner, owner) &&
                          _isAppInteractionVisible,
                    );
                    if (transfer == null) {
                      throw StateError('Hermes send owner is unavailable');
                    }
                    await transfer.queue(
                      () => (repository as HermesMediaTransferRepository)
                          .queueMedia(
                            conversationId: widget.conversationId,
                            asset: asset.version,
                            caption: caption,
                          ),
                    );
                  },
                  onIntentChanged: _composerIntentChanged,
                  interactionRevision: _userIntentRevision,
                  accountIdentity: _hermesScope.identity,
                  sendScope: _interactionScope,
                  isRouteCurrent: () =>
                      _isCurrentScope(_interactionScope, _hermesScope),
                  enabled:
                      _delivery.canQueue &&
                      !deletePending &&
                      !archived &&
                      !archiveUnavailable,
                  disabledActionLabel:
                      !deletePending && archived && !archiveUnavailable
                      ? l10n.restore
                      : null,
                  disabledActionBusy: _restorePending,
                  onDisabledAction:
                      !deletePending && archived && !archiveUnavailable
                      ? _restoreArchivedChat
                      : null,
                  disabledMessage: deletePending
                      ? l10n.conversationListDeleting
                      : archiveUnavailable
                      ? l10n.agentUnavailableMessage(
                          AgentIdentityScope.nameOf(context),
                        )
                      : _hermesAvailabilityMessage(
                          l10n,
                          archived
                              ? HermesConversationAvailability.archived
                              : _delivery.availability,
                          ref
                              .watch(
                                hermesImportedSourceProvider(
                                  widget.conversationId,
                                ),
                              )
                              .asData
                              ?.value,
                          AgentIdentityScope.nameOf(context),
                        ),
                  deliveryDiagnostics: _delivery,
                  onReview: (id) => _reviewMessage(id, searchableMessages),
                  replyTargetLocalMessageId: _replyTargetLocalMessageId,
                  replyTarget: replyTarget,
                  onCancelReply: _replyTargetLocalMessageId == null
                      ? null
                      : _cancelReply,
                  focusRequest: _composerFocusRequest,
                  focusPrefill: _composerPrefill,
                ),
              ),
            ),
          ],
        );
      },
    );
    final painted = [for (final entry in _richMessages) entry.message];
    final readMark = hermesReadMark(painted, _transcriptReadThrough);
    final body = _savedAgentChatBody(
      conversationId: widget.conversationId,
      readThrough: readMark.through,
      readBoundary: readMark.boundary,
      gatewayId: nativeAddress?.gatewayId ?? fallbackGatewayId,
      child: HermesChatDropTarget(
        controller: _attachmentController,
        overlayBuilder: (context) => _buildChatDropOverlay(context, l10n),
        child: _HermesCatchUpOverlay(
          connection: _connectionStatus,
          child: transcript,
        ),
      ),
    );
    if (widget.desktopEmbedded) {
      return Column(
        children: [
          SizedBox(height: 56, child: topBar),
          Expanded(child: body),
        ],
      );
    }
    return Scaffold(
      appBar: _HermesStandaloneTopBar(child: topBar),
      body: body,
    );
  }
}
