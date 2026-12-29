part of 'in_app_webview_browser_session_engine.dart';

class _EngineSession {
  _EngineSession({
    required this.sessionId,
    required this.runId,
    required this.createdAt,
    required this.bridge,
    required this.agent,
    required this.subresourcePolicy,
  });

  _WebViewTabGroup? group;
  String? tabId;
  String? observedPageId;
  String get pageId => observedPageId ?? 'native_$documentGeneration';
  String? lastTitle;
  final popupReplayFences = <({String url, DateTime expires})>[];
  DateTime? popupReplayOverflowStarted;
  DateTime? popupReplayOverflowUntil;

  void fencePopupReplay(String url, DateTime now) {
    popupReplayFences.removeWhere((fence) => !fence.expires.isAfter(now));
    final expires = now.add(const Duration(seconds: 5));
    if (popupReplayFences.length >= 32) {
      // Fail closed briefly, but never let popup spam freeze this tab forever.
      popupReplayOverflowStarted ??= now;
      final cap = popupReplayOverflowStarted!.add(const Duration(seconds: 15));
      popupReplayOverflowUntil = expires.isBefore(cap) ? expires : cap;
      return;
    }
    popupReplayFences.add((url: url, expires: expires));
  }

  bool consumePopupReplay(String? url, DateTime now) {
    popupReplayFences.removeWhere((fence) => !fence.expires.isAfter(now));
    final index = popupReplayFences.indexWhere((fence) => fence.url == url);
    if (index >= 0) {
      popupReplayFences.removeAt(index);
      return true;
    }
    return popupReplayOverflowUntil?.isAfter(now) ?? false;
  }

  WebViewChildSetup? childSetup;
  final references = <String, BrowserTabReference>{};
  final popupCleanups = <Future<void>>{};
  final popupViews = <HeadlessInAppWebView>{};
  final String sessionId;
  final int runId;
  final DateTime createdAt;
  final BrowserPageBridgeScript bridge;
  final BrowserPageAgentScript agent;
  final BrowserSubresourcePolicy subresourcePolicy;
  final List<BrowserDownloadCandidate> downloads = [];
  final Set<Future<void>> downloadTasks = {};
  final Set<CancelToken> downloadCancellations = {};
  final Set<_DownloadCleanup> downloadCleanups = {};
  int reservedDownloadFiles = 0;
  bool retired = false;
  Future<Object?>? nativeCdpPending;
  Future<void>? quarantine;
  int stagedDownloadBytes = 0;
  final Map<String, int> stagedDownloadPaths = {};

  void retire() {
    if (retired) return;
    retired = true;
    androidBridge?.retire();
    navigationGeneration++;
    liveUrl = null;
    for (final cancellation in downloadCancellations.toList()) {
      cancellation.cancel('browser_session_closed');
    }
  }

  final BrowserConsoleBuffer consoleBuffer = BrowserConsoleBuffer();
  String? downloadFailure;
  bool createdDownloadDirectory = false;
  HeadlessInAppWebView? webView;
  AndroidBrowserActionChannel? androidBridge;
  bool _nativeViewDisposed = false;
  bool _keepAliveDisposed = false;
  final InAppWebViewKeepAlive keepAlive = InAppWebViewKeepAlive();
  bool liveViewMounted = false;

  /// Answers this view's native callbacks after a live view closed.
  InAppWebViewController? callbackOwner;
  late InAppWebViewController controller;
  int? lastHttpErrorStatus;
  int navigationGeneration = 0;
  int documentGeneration = 0;
  int navigationSequence = 0;
  int agentOpenSequence = 0;
  bool hasSuccessfulOpen = false;
  int? actionStartSequence;
  bool hasNetworkNavigation = false;
  bool persistent = true;
  final Completer<void> bootstrapReady = Completer<void>();
  Completer<void> dialogOpened = Completer<void>();
  Completer<_DialogAnswer>? _dialogAnswer;
  String? _dialogType;
  String? _dialogMessage;
  String? _dialogDefaultValue;
  String? _dialogOrigin;
  BrowserTabDialog? _tabDialog;

  void requireNoPendingDialog() {
    // Never enqueue work in the frozen renderer: it could run after refusal.
    if (_dialogAnswer != null) {
      throw const BrowserSessionException.dialogPending();
    }
  }

  Map<String, Object?> get dialogState => {
    'pending': _dialogAnswer != null,
    if (_dialogType != null) 'type': _dialogType,
    if (_dialogMessage != null) 'message': _dialogMessage,
    if (_dialogDefaultValue != null) 'defaultValue': _dialogDefaultValue,
    if (_dialogOrigin != null) 'origin': _dialogOrigin,
    if (_tabDialog != null) 'dialog_id': _tabDialog!.id,
    if (_tabDialog != null) 'tab_id': _tabDialog!.tabId,
    if (_tabDialog != null) 'page_id': _tabDialog!.pageId,
  };

  Future<_DialogAnswer> holdDialog(
    String type,
    String message, {
    String? defaultValue,
    Uri? origin,
  }) async {
    if (retired) return const _DialogAnswer(false);
    _dialogType = type;
    _dialogMessage = message;
    _dialogDefaultValue = defaultValue;
    final source = origin?.hasAuthority == true
        ? origin
        : documentUrl ?? liveUrl;
    _dialogOrigin =
        source != null &&
            source.hasAuthority &&
            (source.scheme == 'https' || source.scheme == 'http')
        ? source.origin
        : '';
    final answer = Completer<_DialogAnswer>();
    _dialogAnswer = answer;
    final owner = group;
    if (owner != null) {
      // A dialog can arrive on a new document before its first snapshot.
      owner.tabs.observePage(tabId!, pageId, url: documentUrl);
      _tabDialog = owner.tabs.holdDialog(
        tabId!,
        pageId: pageId,
        type: type,
        message: message,
        answer: (accept, text) async {
          if (!identical(_dialogAnswer, answer) || answer.isCompleted) {
            throw const BrowserTabException(BrowserTabFault.staleDialog);
          }
          answer.complete(_DialogAnswer(accept, text));
        },
      );
    }
    final ticket = _tabDialog;
    if (!dialogOpened.isCompleted) dialogOpened.complete();
    final result = await boundedOr<_DialogAnswer>(
      answer.future,
      within: const Duration(seconds: 30),
      fallback: const _DialogAnswer(false),
      onFailure: LogEvents.agentBrowserDialogAnswerTimedOut,
      fields: {
        'operation': LogValue.token('native_dialog_wait'),
        'operationId': LogValue.ref(LogRef.uuid(ticket?.id)),
        'kind': LogValue.token(type),
      },
    );
    if (ticket != null &&
        owner != null &&
        !owner.stopping &&
        owner.tabs.ownsTab(tabId!)) {
      owner.tabs.dialogClosedExternally(tabId!, ticket);
    }
    if (!identical(_dialogAnswer, answer)) return result;
    _tabDialog = null;
    _dialogAnswer = null;
    _dialogType = null;
    _dialogMessage = null;
    _dialogDefaultValue = null;
    _dialogOrigin = null;
    dialogOpened = Completer<void>();
    return result;
  }

  void recordAlert(String message) {
    if (retired) return;
    _dialogType = 'alert';
    _dialogMessage = message.length <= 500
        ? message
        : message.substring(0, 500);
  }

  bool answerDialog(bool accept, String? promptText) {
    final answer = _dialogAnswer;
    if (answer == null || answer.isCompleted) return false;
    answer.complete(_DialogAnswer(accept, promptText));
    return true;
  }

  Completer<_NavigationOutcome>? _navigation;
  _NavigationOutcome? lastNavigationOutcome;
  var _navigationStarted = false;
  bool awaitingPageStart = false;
  Uri? expectedPageStart;
  Uri? documentUrl;
  Uri? checkedHistoryUrl;
  num? committedTimeOrigin;
  bool hasCommittedDocument = false;
  Uri? liveUrl;
  int allowedHop = 0;
  final navigationChecks = <Future<String?>>{};

  Completer<_NavigationOutcome> beginNavigation() {
    completeNavigation(
      const _NavigationOutcome.blocked('browser_engine_unavailable'),
    );
    final completer = Completer<_NavigationOutcome>();
    lastNavigationOutcome = null;
    navigationSequence++;
    _navigation = completer;
    _navigationStarted = false;
    awaitingPageStart = false;
    expectedPageStart = null;
    checkedHistoryUrl = null;
    return completer;
  }

  bool isDocumentFragment(Uri? target) =>
      documentUrl != null &&
      target != null &&
      target.fragment != documentUrl!.fragment &&
      target.replace(fragment: '') == documentUrl!.replace(fragment: '');

  void waitForPageStart(Uri? target) {
    awaitingPageStart = true;
    expectedPageStart = target;
    allowedHop++;
    _navigationStarted = false;
  }

  Uri? _pageAddress(Uri? url) => url?.replace(
    path: url.path.isEmpty ? '/' : url.path,
    queryParameters: url.hasQuery ? url.queryParametersAll : null,
  );

  void markNavigationStarted([Uri? url]) {
    // Chromium may spell the requested URL differently (IDN, escaping).
    // Reject only a known old document's start while a different one is due.
    // Encoded hosts may be aliases of native ASCII IDNs, so that comparison
    // cannot prove a stale start. Every final URL still passes URL/DNS policy.
    if (awaitingPageStart &&
        documentUrl != null &&
        expectedPageStart != null &&
        !documentUrl!.host.contains('%') &&
        !expectedPageStart!.host.contains('%') &&
        _pageAddress(url) == _pageAddress(documentUrl) &&
        _pageAddress(expectedPageStart) != _pageAddress(documentUrl)) {
      return;
    }
    navigationGeneration++;
    documentGeneration++;
    observedPageId = null;
    references.clear();
    if (group != null && !group!.stopping && tabId != null) {
      group!.tabs.observePage(tabId!, pageId, url: url);
    }
    awaitingPageStart = false;
    documentUrl = url;
    checkedHistoryUrl = null;
    // The inert Apple bootstrap exemption ends when a public page starts,
    // including explicit loadUrl calls that have no override callback.
    if (url?.scheme == 'http' || url?.scheme == 'https') {
      hasNetworkNavigation = true;
    }
    _navigationStarted = true;
    // A navigation the page itself started (form submit, JS redirect) still
    // needs a completer so callers can await it.
    if (_navigation == null) {
      beginNavigation();
      _navigationStarted = true;
    }
  }

  bool ownsNavigation(Completer<_NavigationOutcome> navigation) =>
      !retired && identical(_navigation, navigation);

  void requireNavigation(Completer<_NavigationOutcome> navigation) {
    if (!ownsNavigation(navigation)) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_engine_unavailable',
      );
    }
  }

  void completeNavigation(_NavigationOutcome outcome) {
    final completer = _navigation;
    if (completer != null && !completer.isCompleted) {
      lastNavigationOutcome = outcome;
      completer.complete(outcome);
    }
    _navigation = null;
    _navigationStarted = false;
    awaitingPageStart = false;
    expectedPageStart = null;
    navigationChecks.clear();
  }

  Future<bool> waitForNavigationStart(
    Completer<_NavigationOutcome> navigation, {
    required Duration grace,
    required Duration poll,
  }) async {
    final deadline = DateTime.now().add(grace);
    while (DateTime.now().isBefore(deadline)) {
      if (navigation.isCompleted || _navigationStarted) return true;
      await Future<void>.delayed(poll);
    }
    return navigation.isCompleted || _navigationStarted;
  }

  void abandonNavigation(Completer<_NavigationOutcome> navigation) {
    if (identical(_navigation, navigation)) {
      _navigation = null;
      _navigationStarted = false;
      awaitingPageStart = false;
      expectedPageStart = null;
      navigationChecks.clear();
    }
  }

  Future<void> dispose() async {
    retire();
    Object? failure;
    StackTrace? stack;
    Future<void> attempt(Future<void> Function() body) async {
      try {
        await body();
      } catch (error, trace) {
        failure ??= error;
        stack ??= trace;
        AppLogger.instance.event(
          LogEvents.agentBrowserSessionCleanupDegraded,
          fields: {'failureType': LogValue.errorType(error)},
        );
      }
    }

    await attempt(() async {
      try {
        await Future.wait(popupCleanups.toList());
      } finally {
        popupCleanups.clear();
      }
    });
    for (final child in popupViews.toList()) {
      await attempt(() async {
        await child.dispose();
        popupViews.remove(child);
      });
    }
    await attempt(() async {
      await androidBridge?.close();
    });
    await attempt(() async {
      await Future.wait(downloadTasks.toList());
    });
    await attempt(() async {
      await Future.wait(
        downloadCleanups.toList().map((owner) => owner.finish()),
      );
    });
    final completer = _navigation;
    if (completer != null && !completer.isCompleted) {
      completer.complete(
        const _NavigationOutcome.failed(
          'browser_session_closed',
          status: BrowserNavigationStatus.cancelled,
        ),
      );
    }
    _navigation = null;
    answerDialog(false, null);
    // A failed body cancellation retains IO/lease cleanup debt, but cannot
    // leave the exact retired native view or keep-alive authority active.
    if (!_nativeViewDisposed) {
      await attempt(() async {
        await webView?.dispose();
        _nativeViewDisposed = true;
      });
    }
    if (liveViewMounted && !_keepAliveDisposed) {
      await attempt(() async {
        await InAppWebViewController.disposeKeepAlive(keepAlive);
        _keepAliveDisposed = true;
      });
    }
    final owner = callbackOwner;
    if (owner != null) {
      await attempt(() async {
        owner.dispose();
        callbackOwner = null;
      });
    }
    if (failure != null) Error.throwWithStackTrace(failure!, stack!);
  }
}

class _DialogAnswer {
  const _DialogAnswer(this.accept, [this.text]);
  final bool accept;
  final String? text;
}

class _NavigationOutcome {
  const _NavigationOutcome.completed({
    this.finalUrl,
    this.sequence,
    this.document,
  }) : status = BrowserNavigationStatus.completed,
       errorType = null,
       blockedTarget = null;

  const _NavigationOutcome.none()
    : status = BrowserNavigationStatus.completed,
      errorType = null,
      blockedTarget = null,
      finalUrl = null,
      sequence = null,
      document = null;

  const _NavigationOutcome.blocked(String this.errorType, {Uri? target})
    : status = BrowserNavigationStatus.blocked,
      blockedTarget = target,
      finalUrl = null,
      sequence = null,
      document = null;

  const _NavigationOutcome.failed(
    String this.errorType, {
    this.status = BrowserNavigationStatus.failed,
  }) : blockedTarget = null,
       finalUrl = null,
       sequence = null,
       document = null;

  final Uri? finalUrl;
  final int? sequence;
  final int? document;
  final Uri? blockedTarget;
  final BrowserNavigationStatus status;
  final String? errorType;

  bool get isSuccess => status == BrowserNavigationStatus.completed;
}

/// Owns admission before DNS, profile lookup or native startup can suspend.
class _PendingBrowserStart {
  _PendingBrowserStart(this.sessionId, this.runId);
  final String sessionId;
  final int runId;
  final settled = Completer<void>();
  late Future<_EngineSession> result;
  _EngineSession? state;
  bool cancelled = false;
  void cancel() {
    cancelled = true;
    state?.retire();
  }
}

/// Retains only exact download cleanup authority after its session retires.
class _DownloadCleanup {
  _DownloadCleanup(this.state);
  final _EngineSession state;
  Dio? dio;
  CancelToken? cancellation;
  Timer? deadline;
  StreamIterator<Uint8List>? body;
  Future<void>? bodyCancellation;
  Future<void>? httpSettled;
  final pendingSetup = <Future<void>>{};
  RandomAccessFile? output;
  File? partial;
  int written = 0;
  bool published = false;
  bool reservationReleased = false;
  Future<void>? _finishing;

  Future<void> finish() {
    final joining = _finishing;
    if (joining != null) return joining;
    late Future<void> owned;
    owned = _finish().whenComplete(() {
      _finishing = null;
    });
    _finishing = owned;
    return owned;
  }

  Future<void> _finish() async {
    Object? firstFailure;
    StackTrace? firstStack;
    Future<void> attempt(String phase, FutureOr<void> Function() close) async {
      try {
        await close();
      } on Object catch (error, stack) {
        firstFailure ??= error;
        firstStack ??= stack;
        AppLogger.instance.event(
          LogEvents.agentBrowserSessionCleanupDegraded,
          fields: {
            'failureType': LogValue.errorType(error),
            'phase': LogValue.token(phase),
          },
        );
      }
    }

    deadline?.cancel();
    cancellation?.cancel('browser_download_complete');
    await attempt('download_transport', () {
      dio?.close(force: true);
    });
    await Future.wait([
      attempt('download_stream', () async {
        // A failed first cancellation remains debt. StreamIterator clears its
        // subscription even on failure: repeating cancel can be a false receipt.
        bodyCancellation ??= body?.cancel();
        await bodyCancellation;
      }),
      attempt('download_http', () async {
        await httpSettled;
      }),
      attempt('download_setup', () async {
        await Future.wait(pendingSetup.toList());
      }),
      (() async {
        await attempt('download_file', () async {
          final file = output;
          if (file != null) {
            await file.close();
            output = null;
          }
        });
        if (!published) {
          await attempt('download_stage', () async {
            final file = partial;
            if (file != null && await file.exists()) await file.delete();
            partial = null;
          });
        }
      })(),
    ]);
    if (firstFailure != null) {
      Error.throwWithStackTrace(firstFailure!, firstStack!);
    }
    if (!published && !reservationReleased) {
      state.stagedDownloadBytes -= written;
      state.reservedDownloadFiles--;
      reservationReleased = true;
    }
    final token = cancellation;
    if (token != null) state.downloadCancellations.remove(token);
    state.downloadCleanups.remove(this);
  }
}

// A group owns the lease independently of any physical page, including page one.
class _WebViewTabGroup {
  _WebViewTabGroup(this.id, this.runId, this.createdAt, this.tabs, this.seed);
  final String id;
  final int runId;
  final DateTime createdAt;
  final BrowserTabController<_EngineSession> tabs;
  final _EngineSession seed;
  Object selectionIdentity = Object();
  int selectionRevision = 0;
  bool stopping = false;
  bool userTakeover = false;
  final popupLimit = <String, Object?>{};
  final downloadOwners = <String, _EngineSession>{};
}

class _OwnedWebViewTabHost implements WebViewPopupHost<_EngineSession> {
  _OwnedWebViewTabHost(this.engine, this.group, this.parent, this.target);
  final InAppWebViewBrowserSessionEngine engine;
  final _WebViewTabGroup group;
  final _EngineSession parent;
  final Uri target;

  @override
  _EngineSession createPausedChild({int? windowId}) =>
      _EngineSession(
          sessionId: const Uuid().v4(),
          runId: group.runId,
          createdAt: group.createdAt,
          bridge: BrowserPageBridgeScript(
            contentWorld: parent.bridge.contentWorld,
          ),
          agent: BrowserPageAgentScript(
            contentWorld: parent.agent.contentWorld,
            readOnlyActions: engine._platform == TargetPlatform.android,
          ),
          subresourcePolicy: BrowserSubresourcePolicy(
            hostLookup: engine._hostLookup,
          ),
        )
        ..group = group
        ..persistent = parent.persistent;

  @override
  Future<void> prepareChild(
    _EngineSession child,
    WebViewChildSetup setup, {
    int? windowId,
  }) async {
    child.tabId = group.tabs
        .list()
        .firstWhere((tab) => identical(group.tabs.pageFor(tab.id), child))
        .id;
    child.childSetup = setup;
    group.tabs.observePage(child.tabId!, child.pageId);
    final start = _PendingBrowserStart(child.sessionId, group.runId)
      ..state = child;
    engine._starts[child.sessionId] = start;
    start.result = engine._startSession(start, target);
    await start.result;
  }

  @override
  Future<void> loadChild(_EngineSession child, Uri url) async {
    final outcome = await engine._navigate(child, (navigation) async {
      child.requireNavigation(navigation);
      await child.controller.loadUrl(
        urlRequest: URLRequest(url: WebUri.uri(url)),
      );
    });
    if (!outcome.isSuccess) {
      throw BrowserSessionException(
        status: outcome.status,
        errorType: outcome.errorType ?? 'navigation_failed',
      );
    }
    child.documentUrl = url;
    group.tabs.observePage(child.tabId!, child.pageId, url: url);
  }

  @override
  Future<void> adoptChild(_EngineSession child, int windowId) async {
    throw const BrowserTabException(BrowserTabFault.nativeChildUnsupported);
  }
}

// Group/tab lifetime and live selection stay independent of physical view startup.
mixin _WebViewTabs on _WebViewProfileLivePlumbing, _WebViewNavigation
    implements
        BrowserTabsSessionEngine,
        BrowserActiveTabLiveEngine,
        BrowserTakeoverSessionEngine {
  BrowserHostLookup? get _hostLookup;
  Map<String, _WebViewTabGroup> get _groups;
  Map<String, Future<void>> get _closingSessions;
  BrowserSessionAdmission get _sessionAdmission;
  Map<String, _PendingBrowserStart> get _starts;
  StreamController<BrowserLiveNavigation> get _liveNavigations;
  HeadlessInAppWebView Function(
    int,
    Future<NavigationActionPolicy> Function(
      InAppWebViewController,
      NavigationAction,
    ),
  )?
  get _popupCancellationFactory;
  Future<void> _disposeSessionResources(
    String sessionId,
    _EngineSession? engineSession, {
    bool releaseGroup = true,
  });
  _WebViewTabGroup _admitGroup(_EngineSession state) {
    final group = _WebViewTabGroup(
      state.sessionId,
      state.runId,
      state.createdAt,
      BrowserTabController<_EngineSession>(
        runId: state.runId,
        sessionId: state.sessionId,
        closePage: _closePhysicalTab,
      ),
      state,
    );
    _groups[state.sessionId] = group;
    state.group = group;
    state.tabId = group.tabs.admit(state).id;
    group.tabs.observePage(state.tabId!, state.pageId, url: state.documentUrl);
    return group;
  }

  @override
  void setUserTakeover(String sessionId, bool active) {
    // Handback still owns the group when its last physical tab has closed.
    final group = _groups[sessionId] ?? _admitGroup(_requireSession(sessionId));
    group.userTakeover = active;
  }

  @override
  _EngineSession _activeSession(String sessionId) {
    final group = _groups[sessionId];
    if (group != null) {
      final state = group.tabs.activePage;
      if (state == null || state.retired) {
        throw const BrowserSessionException.cancelled();
      }
      return state;
    }
    return _requireSession(sessionId);
  }

  @override
  _EngineSession? _rootLiveSession(String sessionId) =>
      _groups[sessionId]?.tabs.activePage ?? _sessions[sessionId];

  @override
  Map<String, Object?> tabMetadata(String sessionId) {
    final group = _groups[sessionId];
    if (group == null) return const {};
    final receipt = Map<String, Object?>.of(group.popupLimit);
    group.popupLimit.clear();
    return {
      'active_tab_id': group.tabs.activeId,
      'tab_id': group.tabs.activeId,
      'tab_count': group.tabs.list().length,
      'new_tab_ids': const <String>[],
      'platform_limits': ['popup_unsupported'],
      ...receipt,
    };
  }

  @override
  Future<Map<String, Object?>> tabs(
    BrowserSession session, {
    required String action,
    Uri? url,
    String? tabId,
    bool activate = true,
  }) async {
    final group =
        _groups[session.id] ?? _admitGroup(_requireSession(session.id));
    if (group.runId != session.runId || group.stopping) {
      throw const BrowserSessionException.cancelled();
    }
    final opened = <String>[];
    if (action == 'open') {
      if (url == null) {
        throw const BrowserSessionException(
          status: BrowserNavigationStatus.blocked,
          errorType: 'browser_invalid_request',
        );
      }
      final parent = group.tabs.activePage ?? group.seed;
      final adapter = WebViewPopupAdapter<_EngineSession>(
        tabs: group.tabs,
        host: _OwnedWebViewTabHost(
          this as InAppWebViewBrowserSessionEngine,
          group,
          parent,
          url,
        ),
        platform: _platform,
        setup: WebViewChildSetup(
          contentWorld: parent.agent.contentWorld,
          settings: browserWebViewSettings(
            _platform,
            persistent: parent.persistent,
          ),
          scripts: [
            parent.bridge.initialUserScript,
            parent.agent.initialUserScript,
          ],
          navigationBlockError: navigationBlockError,
          shouldBlockResource: parent.subresourcePolicy.shouldBlock,
        ),
      );
      final child = await adapter.openOwned(url, activate: activate);
      opened.add(child.id);
    } else if (action == 'switch') {
      group.tabs.switchTo(tabId!);
    } else if (action == 'close') {
      await group.tabs.close(tabId!);
    } else if (action != 'list') {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_invalid_request',
      );
    }
    if (action != 'list') {
      group.selectionIdentity = Object();
      group.selectionRevision++;
    }
    return {
      ...tabMetadata(session.id),
      'tabs': [for (final tab in group.tabs.list()) tab.toToolJson()],
      'new_tab_ids': opened,
      'tab_changed': action != 'list',
    };
  }

  @override
  Object? activeLiveTabIdentity(String sessionId) =>
      _groups[sessionId]?.selectionIdentity ??
      super.activeLiveTabIdentity(sessionId);

  @override
  BrowserLiveTabSelection? currentLiveTabSelection(String sessionId) {
    final group = _groups[sessionId];
    final state = group?.tabs.activePage;
    if (group == null || state == null || state.retired) return null;
    return BrowserLiveTabSelection(
      BrowserSession.create(
        id: group.id,
        runId: group.runId,
        currentUrl: state.liveUrl ?? state.documentUrl,
        now: _now(),
      ),
      group.selectionIdentity,
      title: state.lastTitle,
      loading: state._navigation != null,
    );
  }

  @override
  Future<BrowserLiveTabSelection> selectLiveTab(
    String sessionId,
    String tabId,
  ) async {
    final group = _groups[sessionId];
    if (group == null || group.stopping) {
      throw const BrowserSessionException.cancelled();
    }
    group.tabs.switchTo(tabId);
    group.selectionIdentity = Object();
    group.selectionRevision++;
    return currentLiveTabSelection(sessionId)!;
  }

  @override
  Future<Map<String, Object?>> pendingTabDialog(
    BrowserSession session,
    String tabId,
  ) async {
    final group = _groups[session.id];
    if (group == null || group.runId != session.runId) {
      throw const BrowserSessionException.cancelled();
    }
    return group.tabs.pageFor(tabId).dialogState;
  }

  @override
  Future<bool> answerTabDialog(
    BrowserSession session, {
    required String tabId,
    required String pageId,
    required String dialogId,
    required bool accept,
    String? promptText,
  }) async {
    final group = _groups[session.id];
    if (group == null || group.runId != session.runId) {
      throw const BrowserSessionException.cancelled();
    }
    final dialog = group.tabs.pendingDialog(tabId);
    if (dialog == null || dialog.id != dialogId || dialog.pageId != pageId) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_dialog_changed',
      );
    }
    await group.tabs.answerDialog(
      tabId,
      dialog,
      accept: accept,
      promptText: promptText,
    );
    return true;
  }

  @override
  void _recordTabObservation(_EngineSession state, BrowserAxSnapshot snapshot) {
    final group = state.group;
    if (group == null || state.retired) return;
    state.observedPageId = snapshot.doc;
    group.tabs.observePage(state.tabId!, snapshot.doc, url: snapshot.url);
    for (final node in snapshot.nodes) {
      state.references[node.ref] = group.tabs.bindReference(
        state.tabId!,
        frameId: 'main',
        ref: node.ref,
      );
    }
    while (state.references.length > 3000) {
      state.references.remove(state.references.keys.first);
    }
  }

  Future<void> _closePhysicalTab(_EngineSession state) async {
    state.retire();
    final start = _starts[state.sessionId];
    start?.cancel();
    if (start != null) await start.settled.future;
    await _disposeSessionResources(state.sessionId, state, releaseGroup: false);
    _sessions.remove(state.sessionId);
  }

  @override
  void _publishNativeNavigation(
    _EngineSession state,
    InAppWebViewController controller, {
    Uri? url,
    String? title,
  }) {
    unawaited(
      _readNativeNavigation(
        state,
        controller,
        url: url,
        title: title,
      ).then<void>(
        (event) {
          if (event != null && !_liveNavigations.isClosed) {
            _liveNavigations.add(event);
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentBrowserObservationTimedOut
                : LogEvents.agentBrowserObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'in_app_webview_engine_session',
              operation: 'publish_native_navigation',
              category: 'agent',
            ),
          );

          if (!_liveNavigations.isClosed) {
            _liveNavigations.addError(error, stackTrace);
          }
        },
      ),
    );
  }

  Future<BrowserLiveNavigation?> _readNativeNavigation(
    _EngineSession state,
    InAppWebViewController controller, {
    Uri? url,
    String? title,
  }) async {
    final generation = state.navigationGeneration;
    final selection = state.group?.selectionIdentity;
    final currentUrl = url ?? await _currentUrl(state);
    if (currentUrl == null) return null;
    final currentTitle = title ?? await controller.getTitle();
    final canGoBack = await controller.canGoBack();
    final canGoForward = await controller.canGoForward();
    if (generation != state.navigationGeneration ||
        !identical(_sessions[state.sessionId], state)) {
      return null;
    }
    final group = state.group;
    if (group != null &&
        (!identical(group.tabs.activePage, state) ||
            !identical(group.selectionIdentity, selection))) {
      return null;
    }
    state.lastTitle = currentTitle;
    state.liveUrl = currentUrl;
    return BrowserLiveNavigation(
      sessionId: group?.id ?? state.sessionId,
      url: currentUrl,
      title: currentTitle,
      canGoBack: canGoBack,
      canGoForward: canGoForward,
    );
  }

  Future<bool> _onCreateWindow(
    _EngineSession state,
    CreateWindowAction action,
  ) => _refuseNativePopup(
    state,
    action.request.url?.uriValue,
    action.windowId,
    // Apple 1.1.2 omits hasGesture. WK's link activation is its user signal.
    hasGesture:
        action.hasGesture == true ||
        (_isApple(_platform) &&
            action.hasGesture == null &&
            action.navigationType == NavigationType.LINK_ACTIVATED),
  );

  Future<bool> _refuseNativePopup(
    _EngineSession state,
    Uri? url,
    int windowId, {
    bool hasGesture = false,
  }) async {
    if (state.retired) return false;
    final group = state.group ?? _admitGroup(state);
    if (group.userTakeover &&
        hasGesture &&
        state.dialogState['pending'] != true) {
      if (_platform != TargetPlatform.android) {
        // Windows and Apple replay a refused user popup themselves. Adding
        // a loadUrl here would send the user's request twice.
        return false;
      }
      final hit = await state.controller.getHitTestResult();
      final link =
          hit?.type == InAppWebViewHitTestResultType.SRC_ANCHOR_TYPE ||
          hit?.type == InAppWebViewHitTestResultType.SRC_IMAGE_ANCHOR_TYPE;
      if (link &&
          url != null &&
          hit?.extra == url.toString() &&
          !state.retired &&
          group.userTakeover &&
          await navigationBlockError(url, isMainFrame: true) == null &&
          !state.retired &&
          group.userTakeover) {
        await state.controller.loadUrl(
          urlRequest: URLRequest(url: WebUri.uri(url)),
        );
        return false;
      }
      // A non-link hit has no reliable popup URL. Keep the typed limit below.
    }
    group.popupLimit.clear();
    group.popupLimit.addAll({'popup_limit': 'popup_unsupported'});
    // Android's URL is a hit-test result, not the popup request. Never use it.
    if (_platform != TargetPlatform.android && url != null) {
      final validation = BrowserUrlPolicy.validate(url.toString());
      if (validation.allowed) {
        group.popupLimit['popup_url'] = safeBrowserUrl(url)?.toString();
      }
    }
    if (_platform == TargetPlatform.windows) {
      // 0.6.0 asynchronously replays each refused child in the parent.
      if (url != null) state.fencePopupReplay(url.toString(), _now());
      return false;
    }
    if (!_isApple(_platform)) return false;
    final cancelled = Completer<void>();
    Future<NavigationActionPolicy> cancel(
      InAppWebViewController controller,
      NavigationAction action,
    ) async {
      if (!cancelled.isCompleted) cancelled.complete();
      return NavigationActionPolicy.CANCEL;
    }

    final child =
        _popupCancellationFactory?.call(windowId, cancel) ??
        HeadlessInAppWebView(
          windowId: windowId,
          shouldOverrideUrlLoading: cancel,
          initialSettings: InAppWebViewSettings(
            useShouldOverrideUrlLoading: true,
          ),
        );
    state.popupViews.add(child);
    final cleanup = () async {
      try {
        await child.run();
        await bounded(
          cancelled.future,
          within: const Duration(seconds: 5),
          onTimeout: LogEvents.agentBrowserSessionCleanupTimedOut,
        );
        // Let the callback's CANCEL reach the plugin before disposing the child.
        await Future<void>.delayed(Duration.zero);
      } finally {
        await child.dispose();
        state.popupViews.remove(child);
      }
    }();
    state.popupCleanups.add(cleanup);
    unawaited(
      cleanup.then<void>(
        (_) {
          state.popupCleanups.remove(cleanup);
        },
        onError: (Object error) {
          AppLogger.instance.event(
            LogEvents.agentBrowserSessionCleanupDegraded,
            fields: {
              'failureType': LogValue.errorType(error),
              'phase': LogValue.token('popup_cancel'),
            },
          );
        },
      ),
    );
    return true;
  }

  @visibleForTesting
  List<String> get nativeSessionIds => List.unmodifiable(_sessions.keys);

  @visibleForTesting
  void attachController(
    BrowserSession session,
    InAppWebViewController controller, {
    AndroidBrowserActionChannel? androidBridge,
    HeadlessInAppWebView? ownedView,
  }) {
    if (!_sessionAdmission.tryAcquire(session.id)) {
      throw StateError('browser_session_busy');
    }
    final state = _EngineSession(
      sessionId: session.id,
      runId: session.runId,
      createdAt: session.createdAt,
      bridge: BrowserPageBridgeScript(
        contentWorld: _platform == TargetPlatform.android
            ? ContentWorld.PAGE
            : InAppWebViewBrowserSessionEngine._isolatedPageWorld,
      ),
      agent: BrowserPageAgentScript(
        readOnlyActions: _platform == TargetPlatform.android,
        contentWorld: _platform == TargetPlatform.android
            ? ContentWorld.PAGE
            : InAppWebViewBrowserSessionEngine._isolatedPageWorld,
      ),
      subresourcePolicy: BrowserSubresourcePolicy(hostLookup: _hostLookup),
    );
    state.controller = controller;
    state.documentUrl = session.currentUrl;
    state.hasSuccessfulOpen = true;
    state.androidBridge = androidBridge;
    state.webView = ownedView;
    _sessions[session.id] = state;
  }

  @visibleForTesting
  void nativeNavigationStarted(String sessionId, {Uri? url}) =>
      _requireSession(sessionId).markNavigationStarted(url);

  @visibleForTesting
  Future<void> nativeNavigationLoadStopped(
    String sessionId,
    InAppWebViewController controller,
    WebUri? url,
  ) => _onLoadStop(_requireSession(sessionId), controller, url);

  @visibleForTesting
  Future<void> nativeVisitedHistoryUpdated(
    String sessionId,
    InAppWebViewController controller,
    WebUri? url,
  ) => _onVisitedHistory(_requireSession(sessionId), controller, url);

  @visibleForTesting
  void nativeNavigationCompleted(String sessionId) => _requireSession(
    sessionId,
  ).completeNavigation(const _NavigationOutcome.completed());

  @visibleForTesting
  Future<bool> nativeConfirmRequested(String sessionId, String message) async =>
      (await _requireSession(sessionId).holdDialog('confirm', message)).accept;

  @visibleForTesting
  Future<(bool, String?)> nativePromptRequested(
    String sessionId,
    String message,
    String defaultValue,
  ) async {
    final answer = await _requireSession(
      sessionId,
    ).holdDialog('prompt', message, defaultValue: defaultValue);
    return (answer.accept, answer.text);
  }

  @visibleForTesting
  Future<bool> nativeBeforeUnloadRequested(
    String sessionId,
    String message,
  ) async => (await _requireSession(
    sessionId,
  ).holdDialog('beforeunload', message)).accept;

  @visibleForTesting
  Future<void> nativeAlertRequested(String sessionId, String message) async {
    await _requireSession(sessionId).holdDialog('alert', message);
  }

  @visibleForTesting
  Future<NavigationActionPolicy> nativeNavigationOverrideRequested(
    String sessionId,
    NavigationAction action,
  ) => _overrideUrlLoading(_requireSession(sessionId), action);

  @visibleForTesting
  Future<bool> nativeCreateWindowRequested(
    String sessionId,
    CreateWindowAction action,
  ) => _onCreateWindow(_requireSession(sessionId), action);

  @visibleForTesting
  Future<bool> nativePopupRequested(
    String sessionId,
    Uri url, {
    int windowId = 1,
    bool hasGesture = false,
  }) => _refuseNativePopup(
    _requireSession(sessionId),
    url,
    windowId,
    hasGesture: hasGesture,
  );

  Future<void> _closeGroup(_WebViewTabGroup group) {
    final sessionId = group.id;
    final joining = _closingSessions[sessionId];
    if (joining != null) return joining;
    group.stopping = true;
    _sessionAdmission.retainRetiredCleanup(
      sessionId,
      () => closeSession(sessionId),
    );
    final owned = () async {
      try {
        await group.tabs.closeAll();
        await _disposeSessionResources(sessionId, null);
        _groups.remove(sessionId);
        clearLiveTab(sessionId);
      } finally {
        final Object? removed = _closingSessions.remove(sessionId);
        assert(removed != null);
      }
    }();
    _closingSessions[sessionId] = owned;
    return owned;
  }
}
