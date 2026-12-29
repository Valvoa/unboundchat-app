// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/platform_ui.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/chat/chat_streaming_service.dart';

/// UI-shaped projection of an in-flight streaming session.
///
/// The data here is what the chat surface needs to render the streaming
/// bubble + model-bar indicator. It is NOT the source of truth for the
/// underlying protocol state — that lives on [StreamingSession] inside
/// [ChatStreamingService]. The controller below is a debounced view
/// over those streams so widgets can `ref.watch` without thrashing on
/// every chunk.
class ChatStreamingState {
  const ChatStreamingState({
    this.isStreaming = false,
    this.streamingContent = '',
    this.streamingThinkingContent = '',
    this.thinkingStartedAt,
    this.streamingModelId,
    this.preprocessingLabel,
  });

  final bool isStreaming;
  final String streamingContent;
  final String streamingThinkingContent;

  /// When the first reasoning chunk for the active session arrived.
  /// Captured so the host can persist "Thought for Xs" once the stream
  /// completes. Null when no reasoning content has streamed yet.
  final DateTime? thinkingStartedAt;

  /// `model.id` of the active session, used by [StreamingIndicator] to
  /// render the model name above the bubble. Null when idle.
  final String? streamingModelId;

  /// Tool/preprocessing status label ("Searching the web…",
  /// "Reading source…"). Null when no tool step is in progress.
  final String? preprocessingLabel;

  ChatStreamingState copyWith({
    bool? isStreaming,
    String? streamingContent,
    String? streamingThinkingContent,
    DateTime? thinkingStartedAt,
    bool clearThinkingStartedAt = false,
    String? streamingModelId,
    bool clearStreamingModelId = false,
    String? preprocessingLabel,
    bool clearPreprocessingLabel = false,
  }) {
    return ChatStreamingState(
      isStreaming: isStreaming ?? this.isStreaming,
      streamingContent: streamingContent ?? this.streamingContent,
      streamingThinkingContent:
          streamingThinkingContent ?? this.streamingThinkingContent,
      thinkingStartedAt: clearThinkingStartedAt
          ? null
          : (thinkingStartedAt ?? this.thinkingStartedAt),
      streamingModelId: clearStreamingModelId
          ? null
          : (streamingModelId ?? this.streamingModelId),
      preprocessingLabel: clearPreprocessingLabel
          ? null
          : (preprocessingLabel ?? this.preprocessingLabel),
    );
  }
}

/// Debounced view over a [StreamingSession]'s broadcast streams.
///
/// Subscribes to `contentRevisions`, `thinkingStream`, `statusStream`, and
/// `toolStatusStream`; batches text deltas at 66 ms on desktop / 100 ms
/// on mobile so the UI rebuilds correspond to throttled emissions
/// rather than every chunk. Throttle constants moved here from
/// chat_screen so the UI repaint cadence is colocated with the state
/// it drives.
///
/// State ownership invariant: the controller does NOT duplicate
/// protocol fields (token usage, tool call accumulator, etc.) — those
/// stay on [StreamingSession]. The controller owns only UI-shaped
/// projections.
///
/// This controller owns the subscriptions that feed streaming UI state:
/// `chat_screen` binds it to the open conversation and reads its state
/// through helpers, `chat_message_list` watches narrow selectors off it
/// to scope rebuilds, and the `chat_sender_*` controllers write through
/// its notifier. The duplicate setState plumbing that used to live on
/// `chat_screen` is gone; the only subscription left there is a
/// side-effect-only status listener for terminal events.
class ChatStreamingController extends Notifier<ChatStreamingState> {
  late ChatStreamingService _service;

  int? _conversationId;
  StreamSubscription<void>? _contentSub;
  StreamingSession? _boundSession;
  bool _contentRevisionPending = false;
  StreamSubscription<String>? _thinkingSub;
  StreamSubscription<StreamingStatus>? _statusSub;
  StreamSubscription<String>? _toolStatusSub;

  Timer? _throttleTimer;
  String _pendingContent = '';
  String _pendingThinking = '';
  DateTime? _terminalThinkingStartedAt;
  WeakReference<StreamingSession>? _terminalSession;

  @override
  ChatStreamingState build() {
    // The service partitions internally; it does not rebuild per identity.
    ref.watch(localDataIdentityProvider);
    _service = ref.watch(chatStreamingServiceProvider);
    ref.onDispose(_unbind);
    return const ChatStreamingState();
  }

  /// Bind to the streaming session of [conversationId]. If a session
  /// is already active for that conversation, the controller hydrates
  /// state from the session's current content + thinking buffers and
  /// subscribes to further updates. Calling with the same id is
  /// idempotent; calling with a different id (or null) tears down the
  /// previous binding first.
  void bind(int? conversationId) {
    final session = conversationId == null
        ? null
        : _service.getSession(conversationId);
    final live =
        session != null &&
        !session.isComplete &&
        !session.isCancelled &&
        session.status == StreamingStatus.streaming;
    if (_conversationId == conversationId &&
        _statusSub != null &&
        identical(_boundSession, session) &&
        live) {
      return;
    }
    _unbind();
    _conversationId = conversationId;
    if (live) {
      _reconnect(session);
    } else {
      state = const ChatStreamingState();
    }
  }

  /// Flip into "streaming" mode in response to a host-initiated send.
  /// Used to surface UI feedback before the service has emitted its
  /// first status event. The matching status stream will overwrite
  /// these fields once it arrives.
  void markStreamingStarted({String? modelId}) {
    _terminalSession = null;
    _terminalThinkingStartedAt = null;
    state = state.copyWith(
      isStreaming: true,
      streamingContent: '',
      streamingThinkingContent: '',
      clearThinkingStartedAt: true,
      streamingModelId: modelId,
      clearPreprocessingLabel: true,
    );
  }

  /// Set the preprocessing label (e.g. "Searching the web…"). Pass
  /// null to clear via [clearPreprocessingLabel] instead.
  void setPreprocessingLabel(String label) {
    state = state.copyWith(preprocessingLabel: label);
  }

  void clearPreprocessingLabel() {
    state = state.copyWith(clearPreprocessingLabel: true);
  }

  /// Replace the thinking content directly. Used by the deep-research
  /// preprocessor which appends its own progress lines to the same
  /// thinking buffer the streaming session would normally fill.
  void setStreamingThinkingContent(String content) {
    state = state.copyWith(streamingThinkingContent: content);
  }

  /// Reset to idle state. Returns the reasoning start time so the host
  /// can persist "Thought for Xs" for the just-finished message before
  /// the controller forgets it. Null when no reasoning was streamed.
  DateTime? reset({StreamingSession? expectedSession}) {
    // Retained screens may finish after another screen owns this projection.
    // Preserve the terminal timestamp only for the exact session that made it.
    if (expectedSession != null &&
        !identical(expectedSession, _boundSession) &&
        !identical(expectedSession, _terminalSession?.target)) {
      return null;
    }
    final startedAt = state.thinkingStartedAt ?? _terminalThinkingStartedAt;
    _unbind();
    state = const ChatStreamingState();
    return startedAt;
  }

  void _reconnect(StreamingSession session) {
    _boundSession = session;
    state = ChatStreamingState(
      isStreaming: true,
      streamingContent: session.content,
      streamingThinkingContent: session.thinkingContent,
      streamingModelId: session.model.id,
    );

    _pendingContent = session.content;
    _pendingThinking = session.thinkingContent;
    _startThrottle();

    _contentSub = session.contentRevisions.listen((_) {
      _contentRevisionPending = true;
    });
    _thinkingSub = session.thinkingStream.listen((thinking) {
      _pendingThinking = thinking;
    });
    _statusSub = session.statusStream.listen((status) {
      if (identical(_boundSession, session)) _onStatus(status);
    });
    _toolStatusSub = session.toolStatusStream.listen((label) {
      if (!ref.mounted) return;
      state = state.copyWith(preprocessingLabel: label);
    });
  }

  void _onStatus(StreamingStatus status) {
    if (!ref.mounted) return;
    switch (status) {
      case StreamingStatus.streaming:
        state = state.copyWith(isStreaming: true);
        break;
      case StreamingStatus.completed:
      case StreamingStatus.cancelled:
      case StreamingStatus.failed:
        // The screen may already be gone. Release the projection now, while
        // preserving the timestamp for its reasoning-duration side effect
        // regardless of which broadcast listener receives this event first.
        final session = _boundSession;
        final startedAt = reset(expectedSession: session);
        _terminalSession = session == null ? null : WeakReference(session);
        _terminalThinkingStartedAt = startedAt;
        break;
    }
  }

  void _startThrottle() {
    _throttleTimer?.cancel();
    // Desktop: ~15 fps; mobile: ~10 fps. Touch devices show worse
    // scroll jank when the rebuild interval is shorter than ~100 ms.
    final interval = PlatformUI.isDesktop ? 66 : 100;
    _throttleTimer = Timer.periodic(Duration(milliseconds: interval), (_) {
      if (!ref.mounted) return;
      bool needsUpdate = false;
      String newContent = state.streamingContent;
      String newThinking = state.streamingThinkingContent;
      DateTime? newStartedAt = state.thinkingStartedAt;

      if (_contentRevisionPending) {
        _pendingContent = _boundSession?.content ?? _pendingContent;
        _contentRevisionPending = false;
      }
      if (_pendingContent != state.streamingContent) {
        newContent = _pendingContent;
        needsUpdate = true;
      }
      if (_pendingThinking != state.streamingThinkingContent) {
        newThinking = _pendingThinking;
        // First non-empty reasoning chunk for this session starts the
        // duration clock.
        if (newStartedAt == null && _pendingThinking.trim().isNotEmpty) {
          newStartedAt = DateTime.now();
        }
        needsUpdate = true;
      }

      if (needsUpdate) {
        state = state.copyWith(
          streamingContent: newContent,
          streamingThinkingContent: newThinking,
          thinkingStartedAt: newStartedAt,
        );
      }
    });
  }

  void _unbind() {
    _terminalSession = null;
    _terminalThinkingStartedAt = null;
    _boundSession = null;
    _contentRevisionPending = false;
    _conversationId = null;
    _contentSub?.cancel();
    _contentSub = null;
    _thinkingSub?.cancel();
    _thinkingSub = null;
    _statusSub?.cancel();
    _statusSub = null;
    _toolStatusSub?.cancel();
    _toolStatusSub = null;
    _throttleTimer?.cancel();
    _throttleTimer = null;
    _pendingContent = '';
    _pendingThinking = '';
  }
}

/// UI-facing streaming state for the currently-open chat conversation.
///
/// `bind(conversationId)` must be called by the host after the chat
/// screen knows its conversation id (in `initState`, or after a new
/// conversation is created mid-send). The controller is a regular
/// StateNotifier (not `autoDispose`) because chat sessions outlive
/// individual widget builds — a desktop user can navigate away and
/// back without losing the in-flight stream.
final chatStreamingControllerProvider =
    NotifierProvider<ChatStreamingController, ChatStreamingState>(
      ChatStreamingController.new,
    );
