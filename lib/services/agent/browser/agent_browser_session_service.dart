import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show kIsWeb, TargetPlatform;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mime/mime.dart';
import 'package:uuid/uuid.dart';

import '../../../core/errors/exceptions.dart';
import '../../../core/async/bounded.dart';
import '../../../core/utils/log_ref.dart';
import 'browser_run_cleanup.dart';
import 'agent_browser_profile_gate.dart';
import 'browser_upload_transport.dart';
import '../../../features/agent/domain/agent_browser_session.dart';
import '../../../features/agent/domain/agent_browser_tab.dart';
import '../../../features/agent/domain/agent_browser_live_state.dart';
import '../../../features/agent/domain/agent_browser_snapshot.dart';
import '../../../features/agent/domain/agent_capability.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../core/local_data/identity_pinned_reader.dart';
import '../../../features/workspace/data/workspace_providers.dart';
import '../runtime/contracts/run_context_registry.dart';
import '../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../../features/agent/data/repositories/agent_workspace_repository.dart';
import '../../../features/agent/domain/agent_browser_download.dart';
import '../../../features/agent/domain/agent_external_action_draft.dart';
import '../../../core/database/tables.dart';
import '../../logging/log_fields.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import 'browser_host_resolution.dart';
import 'browser_startup_diagnostics.dart';
import 'browser_page_extras.dart';
import 'browser_visited_site_store.dart';
import 'in_app_webview_browser_session_engine.dart';
import 'playwright_browser_session_engine.dart';

part 'agent_browser_live_controller.dart';
part 'agent_browser_profile_manager.dart';
part 'agent_browser_session_contracts.dart';
part 'agent_browser_run_cleanup.dart';

final agentBrowserSessionEngineProvider = Provider<BrowserSessionEngine>((ref) {
  Future<bool> persistentSignIn() async {
    return true;
  }

  final engine = createBrowserSessionEngine(persistentSignIn: persistentSignIn);
  if (engine is PlaywrightBrowserSessionEngine ||
      engine is InAppWebViewBrowserSessionEngine) {
    ref.onDispose(() {
      final cleanup = engine is PlaywrightBrowserSessionEngine
          ? engine.dispose()
          : (engine as InAppWebViewBrowserSessionEngine).dispose();
      _observeBrowserDisposal(cleanup);
    });
  }
  return engine;
});

/// Runtime v2 keeps the one browser profile signed in between agent turns.

/// Selects the device engine; platform facts can be supplied by unit tests.
BrowserSessionEngine createBrowserSessionEngine({
  TargetPlatform? platform,
  Future<bool> Function()? persistentSignIn,
}) {
  if (kIsWeb) return const UnavailableBrowserSessionEngine();
  final selected = platform ?? BrowserPlatformCapabilities.current;
  if (!kIsWeb && selected == TargetPlatform.linux) {
    return PlaywrightBrowserSessionEngine(persistentSignIn: persistentSignIn);
  }
  if (!kIsWeb && BrowserPlatformCapabilities(selected).canOpen) {
    return InAppWebViewBrowserSessionEngine(persistentSignIn: persistentSignIn);
  }
  return const UnavailableBrowserSessionEngine();
}

final Provider<AgentBrowserSessionService> agentBrowserSessionServiceProvider =
    Provider<AgentBrowserSessionService>((ref) {
      final identity = ref.watch(localDataIdentityProvider);
      final service = AgentBrowserSessionService(
        runIsTerminal: _browserRunTerminalProbe(ref),
        engine: ref.watch(agentBrowserSessionEngineProvider),
        profileGate: ref.read(agentBrowserProfileGateProvider),
        uploadFileReader: _scopedBrowserUploadReader(ref, identity),
        visitedSites: SharedPreferencesBrowserVisitedSiteStore(
          identity: identity,
          preferences: () =>
              ref.read(localDataSharedPreferencesProvider(identity)),
        ),
        saveDownload: (runId, path, name, bytes, mimeType) async {
          final run = await ref.read(agentRunRepositoryProvider).getRun(runId);
          final file = await ref
              .read(agentWorkspaceRepositoryProvider)
              .addFileFromPath(
                run: run,
                sourcePath: path,
                fileName: name,
                kind: mimeType.startsWith('image/')
                    ? AgentWorkspaceFileKind.image
                    : AgentWorkspaceFileKind.data,
                mimeType: mimeType,
                extractText: false,
              );
          return AgentBrowserDownloadedFile(
            fileId: file.id,
            name: file.fileName,
            bytes: file.fileSize,
          );
        },
      );
      ref.onDispose(() => _observeBrowserDisposal(service.dispose()));
      return service;
    });

/// Stores one bounded download through the run's workspace repository.
typedef BrowserDownloadSaver =
    Future<AgentBrowserDownloadedFile> Function(
      int runId,
      String path,
      String name,
      int bytes,
      String mimeType,
    );

/// A file produced by the browser before workspace import.
class BrowserDownloadCandidate {
  const BrowserDownloadCandidate({
    required this.path,
    required this.name,
    required this.bytes,
    this.mimeType,
  });

  final String path;
  final String name;
  final int bytes;
  final String? mimeType;
}

/// Owns run-scoped browser sessions and guarded in-memory action drafts.
class AgentBrowserSessionService
    with
        _AgentBrowserLiveController,
        _AgentBrowserProfileManager,
        _AgentBrowserTabs
    implements BrowserRunCleanup {
  AgentBrowserSessionService({
    required BrowserSessionEngine engine,
    this.profileGate,
    this.defaultTimeout = const Duration(seconds: 20),
    this.cleanupTimeout = const Duration(seconds: 2),
    this.runIsTerminal,
    this.uploadFileReader,
    DateTime Function()? now,
    BrowserDownloadSaver? saveDownload,
    BrowserVisitedSiteStore? visitedSites,
    BrowserUrlValidation Function(String)? testUrlPolicy,
  }) : _engine = engine,
       _saveDownload = saveDownload,
       _visitedSites = visitedSites,
       _testUrlPolicy = testUrlPolicy,
       _now = now ?? DateTime.now {
    if (engine is BrowserLiveNavigationEngine) {
      _navigationUpdates = (engine as BrowserLiveNavigationEngine)
          .liveNavigations
          .listen(
            _onLiveNavigation,
            onError: (Object error, StackTrace stackTrace) {
              AppLogger.instance.event(
                error is TimeoutException
                    ? LogEvents.agentBrowserObservationTimedOut
                    : LogEvents.agentBrowserObservationDegraded,
                fields: asyncFailureFields(
                  error,
                  source: 'agent_browser_session_service',
                  operation: 'initialize',
                  category: 'agent',
                ),
              );

              for (final controller in _liveControllers.values) {
                controller.addError(error, stackTrace);
              }
            },
          );
    }
  }

  @override
  final BrowserSessionEngine _engine;
  @override
  final BrowserDownloadSaver? _saveDownload;
  @override
  final BrowserVisitedSiteStore? _visitedSites;
  @override
  final BrowserUrlValidation Function(String)? _testUrlPolicy;
  final Duration defaultTimeout;
  @override
  final AgentBrowserProfileGate? profileGate;

  /// Bounds caller waits while the real native close keeps its lease.
  final Duration cleanupTimeout;

  /// Only a positive terminal verdict may retire another run's session.
  final Future<bool> Function(int runId)? runIsTerminal;

  /// Reads existing chat files under the active turn and local identity.
  final BrowserUploadFileReader? uploadFileReader;
  @override
  final DateTime Function() _now;
  @override
  final _sessions = <String, BrowserSession>{};
  final _drafts = <String, BrowserActionDraft>{};
  @override
  final _sessionOwners = <String, _BrowserSessionOwner>{};
  final _closeOwners = <String, _BrowserSessionOwner>{};
  final _closeWork = <String, Future<void>>{};
  final _closeControllers = <String, StreamController<AgentBrowserLiveState>>{};
  final _progressHashes = <int, Hmac>{};
  bool _disposed = false;
  static const _maxSessionOwners = 32;
  final _navigationTrails = <String, BrowserNavigationTrail>{};
  final _unknownPageStates = <String>{};
  StreamSubscription<BrowserLiveNavigation>? _navigationUpdates;
  static const _uuid = Uuid();

  void _onLiveNavigation(BrowserLiveNavigation event) {
    final current = _live[event.sessionId];
    final session = _sessions[event.sessionId];
    if (current == null || session == null || !current.inTakeover) return;
    final validation = (_testUrlPolicy ?? BrowserUrlPolicy.validate)(
      event.url.toString(),
    );
    if (!validation.allowed) return;
    // Redirects and refreshes are passive even after the viewer detaches.
    // Only observed input, explicit user navigation and detach grace renew idle.
    final url = validation.navigationUri!;
    final rawTitle = event.title?.trim();
    final title = rawTitle == null || rawTitle.length <= 300
        ? rawTitle
        : rawTitle.substring(0, 300);
    _sessions[event.sessionId] = session.copyWith(
      currentUrl: url,
      updatedAt: _now(),
      canGoBack: event.canGoBack,
      canGoForward: event.canGoForward,
    );
    _emitLive(
      current.copyWith(
        url: safeBrowserUrl(url),
        title: title,
        loading: false,
        canGoBack: event.canGoBack,
        canGoForward: event.canGoForward,
      ),
    );
  }

  @override
  BrowserAxSessionEngine get _axEngine {
    final engine = _engine;
    if (engine is BrowserAxSessionEngine) {
      return engine as BrowserAxSessionEngine;
    }
    throw const BrowserSessionException(
      status: BrowserNavigationStatus.failed,
      errorType: 'browser_engine_unavailable',
    );
  }

  @override
  List<BrowserSession> sessionsForRun(int runId) => _sessions.values
      .where((session) => session.runId == runId)
      .toList(growable: false);

  BrowserSession? session({required int runId, required String sessionId}) {
    final session = _sessions[sessionId];
    return session?.runId == runId ? session : null;
  }

  /// Retained cleanup authority grants only close, never page read or action.
  bool ownsCloseSession({required int runId, required String sessionId}) =>
      _sessionOwners[sessionId]?.runId == runId ||
      _closeOwners[sessionId]?.runId == runId;

  BrowserNavigationTrail? navigationTrail({
    required int runId,
    required String sessionId,
  }) {
    final session = _sessions[sessionId];
    if (session == null || session.runId != runId) return null;
    final trail = _navigationTrails[sessionId];
    if (trail != null) return trail;
    final safeUrl = safeBrowserUrl(session.currentUrl);
    final host = safeUrl?.host;
    return BrowserNavigationTrail(
      sessionId: sessionId,
      pageCount: safeUrl == null ? 0 : 1,
      sameDomainHopCount: 0,
      rootHost: host,
      currentHost: host,
      createdAt: session.createdAt,
      updatedAt: session.updatedAt,
    );
  }

  BrowserActionDraft? draft({required int runId, required String draftId}) {
    final draft = _drafts[draftId];
    if (draft == null) return null;
    return session(runId: runId, sessionId: draft.sessionId) == null
        ? null
        : draft;
  }

  bool isDraftExpired(BrowserActionDraft draft) => draft.isExpiredAt(_now());

  Future<BrowserNavigationResult> openUrl({
    required int runId,
    required String url,
    String? sessionId,
    Duration? timeout,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final id = _safeId(sessionId) ?? _nextSessionId();
    if (sessionId != null) {
      try {
        _requireSession(id, runId);
      } on BrowserSessionException catch (error) {
        return BrowserNavigationResult.failed(
          sessionId: id,
          status: error.status,
          errorType: error.errorType,
        );
      }
    }
    final validation = (_testUrlPolicy ?? BrowserUrlPolicy.validate)(url);
    if (!validation.allowed) {
      if (sessionId == null) {
        logBrowserStartupIssue(
          stage: 'url_policy',
          error: BrowserSessionException(
            status: BrowserNavigationStatus.blocked,
            errorType: validation.errorType ?? 'invalid_url',
          ),
        );
      }
      return BrowserNavigationResult.failed(
        sessionId: id,
        status: BrowserNavigationStatus.blocked,
        errorType: validation.errorType,
      );
    }
    if (sessionId == null) await _reclaimRunSessions(runId);
    // Cleanup debt cannot block engines that allow independent views. The
    // engine alone decides whether its native session/cookie lease is free.
    if (_disposed ||
        _closeOwners.containsKey(id) ||
        _closeWork.containsKey(id) ||
        (!_sessionOwners.containsKey(id) &&
            _sessionOwners.length + _closeOwners.length >= _maxSessionOwners)) {
      return BrowserNavigationResult.failed(
        sessionId: id,
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_session_busy',
      );
    }
    final owner = _sessionOwners.putIfAbsent(
      id,
      () => _BrowserSessionOwner(runId),
    );
    final started = _now();
    try {
      final result = await _navigationCall(
        sessionId: id,
        timeout: timeout,
        isCancelled: isCancelled,
        cancellationSignal: cancellationSignal,
        body: () => _engine.openUrl(
          sessionId: id,
          runId: runId,
          url: validation.navigationUri!,
        ),
      );
      final remembered = await _rememberNavigationResult(
        owner: owner,
        runId: runId,
        result: result,
        fallbackUrl: validation.navigationUri,
        duration: _now().difference(started),
      );
      if (!remembered.isSuccess &&
          sessionId == null &&
          identical(_sessionOwners[id], owner)) {
        await _closeFailedOpen(id, runId);
      }
      return remembered;
    } on Object {
      if (sessionId == null && identical(_sessionOwners[id], owner)) {
        await _closeFailedOpen(id, runId);
      }
      rethrow;
    }
  }

  Future<BrowserNavigationResult> goBack({
    required int runId,
    required String sessionId,
    Duration? timeout,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) {
    return _sessionNavigation(
      runId: runId,
      sessionId: sessionId,
      timeout: timeout,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      body: (session) => _engine.goBack(session),
    );
  }

  Future<BrowserNavigationResult> goForward({
    required int runId,
    required String sessionId,
    Duration? timeout,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) {
    return _sessionNavigation(
      runId: runId,
      sessionId: sessionId,
      timeout: timeout,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      body: (session) => _engine.goForward(session),
    );
  }

  Future<BrowserPageSnapshot> inspect({
    required int runId,
    required String sessionId,
    int maxTextChars = 20000,
    Duration? timeout,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final session = _requireSession(sessionId, runId);
    return _guarded(
      sessionId: sessionId,
      timeout: timeout,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: () => closeSession(sessionId),
      body: () => _engine.inspect(session, maxTextChars: maxTextChars),
    );
  }

  Future<BrowserFormInspection> inspectForms({
    required int runId,
    required String sessionId,
    int maxFields = 80,
    Duration? timeout,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final session = _requireSession(sessionId, runId);
    return _guarded(
      sessionId: sessionId,
      timeout: timeout,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: () => closeSession(sessionId),
      body: () => _engine.inspectForms(session, maxFields: maxFields),
    );
  }

  Future<BrowserScreenshot?> screenshot({
    required int runId,
    required String sessionId,
    Duration? timeout,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final session = _requireSession(sessionId, runId);
    return _guarded(
      sessionId: sessionId,
      timeout: timeout,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: () => closeSession(sessionId),
      body: () => _engine.screenshot(session),
    );
  }

  bool pageStateUnknown(String sessionId) =>
      _unknownPageStates.contains(sessionId);

  Future<BrowserAxSnapshot> snapshot({
    required int runId,
    required String sessionId,
    int? sinceRev,
    String? scopeRef,
    bool interactiveOnly = false,
    int maxChars = 12000,
    int offset = 0,
    Map<String, Object?>? continuation,
    Duration? timeout,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) => _readSnapshot(
    runId: runId,
    sessionId: sessionId,
    sinceRev: sinceRev,
    scopeRef: scopeRef,
    interactiveOnly: interactiveOnly,
    maxChars: maxChars,
    offset: offset,
    continuation: continuation,
    timeout: timeout,
    isCancelled: isCancelled,
    cancellationSignal: cancellationSignal,
  );

  /// Android's installed WebView decides whether actions have a native world.
  bool? pageActionsAvailable(String sessionId) {
    final engine = _engine;
    return engine is BrowserActionAvailabilityEngine
        ? (engine as BrowserActionAvailabilityEngine).pageActionsAvailable(
            sessionId,
          )
        : null;
  }

  String? pageActionsUnavailableReason(String sessionId) {
    final engine = _engine;
    if (engine is BrowserActionUnavailableReasonEngine) {
      return (engine as BrowserActionUnavailableReasonEngine)
          .pageActionsUnavailableReason(sessionId);
    }
    return pageActionsAvailable(sessionId) == false
        ? 'browser_actions_require_webview_update'
        : null;
  }

  Future<BrowserActionOutcome> act({
    required int runId,
    required String sessionId,
    required BrowserActionRequest request,
    Duration? timeout,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final session = _requireSession(sessionId, runId);
    try {
      final outcome = await _guarded(
        sessionId: sessionId,
        timeout: timeout,
        isCancelled: isCancelled,
        cancellationSignal: cancellationSignal,
        abort: null,
        body: () => _axEngine.act(session, request),
      );
      if (outcome.code == BrowserActionCode.timeout) {
        _unknownPageStates.add(sessionId);
      }
      _scheduleThumbnail(sessionId, force: true);
      return outcome;
    } on BrowserSessionException catch (error) {
      if (error.status != BrowserNavigationStatus.timedOut) rethrow;
      _unknownPageStates.add(sessionId);
      return BrowserActionOutcome(
        code: BrowserActionCode.timeout,
        beforeRev: 0,
        afterRev: 0,
        url: session.currentUrl ?? Uri.parse('http://invalid.invalid/'),
        navigated: false,
        changedRefs: const [],
      );
    }
  }

  Future<BrowserEffectClassification> classifyEffect({
    required int runId,
    required String sessionId,
    required String ref,
    required String action,
    String? key,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final session = _requireSession(sessionId, runId);
    return _guarded(
      sessionId: sessionId,
      timeout: null,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      body: () => _axEngine.classifyEffect(session, ref, action, key: key),
    );
  }

  Future<Map<String, Object?>> extract({
    required int runId,
    required String sessionId,
    String? scopeRef,
    int maxChars = 20000,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final session = _requireSession(sessionId, runId);
    return _guarded(
      sessionId: sessionId,
      timeout: null,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: () => closeSession(sessionId),
      body: () async {
        return _axEngine.extract(
          session,
          scopeRef: scopeRef,
          maxChars: maxChars.clamp(200, 100000),
        );
      },
    );
  }

  Future<Map<String, Object?>> waitFor({
    required int runId,
    required String sessionId,
    String? text,
    String? goneRef,
    String? urlContains,
    int timeoutMs = 5000,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final session = _requireSession(sessionId, runId);
    return _guarded(
      sessionId: sessionId,
      timeout: Duration(milliseconds: timeoutMs.clamp(1, 15000) + 1000),
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: null,
      body: () => _axEngine.waitFor(
        session,
        text: text,
        goneRef: goneRef,
        urlContains: urlContains,
        timeoutMs: timeoutMs.clamp(1, 15000),
      ),
    );
  }

  Future<BrowserImageBytes?> screenshotBytes({
    required int runId,
    required String sessionId,
    int maxWidth = 1280,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final session = _requireSession(sessionId, runId);
    return _guarded(
      sessionId: sessionId,
      timeout: null,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: () => closeSession(sessionId),
      body: () async {
        final image = await _axEngine.screenshotBytes(
          session,
          maxWidth: maxWidth.clamp(200, 1280),
        );
        _scheduleThumbnail(sessionId, force: true);
        return image;
      },
    );
  }

  BrowserExtrasSessionEngine get _extrasEngine {
    final selected = _engine;
    if (selected is BrowserExtrasSessionEngine) {
      return selected as BrowserExtrasSessionEngine;
    }
    throw const BrowserSessionException(
      status: BrowserNavigationStatus.failed,
      errorType: 'browser_engine_unavailable',
    );
  }

  /// Lists images after the same takeover fence used by snapshots.
  Future<List<Map<String, Object?>>> getImages({
    required int runId,
    required String sessionId,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final session = _requireSession(sessionId, runId);
    return _guarded(
      sessionId: sessionId,
      timeout: null,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: () => closeSession(sessionId),
      body: () async {
        return _extrasEngine.getImages(session);
      },
    );
  }

  /// Reads bounded console output after the same takeover fence.
  Future<Map<String, Object?>> console({
    required int runId,
    required String sessionId,
    bool clear = false,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final session = _requireSession(sessionId, runId);
    return _guarded(
      sessionId: sessionId,
      timeout: null,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: () => closeSession(sessionId),
      body: () async {
        return _extrasEngine.console(session, clear: clear);
      },
    );
  }

  /// Captures numbered boxes whose labels map to the current snapshot refs.
  Future<BrowserAnnotatedScreenshot?> annotatedScreenshot({
    required int runId,
    required String sessionId,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final session = _requireSession(sessionId, runId);
    return _guarded(
      sessionId: sessionId,
      timeout: null,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: () => closeSession(sessionId),
      body: () async {
        final boxes = await _extrasEngine.annotations(session);
        _requireSession(sessionId, runId);
        final shot = await _axEngine.screenshotBytes(session, maxWidth: 1280);
        if (shot == null) return null;
        return annotateBrowserScreenshot(shot, boxes);
      },
    );
  }

  Future<Map<String, Object?>> pendingDialog({
    required int runId,
    required String sessionId,
    String? tabId,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final session = _requireSession(sessionId, runId);
    return _guarded(
      sessionId: sessionId,
      timeout: null,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: () => closeSession(sessionId),
      body: () async {
        final result = tabId != null && _engine is BrowserTabsSessionEngine
            ? await (_engine as BrowserTabsSessionEngine).pendingTabDialog(
                session,
                tabId,
              )
            : await _axEngine.pendingDialog(session);
        return result;
      },
    );
  }

  Future<BrowserNavigationResult> reload({
    required int runId,
    required String sessionId,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) => _sessionNavigation(
    runId: runId,
    sessionId: sessionId,
    timeout: null,
    isCancelled: isCancelled,
    cancellationSignal: cancellationSignal,
    body: (session) => _axEngine.reload(session),
  );

  Future<BrowserNavigationResult> click({
    required int runId,
    required String sessionId,
    required String elementId,
    Duration? timeout,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) {
    return _sessionNavigation(
      runId: runId,
      sessionId: sessionId,
      timeout: timeout,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      body: (session) =>
          _engine.click(session, elementId: _safeElementId(elementId)),
    );
  }

  Future<BrowserNavigationResult> followLink({
    required int runId,
    required String sessionId,
    required String elementId,
    Duration? timeout,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) {
    return _sessionNavigation(
      runId: runId,
      sessionId: sessionId,
      timeout: timeout,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      body: (session) =>
          _engine.followLink(session, elementId: _safeElementId(elementId)),
    );
  }

  BrowserActionDraft createFillDraft({
    required int runId,
    required String sessionId,
    required Map<String, String> fieldValues,
    Set<String> sensitiveFieldIds = const <String>{},
    Map<String, BrowserFormFieldSensitivity> fieldSensitivity =
        const <String, BrowserFormFieldSensitivity>{},
    Duration ttl = const Duration(minutes: 10),
  }) {
    _requireSession(sessionId, runId);
    final safeFieldValues = _safeFieldValues(fieldValues);
    final safeSensitivity = _safeFieldSensitivity(fieldSensitivity);
    final safeSensitiveFieldIds = _safeFieldIdSet(sensitiveFieldIds);
    safeSensitiveFieldIds.addAll(
      safeSensitivity.entries
          .where((entry) => entry.value.requiresConfirmation)
          .map((entry) => entry.key),
    );
    final now = _now().toUtc();
    final draft = BrowserActionDraft(
      id: _nextDraftId(),
      sessionId: sessionId,
      kind: BrowserActionKind.fillDraft,
      createdAt: now,
      expiresAt: now.add(ttl),
      fieldValues: Map.unmodifiable(safeFieldValues),
      sensitiveFieldIds: Set.unmodifiable(safeSensitiveFieldIds),
      fieldSensitivity: Map.unmodifiable(safeSensitivity),
      requiresExternalConfirmation: safeSensitiveFieldIds.isNotEmpty,
    );
    _drafts[draft.id] = draft;
    return draft;
  }

  Future<BrowserNavigationResult> applyFillDraft({
    required int runId,
    required String draftId,
    bool externalActionConfirmed = false,
    Duration? timeout,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final draft = _requireDraft(
      draftId,
      BrowserActionKind.fillDraft,
      runId: runId,
    );
    if (draft.requiresExternalConfirmation && !externalActionConfirmed) {
      return BrowserNavigationResult.failed(
        sessionId: draft.sessionId,
        status: BrowserNavigationStatus.blocked,
        errorType: 'external_confirmation_required',
      );
    }
    if (draft.isExpiredAt(_now())) {
      return BrowserNavigationResult.failed(
        sessionId: draft.sessionId,
        status: BrowserNavigationStatus.failed,
        errorType: 'draft_expired',
      );
    }
    return _sessionNavigation(
      runId: runId,
      sessionId: draft.sessionId,
      timeout: timeout,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: () => closeSession(draft.sessionId),
      body: (session) => _engine.applyFillDraft(session, draft),
    );
  }

  BrowserActionDraft createSubmitDraft({
    required int runId,
    required String sessionId,
    required String targetElementId,
    String? targetSummary,
    String? targetFormId,
    Uri? targetUrl,
    AgentExternalActionType? externalActionType,
    AgentExternalActionRiskLevel? externalRiskLevel,
    int formFieldCount = 0,
    int sensitiveFormFieldCount = 0,
    int currentValueCount = 0,
    Duration ttl = const Duration(minutes: 5),
  }) {
    _requireSession(sessionId, runId);
    final now = _now().toUtc();
    final draft = BrowserActionDraft(
      id: _nextDraftId(),
      sessionId: sessionId,
      kind: BrowserActionKind.submitDraft,
      createdAt: now,
      expiresAt: now.add(ttl),
      targetElementId: _safeElementId(targetElementId),
      targetUrl: safeBrowserUrl(targetUrl),
      targetSummary: targetSummary,
      targetFormId: targetFormId == null ? null : _safeElementId(targetFormId),
      externalActionType: externalActionType,
      externalRiskLevel: externalRiskLevel,
      formFieldCount: formFieldCount.clamp(0, 1000).toInt(),
      sensitiveFormFieldCount: sensitiveFormFieldCount.clamp(0, 1000).toInt(),
      currentValueCount: currentValueCount.clamp(0, 1000).toInt(),
      requiresExternalConfirmation: true,
    );
    _drafts[draft.id] = draft;
    return draft;
  }

  Future<BrowserNavigationResult> executeSubmitDraft({
    required int runId,
    required String draftId,
    required bool externalActionConfirmed,
    AgentExternalActionDraftGuardResult? guardResult,
    Duration? timeout,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
    BrowserApprovedSubmit? approvedSubmit,
  }) async {
    final draft = _requireDraft(
      draftId,
      BrowserActionKind.submitDraft,
      runId: runId,
    );
    final confirmed = externalActionConfirmed && (guardResult?.allowed ?? true);
    if (!confirmed) {
      return BrowserNavigationResult.failed(
        sessionId: draft.sessionId,
        status: BrowserNavigationStatus.blocked,
        errorType: 'external_confirmation_required',
      );
    }
    if (draft.isExpiredAt(_now())) {
      return BrowserNavigationResult.failed(
        sessionId: draft.sessionId,
        status: BrowserNavigationStatus.failed,
        errorType: 'draft_expired',
      );
    }
    return _sessionNavigation(
      runId: runId,
      sessionId: draft.sessionId,
      timeout: timeout,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: () => closeSession(draft.sessionId),
      body: (session) => approvedSubmit == null
          ? _engine.executeSubmitDraft(session, draft)
          : _engine is PlaywrightBrowserSessionEngine
          ? _engine.executeApprovedSubmitDraft(session, draft, approvedSubmit)
          : Future.value(
              BrowserNavigationResult.failed(
                sessionId: session.id,
                status: BrowserNavigationStatus.blocked,
                errorType: 'browser_submit_payload_unverifiable',
              ),
            ),
    );
  }

  Future<BrowserSubmitInspection?> inspectSubmit({
    required int runId,
    required String sessionId,
    required String elementId,
  }) async {
    await _waitForTakeover(sessionId, null, null);
    final session = _requireSession(sessionId, runId);
    return _engine is PlaywrightBrowserSessionEngine
        ? await _engine.inspectSubmit(session, elementId)
        : null;
  }

  bool get requiresVerifiedSubmit => _engine is PlaywrightBrowserSessionEngine;

  /// Navigates for the user while they hold control of [sessionId].
  ///
  /// Agent actions stay held behind the takeover gate; this path is open only
  /// during takeover, keeps the URL policy, and updates the live state.
  Future<BrowserNavigationResult> userNavigate(
    String sessionId,
    AgentBrowserUserNavigation action, {
    String? url,
  }) async {
    await profileGate?.requireReady();
    final session = _sessions[sessionId];
    if (session == null || !_takeoverWaiters.containsKey(sessionId)) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_takeover_required',
      );
    }
    Uri? target;
    if (action == AgentBrowserUserNavigation.open) {
      final checked = BrowserUrlPolicy.validate(url ?? '');
      if (!checked.allowed || checked.navigationUri == null) {
        return BrowserNavigationResult.failed(
          sessionId: sessionId,
          status: BrowserNavigationStatus.blocked,
          errorType: checked.errorType ?? 'invalid_url',
        );
      }
      target = checked.navigationUri;
    }
    final owner = _sessionOwners[sessionId];
    recordTakeoverActivity(sessionId);
    final started = _now();
    final live = _live[sessionId];
    if (live != null) _emitLive(live.copyWith(loading: true));
    BrowserNavigationResult result;
    try {
      result = await switch (action) {
        AgentBrowserUserNavigation.back => _engine.goBack(session),
        AgentBrowserUserNavigation.forward => _engine.goForward(session),
        AgentBrowserUserNavigation.reload => _axEngine.reload(session),
        AgentBrowserUserNavigation.open => _engine.openUrl(
          sessionId: sessionId,
          runId: session.runId,
          url: target!,
        ),
      }.timeout(defaultTimeout);
    } on TimeoutException {
      result = BrowserNavigationResult.failed(
        sessionId: sessionId,
        status: BrowserNavigationStatus.timedOut,
        errorType: 'timeout',
        timedOut: true,
      );
    } on BrowserSessionException catch (error) {
      result = BrowserNavigationResult.failed(
        sessionId: sessionId,
        status: error.status,
        errorType: error.errorType,
        timedOut: error.status == BrowserNavigationStatus.timedOut,
      );
    } finally {
      final current = _live[sessionId];
      if (current != null) _emitLive(current.copyWith(loading: false));
    }
    return _rememberNavigationResult(
      owner: owner,
      runId: session.runId,
      result: result,
      fallbackUrl: target ?? session.currentUrl,
      duration: _now().difference(started),
      userNavigation: true,
    );
  }

  @override
  Future<void> _closeEndedTakeover(String sessionId) =>
      _closeEndedTakeoverBounded(sessionId);

  @override
  Future<void> closeSession(String sessionId) {
    final joining = _closeWork[sessionId];
    if (joining != null) return joining;
    final owner = _sessionOwners.remove(sessionId);
    if (owner != null) {
      owner.retired = true;
      _closeOwners[sessionId] = owner;
    }
    final cleanupOwner = _closeOwners[sessionId];
    // Revoke page/view authority before invoking any asynchronous cleanup.
    _takeoverActivityAt.remove(sessionId);
    _takeoverDetachedAt.remove(sessionId);
    final gate = _takeoverWaiters.remove(sessionId);
    if (gate != null && !gate.isCompleted) gate.complete();
    _liveTimers.remove(sessionId)?.cancel();
    final oldLive = _live.remove(sessionId);
    if (oldLive != null && !_runLiveChanges.isClosed) {
      _runLiveChanges.add(oldLive.runId);
    }
    _lastThumbnailAt.remove(sessionId);
    final controller =
        _liveControllers.remove(sessionId) ?? _closeControllers[sessionId];
    if (controller != null) _closeControllers[sessionId] = controller;
    _sessions.remove(sessionId);
    _drafts.removeWhere((_, draft) => draft.sessionId == sessionId);
    _navigationTrails.remove(sessionId);
    _unknownPageStates.remove(sessionId);
    late Future<void> owned;
    owned =
        (() async {
          try {
            // The engine retires its page/download/start owner synchronously.
            try {
              await _settleDownloadPublications(sessionId);
            } finally {
              await Future.wait<void>([
                Future<void>.sync(() => _engine.closeSession(sessionId)),
                if (controller != null) Future<void>.sync(controller.close),
              ]);
            }
            _closeOwners.remove(sessionId);
            _closeControllers.remove(sessionId);
            if (cleanupOwner?.opened == true) {
              AppLogger.instance.event(
                LogEvents.agentBrowserSessionCleanupOk,
                fields: {
                  'runRef': LogValue.ref(LogRef.rowId(cleanupOwner?.runId)),
                  'sessionRef': LogValue.ref(LogRef.opaque(sessionId)),
                  'stage': LogValue.token('closed'),
                },
              );
            }
          } on Object catch (error) {
            AppLogger.instance.event(
              LogEvents.agentBrowserSessionCleanupDegraded,
              fields: {
                'failureType': LogValue.errorType(error),
                'runRef': LogValue.ref(LogRef.rowId(cleanupOwner?.runId)),
                'sessionRef': LogValue.ref(LogRef.opaque(sessionId)),
                'stage': LogValue.token('close'),
              },
            );
            rethrow;
          }
        })().whenComplete(() {
          _closeWork.remove(sessionId);
        });
    _closeWork[sessionId] = owned;
    return owned;
  }

  @override
  Future<void> closeRunSessionsBounded(
    int runId, {
    bool preserveTakeover = true,
  }) => _retireRunProgressHash(runId, preserveTakeover: preserveTakeover);

  Future<void> closeRunSessions(int runId) async {
    final ids = {
      ..._sessionOwners.entries
          .where((entry) => entry.value.runId == runId)
          .map((entry) => entry.key),
      ..._closeOwners.entries
          .where((entry) => entry.value.runId == runId)
          .map((entry) => entry.key),
    };
    await Future.wait(ids.map(closeSession));
  }

  Future<void> dispose() async {
    _disposed = true;
    _progressHashes.clear();
    final ids = {
      ..._sessionOwners.keys,
      ..._closeOwners.keys,
      ..._closeWork.keys,
    };
    final closes = ids.map(closeSession).toList(growable: false);
    await Future.wait<void>([
      ...closes,
      if (_navigationUpdates != null) _navigationUpdates!.cancel(),
    ]);
    if (!_runLiveChanges.isClosed) await _runLiveChanges.close();
  }

  Future<BrowserNavigationResult> _sessionNavigation({
    required int runId,
    required String sessionId,
    required Duration? timeout,
    required bool Function()? isCancelled,
    Future<void>? cancellationSignal,
    Future<void> Function()? abort,
    required Future<BrowserNavigationResult> Function(BrowserSession session)
    body,
  }) async {
    final session = _requireSession(sessionId, runId);
    final owner = _sessionOwners[sessionId];
    final started = _now();
    final result = await _navigationCall(
      sessionId: sessionId,
      timeout: timeout,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: abort,
      body: () => body(session),
    );
    return _rememberNavigationResult(
      owner: owner,
      runId: session.runId,
      result: result,
      fallbackUrl: session.currentUrl,
      duration: _now().difference(started),
    );
  }

  Future<BrowserNavigationResult> _navigationCall({
    required String sessionId,
    required Duration? timeout,
    required bool Function()? isCancelled,
    Future<void>? cancellationSignal,
    Future<void> Function()? abort,
    required Future<BrowserNavigationResult> Function() body,
  }) async {
    final live = _live[sessionId];
    if (live != null) _emitLive(live.copyWith(loading: true));
    try {
      return await _guarded(
        sessionId: sessionId,
        timeout: timeout,
        isCancelled: isCancelled,
        cancellationSignal: cancellationSignal,
        abort: abort ?? () => closeSession(sessionId),
        body: body,
      );
    } on BrowserSessionException catch (error) {
      return BrowserNavigationResult.failed(
        sessionId: sessionId,
        status: error.status,
        errorType: error.errorType,
        timedOut: error.status == BrowserNavigationStatus.timedOut,
      );
    } finally {
      final current = _live[sessionId];
      if (current != null) _emitLive(current.copyWith(loading: false));
    }
  }

  @override
  Future<T> _guarded<T>({
    required String sessionId,
    required Duration? timeout,
    required bool Function()? isCancelled,
    Future<void>? cancellationSignal,
    Future<void> Function()? abort,
    required Future<T> Function() body,
  }) async {
    await profileGate?.requireReady();
    final owner = _sessionOwners[sessionId];
    await _waitForTakeover(sessionId, isCancelled, cancellationSignal);
    if ((isCancelled?.call() ?? false) ||
        owner?.retired == true ||
        owner?.terminal == true ||
        !identical(_sessionOwners[sessionId], owner)) {
      throw const BrowserSessionException.cancelled();
    }
    var settled = false;
    var cancellationStarted = false;
    Future<void>? cancellationCleanup;
    Future<void> abortOwned({required bool cancellation}) async {
      if (owner == null ||
          (!identical(_sessionOwners[sessionId], owner) &&
              !identical(_closeOwners[sessionId], owner))) {
        return;
      }
      final cleanup = abort != null
          ? Future<void>.sync(abort)
          : cancellation
          ? closeSession(sessionId)
          : null;
      if (cleanup == null) return;
      try {
        await bounded<void>(
          cleanup,
          within: cleanupTimeout,
          onTimeout: LogEvents.agentBrowserSessionCleanupTimedOut,
          fields: {
            'runRef': LogValue.ref(LogRef.rowId(owner.runId)),
            'sessionRef': LogValue.ref(LogRef.opaque(sessionId)),
            'stage': LogValue.token(cancellation ? 'cancel' : 'timeout'),
          },
        );
        // log-hygiene: ignore bounded logs this exact timeout; _closeWork retains native cleanup.
      } on TimeoutException {
        // The real close remains in _closeWork and keeps its native lock.
        return;
      }
    }

    try {
      profileGate?.requireAdmitted();
      final operation = body().timeout(timeout ?? defaultTimeout);
      final result = cancellationSignal == null
          ? await operation
          : await Future.any<T>([
              operation,
              () async {
                await cancellationSignal;
                if (settled) return await operation;
                cancellationStarted = true;
                cancellationCleanup = abortOwned(cancellation: true);
                await cancellationCleanup;
                throw const BrowserSessionException.cancelled();
              }(),
            ]);
      if (cancellationStarted || (isCancelled?.call() ?? false)) {
        await (cancellationCleanup ?? abortOwned(cancellation: true));
        throw const BrowserSessionException.cancelled();
      }
      return result;
    } on TimeoutException {
      await abortOwned(cancellation: false);
      throw const BrowserSessionException.timedOut();
    } finally {
      settled = true;
      await cancellationCleanup;
    }
  }

  Future<BrowserNavigationResult> _rememberNavigationResult({
    required _BrowserSessionOwner? owner,
    required int runId,
    required BrowserNavigationResult result,
    required Uri? fallbackUrl,
    required Duration duration,
    bool userNavigation = false,
  }) async {
    if (_disposed ||
        owner == null ||
        owner.retired ||
        (owner.terminal && !userNavigation) ||
        !identical(_sessionOwners[result.sessionId], owner)) {
      if (!result.isSuccess) {
        return BrowserNavigationResult.failed(
          sessionId: result.sessionId,
          status: result.status,
          errorType: result.errorType,
          url: safeBrowserUrl(result.url ?? fallbackUrl),
          timedOut: result.timedOut,
          duration: result.duration ?? duration,
        );
      }
      return BrowserNavigationResult.failed(
        sessionId: result.sessionId,
        status: BrowserNavigationStatus.cancelled,
        errorType: 'browser_session_closed',
      );
    }
    final existing = _sessions[result.sessionId];
    final previousUrl = existing?.currentUrl;
    final rawUrl = result.session?.currentUrl ?? result.url ?? fallbackUrl;
    final validation = rawUrl == null
        ? null
        : (_testUrlPolicy ?? BrowserUrlPolicy.validate)(rawUrl.toString());
    if (result.isSuccess && validation != null && !validation.allowed) {
      return BrowserNavigationResult.failed(
        sessionId: result.sessionId,
        status: BrowserNavigationStatus.blocked,
        errorType: validation.errorType,
        url: safeBrowserUrl(fallbackUrl),
        duration: result.duration ?? duration,
      );
    }
    // Keep the query in the private session for approval binding. Tool and
    // persisted metadata still pass through safeBrowserUrl before display.
    final safeUrl = validation?.navigationUri ?? rawUrl;
    final nextSession =
        result.session ??
        existing?.copyWith(updatedAt: _now(), currentUrl: safeUrl) ??
        BrowserSession.create(
          id: result.sessionId,
          runId: runId,
          currentUrl: safeUrl,
          now: _now(),
        );
    if (result.isSuccess) {
      owner.opened = true;
      _sessions[nextSession.id] = nextSession.copyWith(
        updatedAt: _now(),
        currentUrl: safeUrl,
      );
      _navigationTrails[nextSession.id] = _nextNavigationTrail(
        existing: _navigationTrails[nextSession.id],
        sessionId: nextSession.id,
        previousUrl: previousUrl,
        currentUrl: safeUrl,
      );
      final saved = _sessions[nextSession.id]!;
      final previous = _live[nextSession.id];
      _emitLive(
        AgentBrowserLiveState(
          sessionId: saved.id,
          runId: saved.runId,
          url: safeBrowserUrl(saved.currentUrl),
          title: previous?.title,
          canGoBack: saved.canGoBack,
          canGoForward: saved.canGoForward,
          inTakeover: previous?.inTakeover ?? false,
          pendingDialog: previous?.pendingDialog,
          thumbnail: previous?.thumbnail,
        ),
      );
      _scheduleThumbnail(nextSession.id, force: true);
      if (safeUrl?.host case final String host) {
        await _visitedSites?.remember(host);
      }
    }
    return BrowserNavigationResult(
      sessionId: result.sessionId,
      status: result.status,
      session: result.isSuccess ? _sessions[nextSession.id] : result.session,
      snapshot: result.snapshot,
      url: safeUrl,
      errorType: result.errorType,
      timedOut: result.timedOut,
      duration: result.duration ?? duration,
    );
  }

  @override
  BrowserSession _requireSession(String sessionId, int runId) {
    final session = _sessions[sessionId];
    if (session == null || session.runId != runId) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.failed,
        errorType: 'browser_session_not_found',
      );
    }
    return session;
  }

  BrowserActionDraft _requireDraft(
    String draftId,
    BrowserActionKind kind, {
    required int runId,
  }) {
    final draft = _drafts[draftId];
    if (draft == null ||
        draft.kind != kind ||
        session(runId: runId, sessionId: draft.sessionId) == null) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.failed,
        errorType: 'browser_action_draft_not_found',
      );
    }
    return draft;
  }

  String _nextSessionId() => 'browser-session-${_uuid.v4()}';

  String _nextDraftId() => 'browser-draft-${_uuid.v4()}';

  BrowserNavigationTrail _nextNavigationTrail({
    required BrowserNavigationTrail? existing,
    required String sessionId,
    required Uri? previousUrl,
    required Uri? currentUrl,
  }) {
    final now = _now().toUtc();
    final currentHost = safeBrowserUrl(currentUrl)?.host;
    final previousHost = safeBrowserUrl(previousUrl)?.host;
    final sameDomainHop =
        previousHost != null &&
        currentHost != null &&
        previousHost.toLowerCase() == currentHost.toLowerCase();
    return BrowserNavigationTrail(
      sessionId: sessionId,
      pageCount: (existing?.pageCount ?? 0) + (currentHost == null ? 0 : 1),
      sameDomainHopCount:
          (existing?.sameDomainHopCount ?? 0) + (sameDomainHop ? 1 : 0),
      rootHost: existing?.rootHost ?? currentHost,
      currentHost: currentHost,
      createdAt: existing?.createdAt ?? now,
      updatedAt: now,
    );
  }
}
