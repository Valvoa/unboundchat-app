part of 'agent_browser_session_service.dart';

/// Optional engine seam for changing the selected page without ending takeover.
/// The identity changes on every switch, including switching back to a tab.
abstract interface class BrowserActiveTabLiveEngine {
  Object? activeLiveTabIdentity(String sessionId);

  /// Reads native selection without switching or retrying an effect.
  BrowserLiveTabSelection? currentLiveTabSelection(String sessionId);
  Future<BrowserLiveTabSelection> selectLiveTab(String sessionId, String tabId);
}

/// Metadata and identity captured from the same selected native page.
class BrowserLiveTabSelection {
  const BrowserLiveTabSelection(
    this.session,
    this.identity, {
    this.title,
    this.loading = false,
  });
  final BrowserSession session;
  final Object identity;
  final String? title;
  final bool loading;
}

/// The tab controller is the source of native live-page membership.
abstract interface class BrowserLiveTabOwner {
  int get runId;
  String get sessionId;
  bool ownsLivePage(Object page);
}

// Live state and takeover share the owning service's session lifetime.
mixin _AgentBrowserLiveController {
  BrowserSessionEngine get _engine;
  AgentBrowserProfileGate? get profileGate;
  Map<String, BrowserSession> get _sessions;
  DateTime Function() get _now;
  Future<void> _closeEndedTakeover(String sessionId);

  final _live = <String, AgentBrowserLiveState>{};
  final _liveControllers = <String, StreamController<AgentBrowserLiveState>>{};
  final _liveTimers = <String, Timer>{};
  final _takeoverActivityAt = <String, DateTime>{};
  final _takeoverDetachedAt = <String, DateTime>{};
  final _takeoverWaiters = <String, Completer<void>>{};
  final _lastThumbnailAt = <String, DateTime>{};
  // One outstanding capture per session: queued previews would otherwise
  // pile up in front of the agent's next browser action.
  final _thumbnailInFlight = <String>{};
  final _forcedThumbnailPending = <String>{};
  final _runLiveChanges = StreamController<int>.broadcast();

  /// The newest browser view for a run, if a session is open.
  AgentBrowserLiveState? liveStateFor(int runId) {
    if (profileGate != null && !profileGate!.isReady) return null;
    for (final state in _live.values.toList().reversed) {
      if (state.runId == runId) return state;
    }
    return null;
  }

  /// Emits when any live browser state for this run changes.
  Stream<AgentBrowserLiveState?> watchRunLive(int runId) =>
      Stream.multi((sink) {
        String? watchedSession;
        StreamSubscription<AgentBrowserLiveState>? viewer;
        void attachCurrent() {
          final current = liveStateFor(runId);
          if (current?.sessionId != watchedSession) {
            watchedSession = current?.sessionId;
            if (viewer != null) unawaited(viewer!.cancel());
            viewer = current == null
                ? null
                : watchLive(
                    current.sessionId,
                  ).listen(sink.add, onError: sink.addError);
          }
          sink.add(current);
        }

        attachCurrent();
        final changes = _runLiveChanges.stream.listen((changedRun) {
          if (changedRun == runId) attachCurrent();
        });
        sink.onCancel = () async {
          await changes.cancel();
          await viewer?.cancel();
        };
      });

  /// Watches one session. A preview is captured only while watched.
  Stream<AgentBrowserLiveState> watchLive(String sessionId) {
    if (profileGate != null && !profileGate!.isReady) {
      return const Stream.empty();
    }
    final state = _live[sessionId];
    if (state == null) return const Stream.empty();
    final controller = _liveControllers.putIfAbsent(
      sessionId,
      () => StreamController<AgentBrowserLiveState>.broadcast(
        onListen: () {
          if (profileGate != null && !profileGate!.isReady) return;
          _liveTimers[sessionId]?.cancel();
          if (_engine is PlaywrightBrowserSessionEngine) {
            _reportLiveFuture(sessionId, _engine.attachLive(sessionId));
          }
          _liveTimers[sessionId] = Timer.periodic(
            const Duration(milliseconds: 500),
            (_) => _scheduleThumbnail(sessionId),
          );
          _scheduleThumbnail(sessionId);
        },
        onCancel: () {
          // Detachment grants a short grace without inventing user input.
          if (_takeoverWaiters.containsKey(sessionId)) {
            _takeoverDetachedAt[sessionId] = _now();
          }
          _liveTimers.remove(sessionId)?.cancel();
          if (_engine is PlaywrightBrowserSessionEngine) {
            _reportLiveFuture(sessionId, _engine.detachLive(sessionId));
          }
        },
      ),
    );
    return Stream.multi((sink) {
      sink.add(_live[sessionId]!);
      final subscription = controller.stream.listen(
        sink.add,
        onError: sink.addError,
        onDone: sink.close,
      );
      sink.onCancel = subscription.cancel;
    });
  }

  /// Attaches the same native WebView without ending the headless session.
  Widget? buildLiveView(String sessionId) {
    if (profileGate != null && !profileGate!.isReady) return null;
    final engine = _engine;
    final view = engine is BrowserLiveSessionEngine
        ? (engine as BrowserLiveSessionEngine).buildLiveView(sessionId)
        : null;
    if (view == null) return null;
    final observed = Focus(
      canRequestFocus: false,
      onKeyEvent: (_, _) {
        recordTakeoverActivity(sessionId);
        return KeyEventResult.ignored;
      },
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) => recordTakeoverActivity(sessionId),
        onPointerMove: (_) => recordTakeoverActivity(sessionId),
        onPointerSignal: (_) => recordTakeoverActivity(sessionId),
        onPointerPanZoomUpdate: (_) => recordTakeoverActivity(sessionId),
        child: view,
      ),
    );
    if (engine is! BrowserActiveTabLiveEngine) return observed;
    return KeyedSubtree(
      key: ValueKey(
        (engine as BrowserActiveTabLiveEngine).activeLiveTabIdentity(sessionId),
      ),
      child: observed,
    );
  }

  /// Switches the existing live projection while preserving its takeover gate.
  Future<void> switchLiveTab(
    String sessionId,
    String tabId, {
    bool userInitiated = false,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    await profileGate?.requireReady();
    if (!userInitiated) {
      await _waitForTakeover(sessionId, isCancelled, cancellationSignal);
    }
    final engine = _engine;
    final current = _live[sessionId];
    if (userInitiated && current?.inTakeover != true) {
      throw const BrowserSessionException.cancelled();
    }
    if (current == null || engine is! BrowserActiveTabLiveEngine) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_engine_unavailable',
      );
    }
    if (userInitiated) recordTakeoverActivity(sessionId);
    final tabEngine = engine as BrowserActiveTabLiveEngine;
    final operation = tabEngine.selectLiveTab(sessionId, tabId);
    final BrowserLiveTabSelection selection;
    try {
      selection = await bounded(
        operation,
        within: const Duration(seconds: 5),
        onTimeout: LogEvents.agentBrowserLiveControlFailed,
      );
    } on TimeoutException {
      // Native focus may have moved before its completion reply. Read it; do
      // not dispatch a second switch. A late reply may refresh the same owner.
      profileGate?.requireAdmitted();
      final observed = tabEngine.currentLiveTabSelection(sessionId);
      if (observed != null) _applyLiveSelection(sessionId, observed, tabEngine);
      _reportLiveFuture(
        sessionId,
        operation.then<void>((lateSelection) {
          _applyLiveSelection(sessionId, lateSelection, tabEngine);
        }),
      );
      rethrow;
    }
    if (!_applyLiveSelection(sessionId, selection, tabEngine)) {
      throw const BrowserSessionException.cancelled();
    }
  }

  bool _applyLiveSelection(
    String sessionId,
    BrowserLiveTabSelection selection,
    BrowserActiveTabLiveEngine tabEngine,
  ) {
    if (profileGate != null && !profileGate!.isReady) return false;
    final current = _live[sessionId];
    final selected = selection.session;
    if (current == null ||
        !identical(
          selection.identity,
          tabEngine.activeLiveTabIdentity(sessionId),
        ) ||
        selected.id != sessionId ||
        selected.runId != current.runId) {
      return false;
    }
    _sessions[sessionId] = selected;
    _emitLive(
      AgentBrowserLiveState(
        sessionId: sessionId,
        runId: current.runId,
        url: safeBrowserUrl(selected.currentUrl),
        title: selection.title,
        loading: selection.loading,
        canGoBack: selected.canGoBack,
        canGoForward: selected.canGoForward,
        inTakeover: _takeoverWaiters.containsKey(sessionId),
      ),
    );
    _scheduleThumbnail(sessionId, force: true);
    return true;
  }

  AgentBrowserDialog? liveDialog(String sessionId) =>
      profileGate != null && !profileGate!.isReady
      ? null
      : _live[sessionId]?.pendingDialog;

  /// Does not wait behind the takeover gate that this answer must unblock.
  /// Native engines revalidate all IDs atomically at their answer boundary.
  Future<bool> answerLiveDialog(
    AgentBrowserDialog dialog, {
    required bool accept,
    String? text,
  }) async {
    await profileGate?.requireReady();
    final current = _live[dialog.sessionId];
    final session = _sessions[dialog.sessionId];
    final engine = _engine;
    if (current?.inTakeover != true ||
        session == null ||
        !dialog.sameDialog(current?.pendingDialog) ||
        engine is! BrowserTabsSessionEngine) {
      return false;
    }
    recordTakeoverActivity(dialog.sessionId);
    try {
      final answered = await (engine as BrowserTabsSessionEngine)
          .answerTabDialog(
            session,
            tabId: dialog.tabId,
            pageId: dialog.pageId,
            dialogId: dialog.id,
            accept: accept,
            promptText: dialog.type == 'prompt' ? text : null,
          );
      final latest = _live[dialog.sessionId];
      if (latest != null && dialog.sameDialog(latest.pendingDialog)) {
        _emitLive(latest.copyWith(clearPendingDialog: true));
      }
      return answered;
    } on BrowserTabException catch (error) {
      if (const {
        BrowserTabFault.staleDialog,
        BrowserTabFault.unknownTab,
        BrowserTabFault.retired,
      }.contains(error.fault)) {
        _logStaleLiveDialog(error);
        return false;
      }
      rethrow;
    } on BrowserSessionException catch (error) {
      if (const {
        'browser_dialog_changed',
        'browser_session_not_found',
        'browser_session_closed',
      }.contains(error.errorType)) {
        _logStaleLiveDialog(error);
        return false;
      }
      rethrow;
    }
  }

  void _logStaleLiveDialog(Object error) {
    AppLogger.instance.event(
      LogEvents.agentBrowserNativeCallCancelled,
      fields: {
        ...failureReasonFields(
          error,
          fallbackCode: AppErrorCode.agentBrowserFailureUnclassified,
        ),
        ...asyncFailureFields(
          error,
          source: 'agent_browser_live_controller',
          operation: 'live_dialog',
          category: 'agent',
        ),
      },
    );
  }

  /// Records input seen by the live view without reading keys or page content.
  /// Native input that bypasses Flutter must call this same hook when observed.
  void recordTakeoverActivity(String sessionId) {
    if (_live.containsKey(sessionId) &&
        _takeoverWaiters.containsKey(sessionId)) {
      _takeoverActivityAt[sessionId] = _now();
    }
  }

  /// Linux user input for a session currently controlled by the user.
  LinuxLiveViewController? linuxController(String sessionId) {
    if (_engine is! PlaywrightBrowserSessionEngine ||
        !_live.containsKey(sessionId)) {
      return null;
    }
    return LinuxLiveViewController._(this, sessionId);
  }

  Future<void> _linuxInput(
    String sessionId,
    String method,
    Map<String, Object?> params,
  ) async {
    await profileGate?.requireReady();
    if (!_takeoverWaiters.containsKey(sessionId) ||
        _engine is! PlaywrightBrowserSessionEngine) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_takeover_required',
      );
    }
    recordTakeoverActivity(sessionId);
    await _engine.userInput(sessionId, method, params);
    final tabEngine = _engine as BrowserActiveTabLiveEngine;
    final selection = tabEngine.currentLiveTabSelection(sessionId);
    if (selection != null) _applyLiveSelection(sessionId, selection, tabEngine);
    await _refreshThumbnail(sessionId, force: true);
  }

  /// Gives the user control until [endTakeover] or session close.
  Future<void> requestTakeover(String sessionId, String reason) async {
    await profileGate?.requireReady();
    final current = _live[sessionId];
    if (current == null || _takeoverWaiters.containsKey(sessionId)) return;
    _takeoverWaiters[sessionId] = Completer<void>();
    _takeoverDetachedAt.remove(sessionId);
    _takeoverActivityAt[sessionId] = _now();
    try {
      if (_engine is PlaywrightBrowserSessionEngine) {
        await _engine.userInput(sessionId, 'takeover_start', const {});
      } else if (_engine is BrowserTakeoverSessionEngine) {
        (_engine as BrowserTakeoverSessionEngine).setUserTakeover(
          sessionId,
          true,
        );
      }
    } catch (error) {
      _takeoverActivityAt.remove(sessionId);
      _takeoverDetachedAt.remove(sessionId);
      final gate = _takeoverWaiters.remove(sessionId);
      if (gate != null && !gate.isCompleted) gate.complete();
      rethrow;
    }
    _emitLive(current.copyWith(inTakeover: true));
  }

  /// Gives the browser back to the agent.
  Future<void> endTakeover(String sessionId) async {
    await profileGate?.requireReady();
    _takeoverActivityAt.remove(sessionId);
    _takeoverDetachedAt.remove(sessionId);
    final gate = _takeoverWaiters.remove(sessionId);
    try {
      if (gate != null && _engine is PlaywrightBrowserSessionEngine) {
        await _engine.userInput(sessionId, 'takeover_end', const {});
      } else if (gate != null && _engine is BrowserTakeoverSessionEngine) {
        (_engine as BrowserTakeoverSessionEngine).setUserTakeover(
          sessionId,
          false,
        );
      }
    } finally {
      if (gate != null && !gate.isCompleted) gate.complete();
      final current = _live[sessionId];
      if (current != null) _emitLive(current.copyWith(inTakeover: false));
      await _closeEndedTakeover(sessionId);
    }
  }

  void _emitLive(AgentBrowserLiveState state) {
    _live[state.sessionId] = state;
    _liveControllers[state.sessionId]?.add(state);
    _runLiveChanges.add(state.runId);
  }

  void _reportLiveFuture(String sessionId, Future<void> work) {
    unawaited(
      work.then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentBrowserObservationTimedOut
                : LogEvents.agentBrowserObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'agent_browser_live_controller',
              operation: 'report_live_future',
              category: 'agent',
            ),
          );

          _handleLiveError(sessionId, error, stackTrace);
        },
      ),
    );
  }

  void _handleLiveError(String sessionId, Object error, StackTrace stack) {
    if (error is BrowserSessionException &&
        const {
          'browser_session_not_found',
          'browser_session_closed',
        }.contains(error.errorType)) {
      _liveTimers.remove(sessionId)?.cancel();
      _lastThumbnailAt.remove(sessionId);
      _forcedThumbnailPending.remove(sessionId);
      _takeoverActivityAt.remove(sessionId);
      _takeoverDetachedAt.remove(sessionId);
      final gate = _takeoverWaiters.remove(sessionId);
      if (gate != null && !gate.isCompleted) gate.complete();
      final ended = _live.remove(sessionId);
      final controller = _liveControllers.remove(sessionId);
      if (controller != null) unawaited(controller.close());
      if (ended != null && !_runLiveChanges.isClosed) {
        _runLiveChanges.add(ended.runId);
      }
      return;
    }
    _liveControllers[sessionId]?.addError(error, stack);
  }

  void _scheduleThumbnail(String sessionId, {bool force = false}) {
    unawaited(
      _refreshThumbnail(sessionId, force: force).then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentBrowserObservationTimedOut
                : LogEvents.agentBrowserObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'agent_browser_live_controller',
              operation: 'schedule_thumbnail',
              category: 'agent',
            ),
          );

          _handleLiveError(sessionId, error, stackTrace);
        },
      ),
    );
  }

  Future<void> _refreshThumbnail(String sessionId, {bool force = false}) async {
    final engine = _engine;
    final state = _live[sessionId];
    if (state == null || engine is! BrowserLiveSessionEngine) return;
    if (profileGate != null && !profileGate!.isReady) return;
    final last = _lastThumbnailAt[sessionId];
    if (!force &&
        last != null &&
        _now().difference(last) < const Duration(milliseconds: 500)) {
      return;
    }
    if (!_thumbnailInFlight.add(sessionId)) {
      if (force) _forcedThumbnailPending.add(sessionId);
      return;
    }
    final tabEngine = engine is BrowserActiveTabLiveEngine
        ? engine as BrowserActiveTabLiveEngine
        : null;
    final tabIdentity = tabEngine?.activeLiveTabIdentity(sessionId);
    _lastThumbnailAt[sessionId] = _now();
    final Uint8List? bytes;
    try {
      final session = _sessions[sessionId];
      // Navigation also requests an unwatched preview. Only a visible panel
      // owns dialog polling; background reads must not race agent tool calls.
      if (_liveControllers[sessionId]?.hasListener == true &&
          session != null &&
          _engine is BrowserAxSessionEngine) {
        final dialog = await (_engine as BrowserAxSessionEngine).pendingDialog(
          session,
        );
        if (profileGate != null && !profileGate!.isReady) return;
        final current = _live[sessionId];
        final pending = AgentBrowserDialog.fromNative(
          sessionId,
          dialog,
          session.currentUrl,
        );
        if (current != null &&
            tabEngine?.activeLiveTabIdentity(sessionId) == tabIdentity) {
          _emitLive(
            current.copyWith(
              pendingDialog: pending,
              clearPendingDialog: pending == null,
            ),
          );
        }
        if (dialog['pending'] == true) return;
      }

      bytes = await (engine as BrowserLiveSessionEngine).captureLiveThumbnail(
        sessionId,
        force: force,
      );
    } finally {
      _thumbnailInFlight.remove(sessionId);
      if (_forcedThumbnailPending.remove(sessionId) &&
          _live.containsKey(sessionId)) {
        _scheduleThumbnail(sessionId, force: true);
      }
    }
    // A capture started before a tab switch cannot paint over the new tab.
    if (tabEngine?.activeLiveTabIdentity(sessionId) != tabIdentity) return;
    if ((profileGate == null || profileGate!.isReady) &&
        bytes != null &&
        bytes.isNotEmpty &&
        bytes.length <= 60 * 1024 &&
        _live.containsKey(sessionId)) {
      _emitLive(_live[sessionId]!.copyWith(thumbnail: bytes));
    }
  }

  Future<void> _waitForTakeover(
    String sessionId,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  ) async {
    await profileGate?.requireReady();
    final gate = _takeoverWaiters[sessionId];
    if (gate == null) return;
    while (!gate.isCompleted) {
      if (isCancelled?.call() ?? false) {
        throw const BrowserSessionException.cancelled();
      }
      final cancelled = await Future.any<bool>([
        gate.future.then((_) => false),
        Future<bool>.delayed(const Duration(milliseconds: 100), () => false),
        if (cancellationSignal != null) cancellationSignal.then((_) => true),
      ]);
      if (cancelled) throw const BrowserSessionException.cancelled();
    }
    if (!_live.containsKey(sessionId)) {
      throw const BrowserSessionException.cancelled();
    }
    throw BrowserTakeoverResumedException(sessionId);
  }
}

/// Bounded Linux mouse, keyboard and navigation input during takeover.
class LinuxLiveViewController {
  LinuxLiveViewController._(this._service, this.sessionId);

  final _AgentBrowserLiveController _service;
  final String sessionId;

  Future<void> userClick(double x, double y) =>
      _service._linuxInput(sessionId, 'user_click', {'x': x, 'y': y});

  Future<void> userScroll(double dx, double dy) =>
      _service._linuxInput(sessionId, 'user_scroll', {'dx': dx, 'dy': dy});

  Future<void> userType(String text) =>
      _service._linuxInput(sessionId, 'user_type', {'text': text});

  Future<void> userKey(String key) =>
      _service._linuxInput(sessionId, 'user_key', {'key': key});

  Future<void> userNavigate(String url) async {
    final checked = BrowserUrlPolicy.validate(url);
    if (!checked.allowed) {
      throw BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: checked.errorType ?? 'invalid_url',
      );
    }
    await _service._linuxInput(sessionId, 'user_navigate', {
      'url': checked.navigationUri.toString(),
    });
  }
}

/// The held action returns a fresh page view after the user gives control back.
class BrowserTakeoverResumedException implements Exception {
  const BrowserTakeoverResumedException(this.sessionId);

  final String sessionId;
}
