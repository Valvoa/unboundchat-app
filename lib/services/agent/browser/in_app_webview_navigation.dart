part of 'in_app_webview_browser_session_engine.dart';

// A load owns its redirect checks. Document/history revisions still fence
// actions, but cannot cancel the URL check for their own navigation.
mixin _WebViewNavigation on _WebViewPageObservations {
  TargetPlatform get _platform;
  Future<void> _closeQuarantinedSession(_EngineSession state);
  Future<String?> navigationBlockError(
    Uri url, {
    required bool isMainFrame,
    bool initialDocument = false,
  });

  void _publishNativeNavigation(
    _EngineSession state,
    InAppWebViewController controller, {
    Uri? url,
  });

  Future<NavigationActionPolicy> _overrideUrlLoading(
    _EngineSession engineSession,
    NavigationAction action,
  ) async {
    if (engineSession.retired) return NavigationActionPolicy.CANCEL;
    if (action.isForMainFrame != false &&
        engineSession.consumePopupReplay(
          action.request.url?.toString(),
          _now(),
        )) {
      // A delayed popup replay cannot finish a different explicit load.
      if (!engineSession.awaitingPageStart ||
          engineSession.expectedPageStart == action.request.url?.uriValue) {
        engineSession.completeNavigation(
          _NavigationOutcome.blocked(
            AppErrorCode.popupReplayFenced,
            target: action.request.url?.uriValue,
          ),
        );
      }
      return NavigationActionPolicy.CANCEL;
    }
    if (engineSession.dialogState['pending'] == true) {
      return NavigationActionPolicy.CANCEL;
    }
    final isMainFrame = action.isForMainFrame != false;
    if (isMainFrame) engineSession.navigationGeneration++;
    // Document/history callbacks can arrive during DNS. They belong
    // to this load; only a new explicit load or user action replaces
    // its owner. Child frames cannot replace the main-frame owner.
    final userNavigation =
        action.isRedirect != true &&
        (action.hasGesture == true ||
            action.navigationType == NavigationType.LINK_ACTIVATED);
    final navigation = isMainFrame
        ? userNavigation
              ? engineSession.beginNavigation()
              : engineSession._navigation ?? engineSession.beginNavigation()
        : null;
    final target = action.request.url;
    if (isMainFrame && _platform == TargetPlatform.android) {
      // Android cancels natively, then reissues loadUrl after ALLOW. The
      // cancelled request can stop before that new document even starts.
      engineSession.waitForPageStart(target?.uriValue);
      if (engineSession.isDocumentFragment(target?.uriValue)) {
        engineSession.awaitingPageStart = false;
      }
    }
    if (target == null) {
      if (isMainFrame) {
        engineSession.completeNavigation(
          const _NavigationOutcome.blocked('missing_url'),
        );
      }
      return NavigationActionPolicy.CANCEL;
    }
    // Redirects, click/JS-triggered navigations, and frame loads all
    // pass through here: re-run both the literal URL policy and the
    // DNS-resolution check so a redirect to an internal hostname is
    // blocked the same way an explicit openUrl would be.
    final check = navigationBlockError(
      target.uriValue,
      isMainFrame: isMainFrame,
      initialDocument: !engineSession.hasNetworkNavigation,
    );
    if (isMainFrame) engineSession.navigationChecks.add(check);
    final String? blockedError;
    try {
      blockedError = await check;
    } finally {
      engineSession.navigationChecks.remove(check);
    }
    if (engineSession.retired ||
        navigation != null && !engineSession.ownsNavigation(navigation)) {
      // A stale callback must not complete the replacement load.
      return NavigationActionPolicy.CANCEL;
    }
    if (blockedError != null) {
      if (isMainFrame) {
        engineSession.completeNavigation(
          _NavigationOutcome.blocked(
            blockedError,
            target: Uri.tryParse(target.toString()),
          ),
        );
      }
      return NavigationActionPolicy.CANCEL;
    }
    if (isMainFrame && (target.scheme == 'http' || target.scheme == 'https')) {
      engineSession.hasNetworkNavigation = true;
    }
    return NavigationActionPolicy.ALLOW;
  }

  Future<void> _onVisitedHistory(
    _EngineSession state,
    InAppWebViewController controller,
    WebUri? url,
  ) async {
    if (state.retired) return;
    final history = ++state.navigationGeneration;
    _publishNativeNavigation(state, controller, url: url?.uriValue);
    if (url?.toString() == 'about:blank') return;
    final navigation =
        state._navigation ??
        (state.actionStartSequence == state.navigationSequence
            ? state.beginNavigation()
            : null);
    final document = state.documentGeneration;
    final check = url == null
        ? Future<String?>.value('missing_url')
        : navigationBlockError(url.uriValue, isMainFrame: true);
    state.navigationChecks.add(check);
    final String? blocked;
    try {
      blocked = await check;
    } finally {
      state.navigationChecks.remove(check);
    }
    if (state.retired ||
        navigation != null && !state.ownsNavigation(navigation) ||
        document != state.documentGeneration) {
      return;
    }
    if (blocked != null) {
      state.completeNavigation(
        _NavigationOutcome.blocked(blocked, target: url?.uriValue),
      );
      await _quarantinePage(state, error: blocked, target: url?.uriValue);
      return;
    }
    // A committed document can change its address while resources still load.
    // Let readiness follow the latest policy-checked history entry, retaining
    // the document/timeOrigin fence against a previous document's samples.
    if (state._navigationStarted &&
        !state.awaitingPageStart &&
        history == state.navigationGeneration) {
      state.checkedHistoryUrl = url?.uriValue;
    }
    // History API and fragment changes have no load-stop. A real document
    // load keeps its owner until its load-stop installs the page bridges.
    if (navigation != null &&
        !state._navigationStarted &&
        !state.awaitingPageStart) {
      await _completeLoadedNavigation(state, navigation, document: document);
    }
  }

  Future<Map<String, dynamic>?> _documentReadiness(
    InAppWebViewController controller,
  ) async {
    final value = await boundedOr<Object?>(
      controller.evaluateJavascript(
        source: '''
JSON.stringify({readyState: document.readyState, url: location.href,
  timeOrigin: performance.timeOrigin})
''',
      ),
      fallback: null,
      within: const Duration(seconds: 1),
      onFailure: LogEvents.agentBrowserLiveControlFailed,
      fields: {'phase': LogValue.token('document_readiness')},
    );
    if (value is! String) return null;
    final decoded = jsonDecode(value);
    return decoded is Map<String, dynamic> ? decoded : null;
  }

  // Load-stop waits for all resources. A usable document must also settle
  // when an ad/image never finishes; retain the exact document owner while
  // polling, then reuse the same URL/DNS/redirect checks and bridge setup.
  Future<void> _waitForUsableDocument(
    _EngineSession state,
    InAppWebViewController controller,
    WebUri? url,
  ) async {
    final navigation = state._navigation;
    if (navigation == null || url == null || url.toString() == 'about:blank') {
      return;
    }
    final document = state.documentGeneration;
    final hop = state.allowedHop;
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    bool ownsDocument() =>
        state.ownsNavigation(navigation) &&
        state.documentGeneration == document &&
        state.allowedHop == hop &&
        !state.awaitingPageStart;
    while (ownsDocument() && DateTime.now().isBefore(deadline)) {
      final previousOrigin = state.committedTimeOrigin;
      final ready = await _documentReadiness(controller);
      if (!ownsDocument()) return;
      bool committed(Map<String, dynamic>? sample) =>
          sample != null &&
          (sample['readyState'] == 'interactive' ||
              sample['readyState'] == 'complete') &&
          (!state.hasCommittedDocument || previousOrigin != null) &&
          sample['timeOrigin'] is num &&
          sample['timeOrigin'] != previousOrigin &&
          (state._pageAddress(Uri.tryParse(sample['url'] as String? ?? '')) ==
                  state._pageAddress(state.documentUrl) ||
              state.checkedHistoryUrl != null &&
                  state._pageAddress(
                        Uri.tryParse(sample['url'] as String? ?? ''),
                      ) ==
                      state._pageAddress(state.checkedHistoryUrl));
      // onLoadStart can precede commit (notably WebView2's request-stage
      // interception). Read URL and readiness atomically from the document,
      // and exclude the last committed identity even for same-URL reloads.
      if (committed(ready)) {
        await Future<void>.delayed(const Duration(milliseconds: 400));
        if (!ownsDocument()) return;
        final settled = await _documentReadiness(controller);
        if (!ownsDocument()) return;
        if (committed(settled) &&
            settled!['timeOrigin'] == ready!['timeOrigin']) {
          await _onLoadStop(
            state,
            controller,
            WebUri(settled['url'] as String),
          );
          return;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  Future<void> _onLoadStop(
    _EngineSession engineSession,
    InAppWebViewController controller,
    WebUri? url,
  ) async {
    if (engineSession.retired) return;
    engineSession.navigationGeneration++;
    // The headless WebView's initial about:blank load must not complete
    // a pending navigation to a real URL.
    if (url != null && url.toString() == 'about:blank') {
      if (!engineSession.bootstrapReady.isCompleted) {
        engineSession.bootstrapReady.complete();
      }
      return;
    }
    final navigation = engineSession._navigation;
    if (navigation == null || engineSession.awaitingPageStart) return;
    final hop = engineSession.allowedHop;
    final document = engineSession.documentGeneration;
    final visible = await _currentUrl(engineSession);
    // History API changes can alter getUrl before the document's load-stop.
    // A stop for another document matches neither its start nor its live URL.
    if (url != null &&
        url.uriValue != visible &&
        url.uriValue != engineSession.documentUrl) {
      return;
    }
    final blocked = url == null
        ? 'missing_url'
        : await navigationBlockError(url.uriValue, isMainFrame: true);
    if (!engineSession.ownsNavigation(navigation) ||
        engineSession.awaitingPageStart ||
        hop != engineSession.allowedHop ||
        document != engineSession.documentGeneration) {
      return;
    }
    if (blocked != null) {
      engineSession.completeNavigation(
        _NavigationOutcome.blocked(blocked, target: url?.uriValue),
      );
      await _quarantinePage(
        engineSession,
        error: blocked,
        target: url?.uriValue,
      );
      return;
    }
    final committed = await _documentReadiness(controller);
    if (!engineSession.ownsNavigation(navigation) ||
        document != engineSession.documentGeneration ||
        hop != engineSession.allowedHop ||
        engineSession.awaitingPageStart) {
      return;
    }
    final origin = committed?['timeOrigin'];
    engineSession.hasCommittedDocument = true;
    engineSession.committedTimeOrigin = origin is num ? origin : null;
    try {
      await controller.evaluateJavascript(
        source: engineSession.bridge.initializerSource,
        contentWorld: engineSession.bridge.contentWorld,
      );
    } on Object {
      // Bridge initialization is retried lazily by _script.
    }
    if (!engineSession.ownsNavigation(navigation) ||
        engineSession.awaitingPageStart ||
        hop != engineSession.allowedHop ||
        document != engineSession.documentGeneration) {
      return;
    }
    try {
      if (!(engineSession.androidBridge?.actionsAvailable ?? false)) {
        await controller.evaluateJavascript(
          source: engineSession.agent.initializerSource,
          contentWorld: engineSession.agent.contentWorld,
        );
      }
      // log-hygiene: ignore _agentScript retries and reports bridge failure on the next command.
    } on Object {
      // Agent initialization is retried lazily by _agentScript.
    }
    final finalUrl = await _completeLoadedNavigation(
      engineSession,
      navigation,
      document: document,
    );
    if (finalUrl != null) {
      _publishNativeNavigation(engineSession, controller, url: finalUrl);
    }
  }

  Future<Uri?> _completeLoadedNavigation(
    _EngineSession state,
    Completer<_NavigationOutcome> navigation, {
    required int document,
  }) async {
    final hop = state.allowedHop;
    final result = await boundedOr<Uri?>(
      _checkLoadedNavigation(state, navigation, document: document),
      fallback: null,
      within: const Duration(seconds: 15),
      onFailure: LogEvents.agentBrowserLiveControlFailed,
      fields: {'phase': LogValue.token('navigation_completion')},
    );
    if (state.ownsNavigation(navigation) &&
        state.allowedHop == hop &&
        state.documentGeneration == document &&
        !state.awaitingPageStart) {
      state.completeNavigation(
        const _NavigationOutcome.failed(
          'timeout',
          status: BrowserNavigationStatus.timedOut,
        ),
      );
    }
    return result;
  }

  Future<Uri?> _checkLoadedNavigation(
    _EngineSession state,
    Completer<_NavigationOutcome> navigation, {
    required int document,
  }) async {
    final hop = state.allowedHop;
    bool ownsDocument() =>
        state.ownsNavigation(navigation) &&
        !state.awaitingPageStart &&
        state.allowedHop == hop &&
        state.documentGeneration == document;
    for (var attempt = 0; attempt < 8 && ownsDocument(); attempt++) {
      // A native load-stop may overtake an in-flight redirect policy check.
      // Never report success until every hop in this load has been checked.
      if (state.navigationChecks.isNotEmpty) {
        await Future.wait(state.navigationChecks.toList());
        if (!ownsDocument()) return null;
      }
      final target = await _currentUrl(state);
      if (!ownsDocument()) return null;
      final error = target == null
          ? 'missing_url'
          : await navigationBlockError(target, isMainFrame: true);
      if (!ownsDocument()) return null;
      if (error != null) {
        state.completeNavigation(
          _NavigationOutcome.blocked(error, target: target),
        );
        await _quarantinePage(state, error: error, target: target);
        return null;
      }
      final latest = await _currentUrl(state);
      if (!ownsDocument()) return null;
      // Same-document JS/history changes need no second load-stop. Check the
      // new target here; a new main document waits for its own load-stop.
      if (latest != target || state.navigationChecks.isNotEmpty) continue;
      state.documentUrl = target;
      state.completeNavigation(
        _NavigationOutcome.completed(
          finalUrl: target,
          sequence: state.navigationSequence,
          document: document,
        ),
      );
      return target;
    }
    if (ownsDocument()) {
      state.completeNavigation(
        const _NavigationOutcome.failed(
          'timeout',
          status: BrowserNavigationStatus.timedOut,
        ),
      );
    }
    return null;
  }

  Future<BrowserNavigationResult> _navigationResult(
    _EngineSession engineSession,
    _NavigationOutcome outcome, {
    Uri? fallbackUrl,
  }) async {
    if (!outcome.isSuccess) {
      await engineSession.quarantine;
      return BrowserNavigationResult.failed(
        sessionId: engineSession.group?.id ?? engineSession.sessionId,
        status: outcome.status,
        errorType: outcome.errorType,
        url: outcome.blockedTarget ?? fallbackUrl,
      );
    }
    final controller = engineSession.controller;
    bool replaced() =>
        engineSession.retired ||
        outcome.sequence != null &&
            (outcome.sequence != engineSession.navigationSequence ||
                outcome.document != engineSession.documentGeneration);
    var canGoBack = false;
    var canGoForward = false;
    try {
      canGoBack = await controller.canGoBack();
      canGoForward = await controller.canGoForward();
    } on Object {
      // History state is advisory only.
    }
    Uri? currentUrl;
    var stable = false;
    // Page scripts may normalize their URL after load. Recheck those changes
    // without giving a different document or agent operation this result.
    for (var attempt = 0; attempt < 8 && !replaced(); attempt++) {
      currentUrl = await _currentUrl(engineSession) ?? fallbackUrl;
      final error = currentUrl == null
          ? 'missing_url'
          : await navigationBlockError(currentUrl, isMainFrame: true);
      if (replaced()) break;
      if (error != null) {
        await _quarantinePage(engineSession, error: error, target: currentUrl);
        return BrowserNavigationResult.failed(
          sessionId: engineSession.group?.id ?? engineSession.sessionId,
          status: BrowserNavigationStatus.blocked,
          errorType: error,
          url: currentUrl,
        );
      }
      if (currentUrl == await _currentUrl(engineSession) && !replaced()) {
        stable = true;
        break;
      }
    }
    if (!stable) {
      final blocked =
          engineSession.retired &&
              engineSession.lastNavigationOutcome?.status ==
                  BrowserNavigationStatus.blocked
          ? engineSession.lastNavigationOutcome
          : null;
      await engineSession.quarantine;
      return BrowserNavigationResult.failed(
        sessionId: engineSession.group?.id ?? engineSession.sessionId,
        status: replaced()
            ? BrowserNavigationStatus.blocked
            : BrowserNavigationStatus.timedOut,
        errorType:
            blocked?.errorType ??
            (replaced() ? 'browser_engine_unavailable' : 'timeout'),
        url: blocked?.blockedTarget ?? currentUrl,
      );
    }
    final session = BrowserSession(
      id: engineSession.group?.id ?? engineSession.sessionId,
      runId: engineSession.runId,
      status: BrowserSessionStatus.active,
      createdAt: engineSession.createdAt,
      updatedAt: _now().toUtc(),
      currentUrl: currentUrl,
      canGoBack: canGoBack,
      canGoForward: canGoForward,
      screenshotSupported: true,
    );
    return BrowserNavigationResult.completed(session: session);
  }

  Future<void> _quarantinePage(
    _EngineSession state, {
    required String error,
    Uri? target,
  }) {
    final joining = state.quarantine;
    if (joining != null) return joining;
    // A final URL can fail DNS after commit. Retire this exact view so later
    // reads cannot expose the disallowed document.
    state.lastNavigationOutcome = _NavigationOutcome.blocked(
      error,
      target: target,
    );
    state.retire();
    return state.quarantine = (() async {
      await boundedOr<void>(
        Future<void>.sync(state.controller.stopLoading),
        fallback: null,
        within: const Duration(seconds: 2),
        onFailure: LogEvents.agentBrowserLiveControlFailed,
        fields: {'phase': LogValue.token('blocked_navigation')},
      );
      await _closeQuarantinedSession(state);
    })();
  }
}
