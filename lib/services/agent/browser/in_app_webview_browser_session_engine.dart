import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:image/image.dart' as image;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../../core/async/bounded.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/utils/log_ref.dart';
import '../../../features/agent/domain/agent_browser_session.dart';
import '../../../features/agent/domain/agent_browser_snapshot.dart';
import '../../api/api_logging_interceptor.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import 'agent_browser_session_service.dart';
import 'browser_session_admission.dart';
import 'browser_tab_controller.dart';
import 'webview_popup_adapter.dart';
import '../../../features/agent/domain/agent_browser_tab.dart';
import 'browser_startup_diagnostics.dart';
export 'browser_session_admission.dart';
import 'apple_browser_boundary.dart';
import 'browser_host_resolution.dart';
import 'android_browser_action_channel.dart';
import 'browser_page_data.dart';
import 'browser_page_script.dart';
import 'browser_page_agent_script.dart';
import 'browser_cdp_observations.dart';
import 'webview2_browser_actions.dart';
import 'webview2_page_agent.dart';
import 'browser_upload_transport.dart';
import 'browser_page_extras.dart';
import 'browser_field_sensitivity.dart';

part 'in_app_webview_profile_live_plumbing.dart';
part 'in_app_webview_engine_session.dart';
part 'in_app_webview_navigation.dart';
part 'in_app_webview_page_observations.dart';
part 'in_app_webview_agent_dispatch.dart';

/// Caches the DNS decision for each network host within one WebView session.
///
/// Literal addresses remain a synchronous classification inside
/// [BrowserUrlPolicy]. Hostnames use the same resolver-backed policy as
/// navigations, with one lookup per host so resource-heavy pages do not block
/// the platform callback on repeated DNS work.
class BrowserSubresourcePolicy {
  BrowserSubresourcePolicy({this.hostLookup});

  final BrowserHostLookup? hostLookup;
  final _blockedHosts = <String, Future<bool>>{};

  Future<bool> shouldBlock(Uri url) async {
    if (url.scheme != 'http' && url.scheme != 'https') return false;
    final validation = BrowserUrlPolicy.validate(url.toString());
    if (!validation.allowed) return true;
    final host = validation.navigationUri!.host.toLowerCase();
    return _blockedHosts.putIfAbsent(
      host,
      () => browserHostResolvesToBlockedAddress(host, lookup: hostLookup),
    );
  }
}

/// Capabilities proved by the locked native WebView interface.
/// Page scripts and content-world labels cannot grant action authority.
class BrowserPlatformCapabilities {
  const BrowserPlatformCapabilities(this.platform);

  final TargetPlatform platform;

  bool get canOpen =>
      platform == TargetPlatform.android ||
      platform == TargetPlatform.windows ||
      platform == TargetPlatform.iOS ||
      platform == TargetPlatform.macOS;

  static TargetPlatform get current => switch (Platform.operatingSystem) {
    'android' => TargetPlatform.android,
    'ios' => TargetPlatform.iOS,
    'macos' => TargetPlatform.macOS,
    'windows' => TargetPlatform.windows,
    'linux' => TargetPlatform.linux,
    _ => TargetPlatform.fuchsia,
  };
}

bool _isApple(TargetPlatform platform) =>
    platform == TargetPlatform.iOS || platform == TargetPlatform.macOS;

/// Native settings shared by the headless WebView and its live widget.
@visibleForTesting
InAppWebViewSettings browserWebViewSettings(
  TargetPlatform platform, {
  required bool persistent,
}) => InAppWebViewSettings(
  javaScriptEnabled: true,
  incognito:
      (platform == TargetPlatform.windows || _isApple(platform)) && !persistent,
  cacheEnabled: persistent,
  useShouldOverrideUrlLoading: true,
  useOnDownloadStart: true,
  useShouldInterceptRequest:
      platform == TargetPlatform.android || platform == TargetPlatform.windows,
  contentBlockers: _isApple(platform)
      ? AppleBrowserBoundary.contentBlockers
      : const [],
  javaScriptCanOpenWindowsAutomatically: true,
  supportMultipleWindows: true,
  allowFileAccess: false,
  allowFileAccessFromFileURLs: false,
  allowUniversalAccessFromFileURLs: false,
  mediaPlaybackRequiresUserGesture: true,
  geolocationEnabled: false,
);

/// Returns the native browser size used for the selected platform.
@visibleForTesting
Size browserViewport(TargetPlatform platform) => platform == TargetPlatform.iOS
    ? const Size(390, 844)
    : platform == TargetPlatform.android
    ? const Size(412, 915)
    : const Size(1280, 900);

/// Adds an inert first load while WebKit installs its content rules.
@visibleForTesting
InAppWebViewInitialData? browserBootstrapData(TargetPlatform platform) =>
    _isApple(platform) ? InAppWebViewInitialData(data: '') : null;

/// Production [BrowserSessionEngine] backed by an app-owned headless
/// `flutter_inappwebview` session per the accepted browser-v1 decision.
///
/// Boundaries:
/// - On Apple, WebKit content rules block private literal resource URLs and
///   navigation checks both main and child frames against DNS. WebKit does not
///   expose subresource interception: a public hostname that later rebinds to
///   a private address can still reach it. iOS Local Network privacy adds an
///   OS prompt for LAN access, but does not remove that residual risk.
///   An inert first load waits for the plugin's rule-list compilation; native
///   installation and private-network behavior require device qualification.
/// - Android owns an exclusive cookie lease; Windows uses a private profile.
/// - Explicit opens and automatic navigation recheck URL and DNS policy.
/// - Android actions use a feature-gated native execution world on this exact
///   WebView. Old providers keep reads but refuse actions. DOM observations
///   and page event handlers remain untrusted; this does not isolate egress.
class InAppWebViewBrowserSessionEngine
    with
        _WebViewProfileLivePlumbing,
        _WebViewPageObservations,
        _WebViewAgentDispatch,
        _WebViewNavigation,
        _WebViewTabs
    implements
        BrowserSessionEngine,
        BrowserTabsSessionEngine,
        BrowserActiveTabLiveEngine,
        BrowserAxSessionEngine,
        BrowserContinuationSnapshotEngine,
        BrowserCoordinateTargetEngine,
        BrowserInputTransportEngine,
        BrowserActionAvailabilityEngine,
        BrowserActionUnavailableReasonEngine,
        BrowserExtrasSessionEngine,
        BrowserLiveSessionEngine,
        BrowserProfileSessionEngine,
        BrowserDownloadSessionEngine,
        BrowserLiveNavigationEngine {
  InAppWebViewBrowserSessionEngine({
    this.reclaimTimeout = const Duration(seconds: 2),
    BrowserHostLookup? hostLookup,
    DateTime Function()? now,
    Future<bool> Function()? persistentSignIn,
  }) : _hostLookup = hostLookup,
       _now = now ?? DateTime.now,
       _persistentSignIn = persistentSignIn ?? (() async => true),
       _cookiesForHost = null,
       _forgetSite = null,
       _platform = BrowserPlatformCapabilities.current,
       _clearCookies = null,
       _clearAppleWebsiteData = null,
       _fetchAppleWebsiteData = null,
       _removeAppleWebsiteData = null,
       _deleteAppleSiteCookies = null,
       _downloadCookiesForUrl = null,
       _downloadClientFactory = null,
       _downloadDirectoryForTesting = null,
       _androidChannelFactory = AndroidBrowserActionChannel.new,
       _headlessViewFactory = null,
       _popupCancellationFactory = null,
       _sessionAdmission = Platform.isAndroid
           ? _androidSessionAdmission
           : BrowserSessionAdmission(serializeSessions: false);

  @visibleForTesting
  InAppWebViewBrowserSessionEngine.testing({
    required TargetPlatform platform,
    DateTime Function()? now,
    this.reclaimTimeout = const Duration(seconds: 2),
    BrowserHostLookup? hostLookup,
    Future<void> Function()? clearCookies,
    HeadlessInAppWebView Function()? headlessViewFactory,
    HeadlessInAppWebView Function(
      int,
      Future<NavigationActionPolicy> Function(
        InAppWebViewController,
        NavigationAction,
      ),
    )?
    popupCancellationFactory,
    AndroidBrowserActionChannel Function(String)? androidChannelFactory,
    Future<bool> Function()? persistentSignIn,
    Future<List<Cookie>> Function(String host)? cookiesForHost,
    Future<void> Function(String domain)? forgetSite,
    Future<void> Function()? clearAppleWebsiteData,
    Future<List<WebsiteDataRecord>> Function()? fetchAppleWebsiteData,
    Future<void> Function(List<WebsiteDataRecord>)? removeAppleWebsiteData,
    Future<void> Function(String domain)? deleteAppleSiteCookies,
    Future<List<Cookie>> Function(Uri url)? downloadCookiesForUrl,
    Dio Function()? downloadClientFactory,
    Future<Directory> Function(String sessionId)? downloadDirectoryForTesting,
  }) : _platform = platform,
       _hostLookup = hostLookup,
       _now = now ?? DateTime.now,
       _persistentSignIn = persistentSignIn ?? (() async => true),
       _cookiesForHost = cookiesForHost,
       _forgetSite = forgetSite,
       _clearCookies = clearCookies,
       _clearAppleWebsiteData = clearAppleWebsiteData,
       _fetchAppleWebsiteData = fetchAppleWebsiteData,
       _removeAppleWebsiteData = removeAppleWebsiteData,
       _deleteAppleSiteCookies = deleteAppleSiteCookies,
       _downloadCookiesForUrl = downloadCookiesForUrl,
       _downloadClientFactory = downloadClientFactory,
       _downloadDirectoryForTesting = downloadDirectoryForTesting,
       _androidChannelFactory =
           androidChannelFactory ?? AndroidBrowserActionChannel.new,
       _headlessViewFactory = headlessViewFactory,
       _popupCancellationFactory = popupCancellationFactory,
       _sessionAdmission = platform == TargetPlatform.android
           ? _androidSessionAdmission
           : BrowserSessionAdmission(serializeSessions: false);

  /// Bounds waiting for a retired view while retaining its real native lease.
  final Duration reclaimTimeout;

  @override
  final TargetPlatform _platform;
  @override
  final Future<bool> Function() _persistentSignIn;
  @override
  final Future<List<Cookie>> Function(String host)? _cookiesForHost;
  @override
  final Future<void> Function(String domain)? _forgetSite;
  @override
  final Future<void> Function()? _clearCookies;
  @override
  final Future<void> Function()? _clearAppleWebsiteData;
  @override
  final Future<List<WebsiteDataRecord>> Function()? _fetchAppleWebsiteData;
  @override
  final Future<void> Function(List<WebsiteDataRecord>)? _removeAppleWebsiteData;
  @override
  final Future<void> Function(String domain)? _deleteAppleSiteCookies;
  @override
  final Future<List<Cookie>> Function(Uri url)? _downloadCookiesForUrl;
  @override
  final Dio Function()? _downloadClientFactory;
  @override
  final Future<Directory> Function(String sessionId)?
  _downloadDirectoryForTesting;
  final HeadlessInAppWebView Function()? _headlessViewFactory;
  @override
  final HeadlessInAppWebView Function(
    int,
    Future<NavigationActionPolicy> Function(
      InAppWebViewController,
      NavigationAction,
    ),
  )?
  _popupCancellationFactory;
  @override
  final _groups = <String, _WebViewTabGroup>{};

  @override
  final AndroidBrowserActionChannel Function(String) _androidChannelFactory;
  @override
  final BrowserHostLookup? _hostLookup;
  @override
  final DateTime Function() _now;
  @override
  final BrowserSessionAdmission _sessionAdmission;
  @override
  final _liveNavigations = StreamController<BrowserLiveNavigation>.broadcast();
  @override
  Stream<BrowserLiveNavigation> get liveNavigations => _liveNavigations.stream;
  @override
  final _sessions = <String, _EngineSession>{};
  @override
  final _starts = <String, _PendingBrowserStart>{};
  @override
  final _closingSessions = <String, Future<void>>{};
  final _cleanupDebts = <String, _EngineSession?>{};
  final _cleanupPersistence = <String, bool>{};
  bool _disposed = false;
  @override
  bool _profileResetting = false;
  @override
  Future<WebViewEnvironment>? _windowsEnvironment;

  static const _navigationSettleGrace = Duration(milliseconds: 900);
  static const _navigationSettlePoll = Duration(milliseconds: 100);
  static final _isolatedPageWorld = ContentWorld.world(name: 'unboundAgent');
  static final _androidSessionAdmission = BrowserSessionAdmission(
    serializeSessions: true,
  );

  @visibleForTesting
  void nativeLiveNavigationObserved(
    String sessionId, {
    Uri? url,
    String? title,
  }) {
    final state = _requireSession(sessionId);
    _publishNativeNavigation(state, state.controller, url: url, title: title);
  }

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    if (!BrowserPlatformCapabilities(_platform).canOpen) {
      return _unavailable(sessionId);
    }
    if (_sessionAdmission.hasRetiredCleanup &&
        !_disposed &&
        !_profileResetting &&
        !_sessions.containsKey(sessionId) &&
        !_starts.containsKey(sessionId) &&
        !_closingSessions.containsKey(sessionId)) {
      final recovered = await boundedOr<bool>(
        _sessionAdmission.recoverRetiredCleanup().then((_) => true),
        fallback: false,
        within: reclaimTimeout,
        onFailure: LogEvents.agentBrowserSessionCleanupTimedOut,
        fields: {'stage': LogValue.token('native_reclaim')},
      );
      if (!recovered) {
        return BrowserNavigationResult.failed(
          sessionId: sessionId,
          status: BrowserNavigationStatus.blocked,
          errorType: 'browser_session_busy',
        );
      }
    }
    if (_disposed ||
        _profileResetting ||
        _closingSessions.containsKey(sessionId) ||
        _cleanupDebts.isNotEmpty) {
      return _unavailable(sessionId);
    }
    final existing =
        _groups[sessionId]?.tabs.activePage ?? _sessions[sessionId];
    existing?.requireNoPendingDialog();
    final generation = existing?.navigationGeneration;
    final sourceError = existing == null
        ? null
        : await _navigationSourceError(existing, generation!);
    final blockedError = existing == null
        ? null
        : sourceError ?? await navigationBlockError(url, isMainFrame: true);
    if (blockedError != null) {
      return BrowserNavigationResult.failed(
        sessionId: sessionId,
        status: BrowserNavigationStatus.blocked,
        errorType: blockedError,
      );
    }
    final createdNow = !_sessions.containsKey(sessionId);
    final _EngineSession engineSession;
    try {
      engineSession = await _obtainSession(sessionId, runId, initialUrl: url);
    } on BrowserSessionException catch (error) {
      return BrowserNavigationResult.failed(
        sessionId: sessionId,
        status: error.status,
        errorType: error.errorType,
      );
    } on Object catch (error) {
      return BrowserNavigationResult.failed(
        sessionId: sessionId,
        status: error is TimeoutException
            ? BrowserNavigationStatus.timedOut
            : BrowserNavigationStatus.failed,
        errorType: error is TimeoutException
            ? 'timeout'
            : 'browser_engine_unavailable',
      );
    }
    final agentOpen = ++engineSession.agentOpenSequence;
    final outcome = await _navigate(engineSession, (navigation) async {
      if (existing != null) {
        await _requireNavigationSource(engineSession, generation!);
        _requireNavigationGeneration(engineSession, generation);
      }
      engineSession.requireNavigation(navigation);
      engineSession.waitForPageStart(url);
      await engineSession.controller.loadUrl(
        urlRequest: URLRequest(url: WebUri.uri(url)),
      );
    }, initialLoad: createdNow);
    final result = await _navigationResult(
      engineSession,
      outcome,
      fallbackUrl: url,
    );
    if (result.isSuccess) engineSession.hasSuccessfulOpen = true;
    if (!result.isSuccess &&
        !engineSession.hasSuccessfulOpen &&
        identical(_sessions[sessionId], engineSession) &&
        engineSession.agentOpenSequence == agentOpen) {
      // Until an open succeeds, the service has no cleanup owner. The newest
      // agent operation must close even when it replaced another failed open;
      // page history and earlier failed operations cannot retain the lease.
      await closeSession(sessionId);
    }
    return result;
  }

  @override
  Future<BrowserNavigationResult> goBack(BrowserSession session) {
    return _historyNavigation(
      session,
      canNavigate: (controller) => controller.canGoBack(),
      navigate: (controller) => controller.goBack(),
      blockedErrorType: 'history_unavailable',
    );
  }

  @override
  Future<BrowserNavigationResult> goForward(BrowserSession session) {
    return _historyNavigation(
      session,
      canNavigate: (controller) => controller.canGoForward(),
      navigate: (controller) => controller.goForward(),
      blockedErrorType: 'history_unavailable',
    );
  }

  @override
  Future<BrowserNavigationResult> reload(BrowserSession session) async {
    final state = _activeSession(session.id);
    final generation = state.navigationGeneration;
    final outcome = await _navigate(state, (navigation) async {
      await _requireNavigationSource(state, generation);
      final currentUrl = await _currentUrl(state);
      _requireNavigationGeneration(state, generation);
      state.requireNavigation(navigation);
      state.waitForPageStart(currentUrl);
      await state.controller.reload();
    });
    return _navigationResult(state, outcome, fallbackUrl: session.currentUrl);
  }

  @override
  bool _windowsObservationPlatform() => _platform == TargetPlatform.windows;

  @override
  String inputTransport(String sessionId) => _platform == TargetPlatform.windows
      ? 'needs_windows_qualification'
      : 'js';

  @override
  Future<Map<String, Object?>> coordinateTarget(
    BrowserSession session, {
    required String doc,
    required double x,
    required double y,
  }) async {
    final raw = await _agentScript(
      _activeSession(session.id),
      'coordinateRef',
      {'doc': doc, 'x': x, 'y': y},
    );
    if (raw is! Map) return {'code': 'NEEDS_USER'};
    return Map<String, Object?>.from(raw);
  }

  @override
  Future<BrowserAxSnapshot> continuationSnapshot(
    BrowserSession session, {
    required Map<String, Object?> continuation,
    String? scopeRef,
    bool interactiveOnly = false,
    int maxChars = 12000,
  }) => snapshot(
    session,
    continuation: continuation,
    scopeRef: scopeRef,
    interactiveOnly: interactiveOnly,
    maxChars: maxChars,
  );

  @override
  Future<BrowserActionOutcome> act(
    BrowserSession session,
    BrowserActionRequest request,
  ) async {
    final state = _activeSession(session.id);
    final group = state.group;
    group?.popupLimit.clear();
    final outcome = await _actOnTab(state, session, request);
    final receipts = Map<String, Object?>.of(group?.popupLimit ?? const {});
    group?.popupLimit.clear();
    return BrowserTabActionOutcome(outcome, receipts);
  }

  Future<BrowserActionOutcome> _actOnTab(
    _EngineSession state,
    BrowserSession session,
    BrowserActionRequest request,
  ) async {
    state.requireNoPendingDialog();
    final group = state.group;
    if (group != null && request.ref != null) {
      final ticket = state.references[request.ref];
      if (ticket == null) {
        throw const BrowserSessionException(
          status: BrowserNavigationStatus.blocked,
          errorType: 'tab_stale_reference',
        );
      }
      group.tabs.requireReference(
        state.tabId!,
        ticket,
        pageId: request.doc,
        frameId: 'main',
      );
      final approval = request.approvedSubmit;
      if (approval != null) {
        final permit = group.tabs.mintPermit(
          ticket,
          operation: request.action,
          digest: approval['digest']!,
        );
        group.tabs.consumePermit(
          state.tabId!,
          permit,
          operation: request.action,
          digest: approval['digest']!,
        );
      }
    }
    _requirePageActions(state);
    final beforeGeneration = state.navigationGeneration;
    final beforeNavigation = state.navigationSequence;
    var actionRan = false;
    state.actionStartSequence = beforeNavigation;
    try {
      final raw = await Future.any<Object?>([
        _agentScript(state, 'act', request.toJson(), retryOnMissing: false),
        state.dialogOpened.future.then<Object?>(
          (_) => {
            'ok': false,
            'code': 'NEEDS_USER',
            'detail': 'dialog_pending',
            'beforeRev': 0,
            'afterRev': 0,
            'url': session.currentUrl?.toString() ?? 'http://invalid.invalid/',
            'navigated': false,
            'changedRefs': <String>[],
          },
        ),
      ]);
      final outcome = BrowserActionOutcome.parse(raw);
      actionRan = outcome.ok;
      if (!outcome.ok || state.navigationGeneration == beforeGeneration) {
        return outcome;
      }
      if (state.navigationSequence != beforeNavigation + 1) {
        return _unknownActionOutcome(
          session,
          detail: 'browser_engine_unavailable',
        );
      }
      final pendingNavigation = state._navigation;
      final completed = pendingNavigation == null
          ? state.lastNavigationOutcome
          : await pendingNavigation.future.timeout(
              const Duration(seconds: 15),
              onTimeout: () => const _NavigationOutcome.failed(
                'browser_action_timeout',
                status: BrowserNavigationStatus.timedOut,
              ),
            );
      if (completed?.status == BrowserNavigationStatus.blocked) {
        return _unknownActionOutcome(session, detail: completed!.errorType);
      }
      if (completed == null ||
          !completed.isSuccess ||
          state.navigationSequence != beforeNavigation + 1) {
        return _unknownActionOutcome(
          session,
          detail: completed?.errorType ?? 'browser_engine_unavailable',
        );
      }
      if (await _agentScript(state, 'waitStable', const {}) != true) {
        return _unknownActionOutcome(session);
      }
      if (state.navigationSequence != beforeNavigation + 1) {
        return _unknownActionOutcome(
          session,
          detail: 'browser_engine_unavailable',
        );
      }
      final finalGeneration = state.navigationGeneration;
      final sourceError = await _navigationSourceError(state, finalGeneration);
      if (sourceError != null) {
        return _unknownActionOutcome(session, detail: sourceError);
      }
      final finalUrl = await _currentUrl(state);
      if (state.retired ||
          state.navigationGeneration != finalGeneration ||
          state.navigationSequence != beforeNavigation + 1) {
        return _unknownActionOutcome(
          session,
          detail: 'browser_engine_unavailable',
        );
      }
      return BrowserActionOutcome(
        code: BrowserActionCode.ok,
        beforeRev: outcome.beforeRev,
        afterRev: outcome.afterRev,
        url: finalUrl ?? outcome.url,
        navigated: true,
        changedRefs: outcome.changedRefs,
        input: outcome.input,
        movement: outcome.movement,
      );
    } on BrowserSessionException catch (error) {
      if (error.status == BrowserNavigationStatus.blocked && !actionRan) {
        rethrow;
      }
      // The renderer answered; only its reply was unusable. Keep the session.
      if (actionRan ||
          error.errorType == 'browser_native_reply_invalid' ||
          _platform == TargetPlatform.windows &&
              error.errorType == 'browser_native_action_unknown') {
        return _unknownActionOutcome(session, detail: error.errorType);
      }
      if (_platform == TargetPlatform.android) await closeSession(session.id);
      return _unknownActionOutcome(session);
      // log-hygiene: ignore _unknownActionOutcome is returned as TIMEOUT to the model.
    } on PlatformException catch (error) {
      if (_platform == TargetPlatform.android &&
          !const {
            'browser_native_document_changed',
            'browser_native_action_unknown',
            'browser_native_queue_full',
          }.contains(error.code)) {
        await closeSession(session.id);
      }
      return _unknownActionOutcome(session);
      // log-hygiene: ignore The action outcome is returned as unknown to the model.
    } on TimeoutException {
      return _unknownActionOutcome(session);
      // log-hygiene: ignore The action outcome is returned as unknown to the model.
    } on Object {
      if (_platform == TargetPlatform.android) await closeSession(session.id);
      return _unknownActionOutcome(session);
    } finally {
      state.actionStartSequence = null;
    }
  }

  BrowserActionOutcome _unknownActionOutcome(
    BrowserSession session, {
    String? detail,
  }) => BrowserActionOutcome(
    code: BrowserActionCode.timeout,
    beforeRev: 0,
    afterRev: 0,
    url: session.currentUrl ?? Uri.parse('http://invalid.invalid/'),
    navigated: false,
    changedRefs: const [],
    detail: detail,
  );

  @override
  Future<Map<String, Object?>> pendingDialog(BrowserSession session) async =>
      _activeSession(session.id).dialogState;

  @override
  Future<bool> answerDialog(
    BrowserSession session, {
    required bool accept,
    String? promptText,
  }) async => _activeSession(session.id).answerDialog(accept, promptText);

  @override
  Future<BrowserNavigationResult> click(
    BrowserSession session, {
    required String elementId,
  }) async => _unavailable(session.id);

  @override
  Future<BrowserNavigationResult> followLink(
    BrowserSession session, {
    required String elementId,
  }) async => _unavailable(session.id);

  @override
  Future<BrowserNavigationResult> applyFillDraft(
    BrowserSession session,
    BrowserActionDraft draft,
  ) async => _unavailable(session.id);

  @override
  Future<BrowserNavigationResult> executeSubmitDraft(
    BrowserSession session,
    BrowserActionDraft draft,
  ) async => BrowserNavigationResult.failed(
    sessionId: session.id,
    status: BrowserNavigationStatus.blocked,
    errorType: 'browser_submit_payload_unverifiable',
  );

  BrowserNavigationResult _unavailable(String sessionId) =>
      BrowserNavigationResult.failed(
        sessionId: sessionId,
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_engine_unavailable',
      );

  @override
  Future<void> _closeQuarantinedSession(_EngineSession state) async {
    if (identical(_sessions[state.sessionId], state)) {
      await closeSession(state.sessionId);
    } else {
      // History and final-result checks may quarantine the same view. Join
      // its registered close before reporting that the browser is available.
      await _closingSessions[state.sessionId];
    }
  }

  @override
  Future<void> closeSession(String sessionId) {
    final group = _groups[sessionId];
    if (group != null) return _closeGroup(group);
    final joining = _closingSessions[sessionId];
    if (joining != null) return joining;
    final start = _starts[sessionId];
    final state = _sessions.remove(sessionId);
    start?.cancel();
    state?.retire();
    // Register exact close authority before any native wait. A reconstructed
    // service may join this retired owner, but can never steal a live view.
    _sessionAdmission.retainRetiredCleanup(
      sessionId,
      () => closeSession(sessionId),
    );
    late Future<void> owned;
    owned =
        (() async {
          if (start != null) await start.settled.future;
          final debt = _cleanupDebts.containsKey(sessionId);
          if (state != null || debt) {
            await _disposeSessionResources(
              sessionId,
              state ?? _cleanupDebts[sessionId],
            );
          }
        })().whenComplete(() {
          _closingSessions.remove(sessionId);
        });
    _closingSessions[sessionId] = owned;
    return owned;
  }

  @override
  Future<void> _disposeSessionResources(
    String sessionId,
    _EngineSession? engineSession, {
    bool releaseGroup = true,
  }) async {
    try {
      if (!_cleanupPersistence.containsKey(sessionId)) {
        // Capture while the owner is still reachable. If policy loading itself
        // fails, the retained callback uses conservative cookie cleanup rather
        // than consulting a retired provider/preferences facade again.
        _cleanupPersistence[sessionId] = false;
        _cleanupPersistence[sessionId] = await _persistentSignIn();
      }
      await engineSession?.dispose();
      if (engineSession?.createdDownloadDirectory ?? false) {
        final downloads = await _downloadDirectory(sessionId);
        if (await downloads.exists()) await downloads.delete(recursive: true);
        engineSession!.downloads.clear();
        engineSession.stagedDownloadPaths.clear();
        engineSession.reservedDownloadFiles = 0;
      }
      if (releaseGroup &&
          _platform == TargetPlatform.android &&
          !_cleanupPersistence[sessionId]!) {
        await (_clearCookies?.call() ??
            CookieManager.instance().deleteAllCookies());
      } else if (releaseGroup && _platform == TargetPlatform.windows) {
        await _maybeWipeWindowsProfile(sessionId);
      }
      _cleanupDebts.remove(sessionId);
      if (releaseGroup || engineSession?.group?.id != sessionId) {
        _cleanupPersistence.remove(sessionId);
      }
      if (releaseGroup) _sessionAdmission.release(sessionId);
    } on Object catch (error) {
      _cleanupDebts[sessionId] = engineSession;
      if (releaseGroup) {
        _sessionAdmission.retainRetiredCleanup(
          sessionId,
          () => closeSession(sessionId),
        );
      }
      AppLogger.instance.event(
        LogEvents.agentBrowserSessionCleanupDegraded,
        fields: {'failureType': LogValue.errorType(error)},
      );
      rethrow;
    }
  }

  Future<void> _maybeWipeWindowsProfile(String sessionId) async {
    if (_cleanupPersistence[sessionId] ?? true) return;
    // Native disposal and policy capture may yield. Admit the profile reset
    // only against current owners, including views whose close has not settled.
    if (_profileResetting ||
        _sessions.isNotEmpty ||
        _starts.keys.any((id) => id != sessionId) ||
        _closingSessions.keys.any((id) => id != sessionId) ||
        _cleanupDebts.keys.any((id) => id != sessionId)) {
      return;
    }
    _profileResetting = true;
    try {
      await _wipeWindowsProfile();
    } finally {
      _profileResetting = false;
    }
  }

  @override
  Future<void> closeAllSessions() async {
    final ids = {
      ..._groups.keys,
      ..._starts.keys.where((id) => _starts[id]?.state?.group == null),
      ..._sessions.keys.where((id) => _sessions[id]?.group == null),
      ..._closingSessions.keys,
      ..._cleanupDebts.keys.where((id) => _cleanupDebts[id]?.group == null),
    };
    for (final start in _starts.values) {
      start.cancel();
    }
    for (final state in _sessions.values) {
      state.retire();
    }
    await Future.wait(ids.map(closeSession));
    // Only another facade's retired lease is recovered here; its exact close
    // callback never enters this global join, avoiding self-recovery deadlock.
    if (!ids.contains(_sessionAdmission.activeSessionId)) {
      await _sessionAdmission.recoverRetiredCleanup();
    }
    if (_platform == TargetPlatform.windows && ids.length > 1) {
      // Parallel view closes may all observe another closing owner. Once they
      // have actually joined, retain the last exact owner if profile cleanup
      // fails, so trusted close can retry the remaining obligation.
      await _disposeSessionResources(ids.last, null);
    }
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    await closeAllSessions();
    if (!_liveNavigations.isClosed) await _liveNavigations.close();
  }

  Future<BrowserNavigationResult> _historyNavigation(
    BrowserSession session, {
    required Future<bool> Function(InAppWebViewController controller)
    canNavigate,
    required Future<void> Function(InAppWebViewController controller) navigate,
    required String blockedErrorType,
  }) async {
    final engineSession = _activeSession(session.id);
    engineSession.requireNoPendingDialog();
    final generation = engineSession.navigationGeneration;
    final sourceError = await _navigationSourceError(engineSession, generation);
    if (sourceError != null) {
      return BrowserNavigationResult.failed(
        sessionId: session.id,
        status: BrowserNavigationStatus.blocked,
        errorType: sourceError,
      );
    }
    final available = await canNavigate(engineSession.controller);
    final outcome = await _navigate(engineSession, (navigation) async {
      await _requireNavigationSource(engineSession, generation);
      _requireNavigationGeneration(engineSession, generation);
      engineSession.requireNavigation(navigation);
      if (!available) {
        throw BrowserSessionException(
          status: BrowserNavigationStatus.failed,
          errorType: blockedErrorType,
        );
      }
      await navigate(engineSession.controller);
    });
    return _navigationResult(
      engineSession,
      outcome,
      fallbackUrl: session.currentUrl,
    );
  }

  Future<String?> _navigationSourceError(
    _EngineSession session,
    int generation,
  ) async {
    bool changed() =>
        session.navigationGeneration != generation ||
        !identical(_sessions[session.sessionId], session);
    if (changed()) return 'browser_engine_unavailable';
    final nativeUrl = await _currentUrl(session);
    if (changed() || nativeUrl == null) return 'browser_engine_unavailable';
    final error = await navigationBlockError(nativeUrl, isMainFrame: true);
    if (changed()) return 'browser_engine_unavailable';
    if (error != null) return error;
    // Re-read after DNS: native navigation may have changed while awaiting it.
    final latest = await _currentUrl(session);
    if (changed() || latest == null || latest != nativeUrl) {
      return 'browser_engine_unavailable';
    }
    return null;
  }

  // No await may sit between this last generation check and the native action.
  void _requireNavigationGeneration(_EngineSession session, int generation) {
    if (session.navigationGeneration != generation ||
        !identical(_sessions[session.sessionId], session)) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_engine_unavailable',
      );
    }
  }

  Future<void> _requireNavigationSource(
    _EngineSession session,
    int generation,
  ) async {
    final error = await _navigationSourceError(session, generation);
    if (error != null) {
      throw BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: error,
      );
    }
  }

  void _requireStart(_PendingBrowserStart start) {
    if (_disposed ||
        start.cancelled ||
        start.state?.retired == true ||
        !identical(_starts[start.sessionId], start)) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.cancelled,
        errorType: 'browser_session_closed',
      );
    }
  }

  Future<_EngineSession> _obtainSession(
    String sessionId,
    int runId, {
    required Uri initialUrl,
  }) {
    if (_disposed ||
        _profileResetting ||
        _closingSessions.containsKey(sessionId) ||
        _cleanupDebts.isNotEmpty) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.cancelled,
        errorType: 'browser_session_closed',
      );
    }
    if (!BrowserPlatformCapabilities(_platform).canOpen) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_engine_unavailable',
      );
    }
    final existing =
        _groups[sessionId]?.tabs.activePage ?? _sessions[sessionId];
    if (existing != null && !existing.retired && existing.runId == runId) {
      return Future.value(existing);
    }
    final pending = _starts[sessionId];
    if (pending != null && pending.runId == runId && !pending.cancelled) {
      return pending.result;
    }
    if (pending != null ||
        existing != null ||
        _starts.length >= 4 ||
        !_sessionAdmission.tryAcquire(sessionId)) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.failed,
        errorType: 'browser_session_busy',
      );
    }
    final start = _PendingBrowserStart(sessionId, runId);
    _starts[sessionId] = start;
    start.result = _startSession(start, initialUrl);
    return start.result;
  }

  Future<_EngineSession> _startSession(
    _PendingBrowserStart start,
    Uri initialUrl,
  ) async {
    final sessionId = start.sessionId, runId = start.runId;
    var published = false;
    Object? primaryFailure;
    StackTrace? primaryStack;
    var startupStage = 'url_policy';
    try {
      final blocked = await navigationBlockError(initialUrl, isMainFrame: true);
      _requireStart(start);
      if (blocked != null) {
        throw BrowserSessionException(
          status: BrowserNavigationStatus.blocked,
          errorType: blocked,
        );
      }
      if (_platform == TargetPlatform.android && start.state?.group == null) {
        startupStage = 'cookie_policy';
        // Android's plugin implementation of `incognito: true` clears the
        // process-global cookie jar during every WebView construction. Keep
        // that setting off and clear explicitly only after exclusive admission
        // so one session can never destroy another session's authentication.
        if (!await _persistentSignIn()) {
          await (_clearCookies?.call() ??
              CookieManager.instance().deleteAllCookies());
        }
      }
      _requireStart(start);
      startupStage = 'session_state';
      final engineSession =
          start.state ??
          _EngineSession(
            sessionId: sessionId,
            runId: runId,
            createdAt: _now().toUtc(),
            bridge: BrowserPageBridgeScript(
              contentWorld: _platform == TargetPlatform.android
                  ? ContentWorld.PAGE
                  : _isolatedPageWorld,
            ),
            agent: BrowserPageAgentScript(
              readOnlyActions: _platform == TargetPlatform.android,
              contentWorld: _platform == TargetPlatform.android
                  ? ContentWorld.PAGE
                  : _isolatedPageWorld,
            ),
            subresourcePolicy: BrowserSubresourcePolicy(
              hostLookup: _hostLookup,
            ),
          );
      start.state = engineSession;
      _requireStart(start);
      startupStage = 'profile_policy';
      final persistent = engineSession.group == null
          ? await _persistentSignIn()
          : engineSession.persistent;
      _cleanupPersistence[sessionId] = persistent;
      _requireStart(start);
      engineSession.persistent = persistent;
      startupStage = 'headless_create';
      final headless =
          _headlessViewFactory?.call() ??
          HeadlessInAppWebView(
            keepAlive: engineSession.keepAlive,
            // The plugin compiles WebKit content rules asynchronously before
            // loading initial data. Wait for this inert load before any URL.
            initialData: browserBootstrapData(_platform),
            webViewEnvironment: _platform == TargetPlatform.windows
                ? await _getWindowsEnvironment()
                : null,
            initialSize: browserViewport(_platform),
            initialSettings:
                engineSession.childSetup?.settings ??
                browserWebViewSettings(_platform, persistent: persistent),
            initialUserScripts: UnmodifiableListView([
              engineSession.bridge.initialUserScript,
              engineSession.agent.initialUserScript,
            ]),
            onDownloadStartRequest: (controller, request) {
              if (engineSession.retired) return;
              final task =
                  Future<void>.sync(
                    () => _trackDownload(engineSession, request),
                  ).then<void>(
                    (_) {},
                    onError: (Object error) {
                      if (!engineSession.retired) {
                        engineSession.downloadFailure =
                            error is BrowserSessionException
                            ? error.errorType
                            : 'browser_download_failed';
                      }
                      AppLogger.instance.event(
                        LogEvents.agentBrowserLiveControlFailed,
                        fields: {
                          'failureType': LogValue.errorType(error),
                          'phase': LogValue.token('download'),
                        },
                      );
                    },
                  );
              unawaited(task);
            },
            shouldOverrideUrlLoading: (controller, action) =>
                _overrideUrlLoading(engineSession, action),
            shouldInterceptRequest: (controller, request) async {
              final target = Uri.tryParse(request.url.toString());
              if (!engineSession.retired &&
                  target != null &&
                  !await engineSession.subresourcePolicy.shouldBlock(target) &&
                  !engineSession.retired) {
                return null;
              }
              return WebResourceResponse(
                contentType: 'text/plain',
                contentEncoding: 'utf-8',
                data: Uint8List(0),
                statusCode: 403,
                reasonPhrase: 'Blocked',
                headers: const {},
              );
            },
            onUpdateVisitedHistory: (controller, url, isReload) =>
                _onVisitedHistory(engineSession, controller, url),
            onTitleChanged: (controller, title) {
              if (engineSession.retired) return;
              _publishNativeNavigation(engineSession, controller, title: title);
            },
            onLoadStart: (controller, url) {
              if (engineSession.retired) return;
              engineSession.markNavigationStarted(url?.uriValue);
              engineSession.consoleBuffer.clear();
              unawaited(_waitForUsableDocument(engineSession, controller, url));
            },
            onConsoleMessage: (controller, message) {
              if (engineSession.retired) return;
              final type = message.messageLevel
                  .toString()
                  .split('.')
                  .last
                  .toLowerCase();
              engineSession.consoleBuffer.add(type, message.message);
              if (type == 'error' &&
                  RegExp(
                    r'^(?:Uncaught|Unhandled)',
                    caseSensitive: false,
                  ).hasMatch(message.message)) {
                engineSession.consoleBuffer.addError(message.message);
              }
            },
            onLoadStop: (controller, url) =>
                _onLoadStop(engineSession, controller, url),
            onReceivedError: (controller, request, error) {
              if (engineSession.retired) return;
              if (request.isForMainFrame ?? true) {
                engineSession.completeNavigation(
                  const _NavigationOutcome.failed('navigation_failed'),
                );
              }
            },
            onReceivedHttpError: (controller, request, errorResponse) {
              if (engineSession.retired) return;
              if (request.isForMainFrame ?? false) {
                engineSession.lastHttpErrorStatus = errorResponse.statusCode;
              }
            },
            onJsConfirm: (controller, request) async {
              final answer = await engineSession.holdDialog(
                'confirm',
                request.message ?? '',
                origin: Uri.tryParse(request.url?.toString() ?? ''),
              );
              return JsConfirmResponse(
                handledByClient: true,
                action: answer.accept
                    ? JsConfirmResponseAction.CONFIRM
                    : JsConfirmResponseAction.CANCEL,
              );
            },
            onJsPrompt: (controller, request) async {
              final answer = await engineSession.holdDialog(
                'prompt',
                request.message ?? '',
                defaultValue: request.defaultValue,
                origin: Uri.tryParse(request.url?.toString() ?? ''),
              );
              return JsPromptResponse(
                handledByClient: true,
                action: answer.accept
                    ? JsPromptResponseAction.CONFIRM
                    : JsPromptResponseAction.CANCEL,
                value: answer.text,
              );
            },
            onJsAlert: (controller, request) async {
              await engineSession.holdDialog(
                'alert',
                request.message ?? '',
                origin: Uri.tryParse(request.url?.toString() ?? ''),
              );
              return JsAlertResponse(handledByClient: true);
            },
            onJsBeforeUnload: (controller, request) async {
              final answer = await engineSession.holdDialog(
                'beforeunload',
                request.message ?? '',
                origin: Uri.tryParse(request.url?.toString() ?? ''),
              );
              return JsBeforeUnloadResponse(
                handledByClient: true,
                action: answer.accept
                    ? JsBeforeUnloadResponseAction.CONFIRM
                    : JsBeforeUnloadResponseAction.CANCEL,
              );
            },
            onCreateWindow: (controller, action) =>
                _onCreateWindow(engineSession, action),
          );
      engineSession.webView = headless;
      _requireStart(start);
      startupStage = 'headless_run';
      await headless.run();
      _requireStart(start);
      startupStage = 'initial_load';
      if (_isApple(_platform)) {
        await bounded(
          engineSession.bootstrapReady.future,
          within: const Duration(seconds: 10),
          onTimeout: LogEvents.agentBrowserStartupTimedOut,
          fields: {'stage': LogValue.token('initial_load')},
        );
      }
      _requireStart(start);
      startupStage = 'controller_lookup';
      final controller = headless.webViewController;
      if (controller == null) {
        throw const BrowserStartupException.controllerUnavailable();
      }
      engineSession.controller = controller;
      if (_platform == TargetPlatform.android) {
        startupStage = 'isolated_world_bind';
        await _bindAndroidWorld(engineSession, headless);
        _requireStart(start);
      }
      _sessions[sessionId] = engineSession;
      if (engineSession.group == null) _admitGroup(engineSession);
      published = true;
      return engineSession;
    } on Object catch (error, stackTrace) {
      primaryFailure = error;
      primaryStack = stackTrace;
      logBrowserStartupIssue(stage: startupStage, error: error);
      rethrow;
    } finally {
      try {
        try {
          if (!published) {
            await _disposeSessionResources(
              sessionId,
              start.state,
              releaseGroup: start.state?.group == null,
            );
          }
        } on Object catch (cleanupError) {
          AppLogger.instance.event(
            LogEvents.agentBrowserSessionCleanupDegraded,
            fields: {
              'failureType': LogValue.errorType(cleanupError),
              'phase': LogValue.token('startup_rollback'),
            },
          );
          // Preserve the caller's original startup verdict and stack as well.
          if (primaryFailure != null) {
            Error.throwWithStackTrace(primaryFailure, primaryStack!);
          }
          rethrow;
        }
      } finally {
        if (identical(_starts[sessionId], start)) _starts.remove(sessionId);
        start.settled.complete();
      }
    }
  }

  Future<_NavigationOutcome> _navigate(
    _EngineSession engineSession,
    Future<void> Function(Completer<_NavigationOutcome>) action, {
    bool navigationOptional = false,
    bool initialLoad = false,
  }) async {
    engineSession.requireNoPendingDialog();
    engineSession.lastHttpErrorStatus = null;
    final navigation = engineSession.beginNavigation();
    try {
      // A native load-stop can finish without a usable identity sample. Recover
      // that baseline before dispatching another load, never from its polling:
      // request-stage callbacks may still expose the previous document there.
      if (engineSession.hasCommittedDocument &&
          engineSession.committedTimeOrigin == null) {
        final document = engineSession.documentGeneration;
        final generation = engineSession.navigationGeneration;
        final sample = await _documentReadiness(engineSession.controller);
        engineSession.requireNavigation(navigation);
        if (document == engineSession.documentGeneration &&
            generation == engineSession.navigationGeneration) {
          final origin = sample?['timeOrigin'];
          if (origin is num) engineSession.committedTimeOrigin = origin;
        }
      }
      await action(navigation);
    } on BrowserSessionException catch (error) {
      if (initialLoad) {
        logBrowserStartupIssue(stage: 'initial_load', error: error);
      }
      engineSession.abandonNavigation(navigation);
      return _NavigationOutcome.failed(error.errorType, status: error.status);
    } on Object catch (error) {
      if (initialLoad) {
        logBrowserStartupIssue(stage: 'initial_load', error: error);
      }
      engineSession.abandonNavigation(navigation);
      return _NavigationOutcome.failed(
        error is TimeoutException ? 'timeout' : 'navigation_failed',
        status: error is TimeoutException
            ? BrowserNavigationStatus.timedOut
            : BrowserNavigationStatus.failed,
      );
    }
    if (navigationOptional) {
      final started = await engineSession.waitForNavigationStart(
        navigation,
        grace: _navigationSettleGrace,
        poll: _navigationSettlePoll,
      );
      if (!started) {
        engineSession.abandonNavigation(navigation);
        return const _NavigationOutcome.none();
      }
    }
    final outcome = await navigation.future;
    if (initialLoad && !outcome.isSuccess) {
      logBrowserStartupIssue(
        stage: 'initial_load',
        error: BrowserSessionException(
          status: outcome.status,
          errorType: outcome.errorType ?? 'navigation_failed',
        ),
      );
    }
    return outcome;
  }

  @override
  Future<Object?> _script(_EngineSession engineSession, String call) async {
    engineSession.requireNoPendingDialog();
    final controller = engineSession.controller;
    final bridge = engineSession.bridge;
    var result = await controller.evaluateJavascript(
      source: call,
      contentWorld: bridge.contentWorld,
    );
    if (result != null) return result;

    engineSession.requireNoPendingDialog();
    final initialized = await controller.evaluateJavascript(
      source: bridge.initializerSource,
      contentWorld: bridge.contentWorld,
    );
    if (initialized != true) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.failed,
        errorType: 'browser_page_bridge_unavailable',
      );
    }
    engineSession.requireNoPendingDialog();
    result = await controller.evaluateJavascript(
      source: call,
      contentWorld: bridge.contentWorld,
    );
    if (result == null) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.failed,
        errorType: 'browser_page_bridge_unavailable',
      );
    }
    return result;
  }

  @override
  Future<Uri?> _currentUrl(_EngineSession engineSession) async {
    try {
      final url = await engineSession.controller.getUrl();
      return url == null ? null : Uri.tryParse(url.toString());
    } on Object {
      return null;
    }
  }

  Future<String?> _resolutionBlockError(Uri url) async {
    final blocked = await browserHostResolvesToBlockedAddress(
      url.host,
      lookup: _hostLookup,
    );
    return blocked ? 'blocked_url_host' : null;
  }

  /// Applies URL and DNS policy to a native main or child-frame navigation.
  @override
  @visibleForTesting
  Future<String?> navigationBlockError(
    Uri url, {
    required bool isMainFrame,
    bool initialDocument = false,
  }) async {
    if (!isMainFrame &&
        (url.toString() == 'about:blank' || url.toString() == 'about:srcdoc')) {
      return null;
    }
    if (_isApple(_platform) &&
        isMainFrame &&
        initialDocument &&
        (url.toString() == 'about:blank' || url.scheme == 'data')) {
      return null;
    }
    final validation = BrowserUrlPolicy.validate(url.toString());
    if (!validation.allowed) return validation.errorType;
    if (_isApple(_platform) && AppleBrowserBoundary.blocksUrl(url.toString())) {
      return 'blocked_url_host';
    }
    return _resolutionBlockError(validation.navigationUri!);
  }

  @override
  _EngineSession _requireSession(String sessionId) {
    final engineSession = _sessions[sessionId];
    if (engineSession == null || engineSession.retired) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.failed,
        errorType: 'browser_session_not_found',
      );
    }
    return engineSession;
  }

  static final _aboutBlank = Uri.parse('http://invalid.invalid/');
}

Uint8List _limitScreenshotWidthSync(Uint8List bytes, int maxWidth) {
  final decoded = image.decodeImage(bytes);
  if (decoded == null) throw const FormatException('Invalid screenshot');
  final resized = decoded.width > maxWidth
      ? image.copyResize(decoded, width: maxWidth)
      : decoded;
  return Uint8List.fromList(image.encodeJpg(resized, quality: 65));
}
