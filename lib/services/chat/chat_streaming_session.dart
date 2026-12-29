// SPDX-License-Identifier: MIT
part of 'chat_streaming_service.dart';

/// Known reasons a provider stream could not be opened.
enum StreamingStartFailure {
  freeTierExhausted,
  freeTierUnavailable,
  credentialMissing,
  providerUnavailable,
  unknown,
}

enum _CancellationStage { content, reasoning, costs, status, removeEmptyReply }

/// Per-conversation state for one in-flight chat completion.
///
/// One instance lives for the duration of a single streaming turn — from
/// the moment `streamChatResponse` is invoked to the moment the final
/// assistant message is persisted (or cancelled). Carries the accumulating
/// content, the [ReasoningAggregator] / [ToolCallAggregator] /
/// [UsageTracker] handoffs, and the transient per-chunk fields the
/// [StreamingOrchestrator] reads and resets each iteration.
///
/// Owned by [ChatStreamingService]; never construct directly.
class StreamingSession {
  final int conversationId;
  int assistantMessageId;
  final UnifiedModel model;
  // Pin helper requests to the client that opened this chat stream.
  Object? chatClient;
  TitleRecipient? get titleRecipient =>
      chatClient == null ? null : (model: model, client: chatClient!);

  /// The OpenRouter entry for [model] that is answering this turn after
  /// Google refused the Gemini-direct request as overloaded; null while
  /// [model] itself serves the turn. Cost holds, settlement and any later
  /// request in this turn follow this model.
  UnifiedModel? failoverModel;
  final LocalDataIdentity localDataIdentity;
  final AiTransferConsentOperation? transferOperation;

  /// Captured policy and owner checked at every final provider handoff.
  final bool Function()? requestIsCurrent;
  _ChatStreamingStartupOwner? _startupOwner;

  /// The immutable policy inherited by auxiliary requests from this send.
  final PrivacyPolicyRequest? privacyPolicy;
  final bool webSearchEnabled; // Whether web search is enabled for this session
  final bool zdrEnabled;
  final StringBuffer _contentBuffer = StringBuffer();
  String? _contentCache;
  int _contentMaterializations = 0;
  int _contentFullReplacements = 0;
  int _contentRevision = 0;
  int _contentFlushTicks = 0;
  final List<String> _unflushedContent = [];
  int _persistedContentBytes = 0;
  int _contentGeneration = 0;
  bool _contentNeedsFullWrite = false;

  /// The reply so far, materialised once after each change and then cached.
  String get content {
    final cached = _contentCache;
    if (cached != null) return cached;
    _contentMaterializations++;
    return _contentCache = _contentBuffer.toString();
  }

  /// Replace content silently, preserving iteration-boundary behaviour.
  set content(String value) {
    _contentFullReplacements++;
    _contentBuffer
      ..clear()
      ..write(value);
    _contentCache = value;
    _contentRevision++;
    _contentGeneration++;
    _unflushedContent.clear();
    _contentNeedsFullWrite = true;
  }

  /// UTF-16 length in O(1), without materialising the accumulated reply.
  int get contentLength => _contentBuffer.length;

  /// Number of real buffer materialisations, for performance diagnostics.
  int get contentMaterializations => _contentMaterializations;

  /// Full replacements, including cached strings that bypass materialisation.
  /// Counts the whole-reply work of a read-concatenate-replace append.
  int get contentFullReplacements => _contentFullReplacements;

  /// Mutation sequence used to keep appends during a DB write dirty.
  int get contentRevision => _contentRevision;

  int get persistedContentBytes => _persistedContentBytes;
  int get contentGeneration => _contentGeneration;
  int get unflushedContentCount => _unflushedContent.length;
  String get unflushedContent => _unflushedContent.join();
  bool get contentNeedsFullWrite => _contentNeedsFullWrite;
  int utf8ByteLength(String value) => utf8.encode(value).length;

  /// Acknowledge only the chunks in the snapshot; more can arrive during I/O.
  void acknowledgeContentFlush({
    required int generation,
    required int chunkCount,
    required int persistedBytes,
    required int revision,
  }) {
    if (_contentGeneration != generation) {
      contentDirty = true;
      return;
    }
    _unflushedContent.removeRange(0, chunkCount);
    _persistedContentBytes = persistedBytes;
    _contentNeedsFullWrite = false;
    contentDirty = _contentRevision != revision;
  }

  /// Every Nth dirty 500 ms tick writes content; terminal writes always run.
  /// Larger replies allow a wider crash-loss window to reduce database churn.
  int get contentFlushStride {
    if (contentLength >= 128 * 1024) return 4;
    if (contentLength >= 32 * 1024) return 2;
    return 1;
  }

  /// Consume a dirty batch tick and report whether content should be written.
  bool shouldFlushContentOnTick() =>
      _contentFlushTicks++ % contentFlushStride == 0;

  final ReasoningAggregator reasoning = ReasoningAggregator();

  /// Captured with the message repository to preserve account ownership.
  GeneratedImageAttachmentService? generatedImageService;
  Future<bool>? pendingImagePersistence;
  int persistedImageCount = 0;
  final List<String> imageUrls = []; // Collected image URLs
  final List<WebSearchCitation> citations =
      []; // Collected web search citations
  final List<WebSearchImage> searchImages = []; // Collected search images
  bool webSearchUsed =
      false; // Whether web search was actually used in the response
  bool currentGenerationWebSearchUsed = false;
  TokenUsage? tokenUsage; // Actual token usage from API (per-iteration)
  String? generationId; // OpenRouter generation ID (per-iteration)
  /// Tracks cumulative token usage + generation IDs across the agentic
  /// loop iterations. Per-iteration [tokenUsage] / [generationId] above
  /// get committed into this tracker at each iteration boundary.
  final UsageTracker usageTracker;
  int settledDirectIterationCount = 0;
  int settledDirectPromptTokens = 0;
  int settledDirectCompletionTokens = 0;
  String? directCostReservationId;
  int directCostReservationSequence = 0;
  String? unpricedCostReservationId;
  GenerationAdmissionReservation? admissionReservation;

  /// Admission with a proven OpenRouter refusal, retained until the next request.
  String? refusedOpenRouterAdmissionId;

  /// Refused admission whose release was confirmed by the journal.
  String? confirmedOpenRouterRefusalAdmissionId;

  bool get hasSettledOpenRouterRefusal =>
      refusedOpenRouterAdmissionId != null &&
      refusedOpenRouterAdmissionId == unpricedCostReservationId &&
      admissionReservation == null &&
      generationId == null &&
      tokenUsage == null;

  void replaceAdmissionReservation(GenerationAdmissionReservation reservation) {
    admissionReservation?.release();
    admissionReservation = reservation;
  }

  GenerationAdmissionReservation? takeAdmissionReservation() {
    final reservation = admissionReservation;
    admissionReservation = null;
    return reservation;
  }

  TokenUsage? get unsettledDirectUsage {
    final pending = usageTracker.iterations
        .skip(settledDirectIterationCount)
        .toList();
    if (pending.isEmpty) {
      return usageTracker.isIterationCommitted ? null : tokenUsage;
    }
    if (pending.length == 1) return pending.single.usage;
    // A provisional hold must not apply one tariff tier to several requests.
    // Settlement below records each original request independently.
    final prompt = pending.fold(
      0,
      (sum, item) => sum + (item.usage?.promptTokens ?? 0),
    );
    final completion = pending.fold(
      0,
      (sum, item) => sum + (item.usage?.completionTokens ?? 0),
    );
    return TokenUsage(
      promptTokens: prompt,
      completionTokens: completion,
      totalTokens: prompt + completion,
      costEstimateQualified: false,
    );
  }

  String get directCostReservationKey {
    return directCostReservationId ??=
        (settledDirectIterationCount < usageTracker.iterations.length
            ? usageTracker.iterations[settledDirectIterationCount].generationId
            : generationId) ??
        'local-chat-direct:'
            '$conversationId:$assistantMessageId:$directCostReservationSequence';
  }

  void completeDirectCostReservation() {
    directCostReservationId = null;
    directCostReservationSequence++;
  }

  String get unpricedCostReservationKey {
    return unpricedCostReservationId ??=
        'local-chat-unpriced:$conversationId:$assistantMessageId';
  }

  /// Provider-finalized OpenRouter generations already written to the ledger.
  ///
  /// Continuation admission settles these before the next paid turn, then the
  /// terminal pass reuses the cached metadata to aggregate every generation
  /// onto the final visible assistant message without charging the budget
  /// twice.
  final Map<String, GenerationInfo> settledOpenRouterCosts = {};
  final Set<String> messageAggregatedOpenRouterGenerationIds = {};
  final Set<String> openRouterCostSettlementInFlight = {};
  bool isComplete = false;
  final Completer<void> _cancelled = Completer<void>();
  bool _isCancelled = false;
  bool get isCancelled => _isCancelled;
  set isCancelled(bool value) {
    _isCancelled = value;
    if (value && !_cancelled.isCompleted) _cancelled.complete();
  }

  Future<void> get cancellationSignal => _cancelled.future;

  // In-flight callbacks own real effects. Failed callbacks remain joinable
  // persistence debt until Stop durably reconciles the final snapshot.
  final Set<Future<void>> _terminalCallbacks = {};
  final Set<Future<void>> _terminalPersistenceDebt = {};
  void Function()? _terminalCallbacksSettled;
  Future<void>? _cleanupFuture;
  MessageRepository? _messageRepository;
  Future<void> Function()? _stopBackgroundMode;
  bool _retirementRequested = false;
  bool _cancellationInProgress = false;
  _CancellationStage? _cancellationStage;

  /// Register before invoking an asynchronous stream callback. Stream.listen
  /// does not await callbacks, so subscription cancellation cannot join them.
  void dispatchTerminalCallback(Future<void> Function() action) {
    if (_disposed) return;
    final completion = Completer<void>();
    final future = completion.future;
    _terminalCallbacks.add(future);
    // Observe the original failure without replacing the join/debt future.
    unawaited(
      future.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            LogEvents.chatStreamSubscriptionCancelDegraded,
            fields: {'errorRuntimeType': LogValue.errorType(error)},
            error: error,
            stackTrace: stack,
          );
        },
      ),
    );
    unawaited(
      Future<void>.sync(action).then<void>(
        (_) {
          _terminalCallbacks.remove(future);
          completion.complete();
          _terminalCallbacksSettled?.call();
        },
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            asyncFailureIsTimeout(error)
                ? LogEvents.chatStreamStatusTimedOut
                : LogEvents.chatStreamStatusFailed,
            fields: asyncFailureFields(
              error,
              source: 'chat_streaming_session',
              operation: 'dispatch_terminal_callback',
              category: 'chat',
            ),
          );

          _terminalPersistenceDebt.add(future);
          completion.completeError(error, stack);
        },
      ),
    );
  }

  /// Called by the external cancellation owner only, never by its callbacks.
  Future<void> joinTerminalCallbacks() async {
    while (_terminalCallbacks.isNotEmpty) {
      await Future.wait<void>(_terminalCallbacks.toList());
    }
  }

  /// Cancellation may reconcile failed persistence, but must first join every
  /// still-running callback. Never replay callbacks: they may dispatch tools
  /// or paid requests. Their final local snapshot is settled by Stop instead.
  Future<void> _joinOutstandingTerminalCallbacks() async {
    while (true) {
      final outstanding = _terminalCallbacks
          .where((future) => !_terminalPersistenceDebt.contains(future))
          .toList();
      if (outstanding.isEmpty) return;
      await Future.wait<void>(outstanding);
    }
  }

  void _acknowledgeTerminalPersistenceDebt() {
    final settledCount = _terminalPersistenceDebt.length;
    _terminalCallbacks.removeAll(_terminalPersistenceDebt);
    _terminalPersistenceDebt.clear();
    AppLogger.instance.event(
      LogEvents.chatStreamingMessageReconciliationOk,
      fields: {
        'phase': LogValue.token('terminal_persistence'),
        'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
        'messageId': LogValue.ref(LogRef.rowId(assistantMessageId)),
        'count': LogValue.count(settledCount),
      },
    );
  }

  /// Stop may release readonly service resolution without abandoning an effect.
  /// All provider requests and terminal writes are joined by their real owners.
  Future<T> readOnly<T>(Future<T> Function() read) async {
    void requireCurrent() {
      if (isCancelled || requestIsCurrent?.call() == false) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.contextChanged,
        );
      }
    }

    requireCurrent();
    final result = await Future.any<T>([
      Future<T>.sync(read),
      cancellationSignal.then<T>((_) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.contextChanged,
        );
      }),
    ]);
    requireCurrent();
    return result;
  }

  bool persistenceDropped = false;
  String? error;

  /// Why initial provider dispatch failed, if known.
  StreamingStartFailure? startFailure;

  /// Last published state, including terminal events emitted before UI binding.
  StreamingStatus get status => _status;
  StreamingStatus _status = StreamingStatus.streaming;
  StreamingFailure? failure;

  /// Whether this session is running on the free-tier proxy. Set once
  /// during the initial provider dispatch in
  /// `StreamingOrchestrator.createInitialStream`. The end-of-stream
  /// completion path uses this to invalidate `freeTierStatusProvider`.
  bool isFreeTier = false;

  // System prompt preserved for tool loop re-streams
  ChatMessage? systemPromptMessage;

  // Context window limit for re-streams
  int? contextMessageLimit;

  // Tool calling state
  int toolIterations = 0;
  final int maxToolIterations;
  List<Map<String, dynamic>>? pendingToolCalls;
  String? finishReason;

  /// Deduplicates the `finish_reason=tool_calls` log per iteration.
  /// Promoted from private so the orchestrator can flip it.
  bool toolCallsFinishLogged = false;

  /// Number of chunks received across all iterations. Promoted from
  /// private so the orchestrator can increment it.
  int chunkCount = 0;

  /// Repetition-guard state (see [StreamingOrchestrator]). [repetitionTruncated]
  /// latches once the runaway tail has been trimmed so it is never re-trimmed;
  /// [repetitionCutoffRequested] is a one-shot signal consumed by the chunk
  /// listener to tear the stream down; [repetitionScanAnchor] throttles the
  /// scan to run only as content grows.
  bool repetitionTruncated = false;
  bool repetitionCutoffRequested = false;
  int repetitionScanAnchor = 0;

  /// Accumulates tool calls emitted across every loop iteration and
  /// owns the two Messages.toolCalls JSON writes (per-iteration +
  /// final). The orchestrator calls into this at iteration boundaries.
  final ToolCallAggregator toolCalls = ToolCallAggregator();

  /// Subscription to the active chunk stream. Promoted from private
  /// so the orchestrator can swap it on re-stream.
  StreamSubscription<StreamingChunk>? subscription;

  /// Cancellation handle for the provider HTTP request currently in flight.
  ///
  /// Cancelling [subscription] only stops us reading; the upstream request
  /// keeps running, and while the generator is still suspended at
  /// `await dio.post(...)` there is no subscription to interrupt at all.
  /// A tool loop issues one request per iteration, so each dispatch mints a
  /// fresh token via [beginProviderRequest] and this field always names the
  /// request that Stop has to abort.
  CancelToken? providerRequestCancellation;
  final _contentController = StreamController<void>.broadcast();
  final _statusController = StreamController<StreamingStatus>.broadcast();
  final _toolStatusController = StreamController<String>.broadcast();
  bool _disposed = false;
  bool _terminalStatusPublished = false;

  // Database write batching to reduce I/O during streaming
  /// Periodic timer that flushes dirty content + reasoning to the DB
  /// every 500 ms. Promoted from private so the orchestrator can
  /// install / cancel it on re-stream.
  Timer? dbBatchTimer;

  /// The one active periodic content save. Terminal paths drain it before
  /// persisting their latest snapshot, so an older write cannot finish last.
  Future<bool>? pendingContentFlush;

  /// Joined by terminal paths before the final reasoning snapshot.
  Future<bool>? pendingReasoningFlush;

  /// Whether [content] has been mutated since the last DB flush.
  /// Promoted from private so the orchestrator can set / clear it.
  bool contentDirty = false;

  /// Replaces the legacy logger timer while keeping duration metadata local.
  final Stopwatch streamDuration = Stopwatch();

  StreamingSession({
    required this.conversationId,
    required this.assistantMessageId,
    required this.model,
    this.localDataIdentity = const LocalDataIdentity.guest(),
    this.transferOperation,
    this.requestIsCurrent,
    this.privacyPolicy,
    this.webSearchEnabled = false,
    this.zdrEnabled = false,
    String apiKeyHash = 'unknown',
    this.maxToolIterations = 5,
    this.admissionReservation,
  }) : usageTracker = UsageTracker(apiKeyHash: apiKeyHash);

  /// SHA-256 prefix of API key used for this session. Forwarded from
  /// the [usageTracker] so existing call sites keep working.
  String get apiKeyHash => usageTracker.apiKeyHash;

  /// Fires once per published content change without copying the reply.
  /// Listeners pull [content] at their own cadence.
  Stream<void> get contentRevisions => _contentController.stream;
  Stream<String> get thinkingStream => reasoning.stream;
  Stream<StreamingStatus> get statusStream => _statusController.stream;

  /// Live reasoning/thinking content (forwards to [reasoning.content]).
  String get thinkingContent => reasoning.content;

  /// Emits human-readable status during tool loops
  /// (e.g. "Searching the web...", "Reading source...").
  Stream<String> get toolStatusStream => _toolStatusController.stream;

  /// Append a chunk and publish a revision without materialising [content].
  void appendContent(String delta) {
    if (_disposed || _contentController.isClosed) return;
    _contentBuffer.write(delta);
    _unflushedContent.add(delta);
    _contentCache = null;
    _contentRevision++;
    _contentController.add(null);
  }

  /// Replace [content] and publish a revision on [contentRevisions].
  void updateContent(String newContent) {
    if (_disposed || _contentController.isClosed) return;
    content = newContent;
    _contentController.add(null);
  }

  /// Publish a new status on [statusStream].
  void updateStatus(StreamingStatus status) {
    if (_disposed || _statusController.isClosed || _terminalStatusPublished) {
      return;
    }
    _status = status;
    // Competing terminal paths may both finish their async cleanup, but the UI
    // must observe only the first terminal outcome before disposal.
    if (status != StreamingStatus.streaming) {
      _terminalStatusPublished = true;
    }
    _statusController.add(status);
  }

  /// Publish a tool-execution status label on [toolStatusStream].
  void addToolStatus(String label) {
    if (_disposed || _toolStatusController.isClosed) return;
    _toolStatusController.add(label);
  }

  /// Mint the cancellation handle for the next provider request and make it
  /// the one [cancelProviderRequest] aborts. The previous token belongs to a
  /// request that has already finished, so it is simply dropped.
  ///
  /// When the session is already cancelled the returned token is born
  /// cancelled and is NOT installed as the in-flight one: a Stop landing
  /// between two tool-loop iterations has already run its cancel pass, so
  /// there is nobody left to abort the next request afterwards. Dio rejects
  /// a pre-cancelled token before it reaches the transport, so the request
  /// never leaves the device.
  CancelToken beginProviderRequest() {
    final token = CancelToken();
    if (isCancelled) {
      token.cancel('chat generation cancelled');
      return token;
    }
    if (hasSettledOpenRouterRefusal) unpricedCostReservationId = null;
    refusedOpenRouterAdmissionId = null;
    confirmedOpenRouterRefusalAdmissionId = null;
    providerRequestCancellation = token;
    return token;
  }

  /// Abort the in-flight provider HTTP request, if any.
  ///
  /// Safe to call when no request is in flight or the token already fired.
  /// Aborting the request says nothing about provider billing: cost
  /// accounting stays conservative and is settled by the cancel path as usual.
  void cancelProviderRequest() {
    final token = providerRequestCancellation;
    providerRequestCancellation = null;
    if (token == null || token.isCancelled) return;
    token.cancel('chat generation cancelled');
  }

  /// Join cancellation of the active provider stream; failure remains debt.
  Future<void> cancelSubscription() async {
    final activeSubscription = subscription;
    if (activeSubscription == null) return;

    try {
      await activeSubscription.cancel();
      if (identical(subscription, activeSubscription)) subscription = null;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.chatStreamSubscriptionCancelDegraded,
        fields: {'errorRuntimeType': LogValue.errorType(error)},
        error: error,
      );
      rethrow;
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    admissionReservation?.release();
    admissionReservation = null;
    cancelProviderRequest();
    unawaited(
      cancelSubscription().catchError((Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          LogEvents.chatStreamSubscriptionCancelDegraded,
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
    dbBatchTimer?.cancel();
    dbBatchTimer = null;
    _contentController.close();
    reasoning.dispose();
    _statusController.close();
    _toolStatusController.close();
  }
}
