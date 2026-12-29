import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import 'package:flutter_inappwebview/flutter_inappwebview.dart'
    show ContentWorld;

import '../../../features/agent/domain/agent_browser_session.dart';
import '../../../features/agent/domain/agent_browser_snapshot.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import 'agent_browser_session_service.dart';
import 'browser_host_resolution.dart';
import 'browser_upload_transport.dart';
import 'browser_page_data.dart';
import 'browser_page_script.dart';
import 'browser_page_agent_script.dart';
import 'browser_page_extras.dart';
import 'browser_cdp_observations.dart';
import '../../../core/async/bounded.dart';
import '../../../core/errors/exceptions.dart';
import 'browser_field_sensitivity.dart';
import 'playwright_browser_process.dart';

/// Creates a channel before starting it, so cancellation also owns startup.
typedef PlaywrightChannelFactory =
    PlaywrightBrowserChannel Function(BrowserRequestAuthorization authorize);

/// Linux browser tools use an app-owned, sandboxed Chromium process per session.
/// Page content and form values stay on private pipes and in existing bounded
/// domain models. The normal service still owns permissions and action drafts.
class PlaywrightBrowserSessionEngine
    implements
        BrowserSessionEngine,
        BrowserUploadSessionEngine,
        BrowserTabsSessionEngine,
        BrowserActiveTabLiveEngine,
        BrowserAxSessionEngine,
        BrowserContinuationSnapshotEngine,
        BrowserCoordinateTargetEngine,
        BrowserInputTransportEngine,
        BrowserExtrasSessionEngine,
        BrowserLiveSessionEngine,
        BrowserLiveNavigationEngine,
        BrowserDownloadSessionEngine,
        BrowserProfileSessionEngine {
  PlaywrightBrowserSessionEngine({
    PlaywrightBrowserPaths? paths,
    PlaywrightChannelFactory? channelFactory,
    BrowserHostLookup? hostLookup,
    DateTime Function()? now,
    Future<bool> Function()? persistentSignIn,
    String? profileDirectory,
    BrowserUrlValidation Function(String)? testUrlPolicy,
  }) : _paths = paths ?? PlaywrightBrowserPaths.bundled(),
       _channelFactory = channelFactory,
       _hostLookup = hostLookup,
       _persistentSignIn = persistentSignIn ?? (() async => true),
       _profileDirectory = profileDirectory,
       _testUrlPolicy = testUrlPolicy,
       _now = now ?? DateTime.now;

  final PlaywrightBrowserPaths _paths;
  final PlaywrightChannelFactory? _channelFactory;
  final BrowserHostLookup? _hostLookup;
  final Future<bool> Function() _persistentSignIn;
  final String? _profileDirectory;
  String? _activeProfileSession;
  final BrowserUrlValidation Function(String)? _testUrlPolicy;
  final DateTime Function() _now;
  final _sessions = <String, _Session>{};
  final _pendingStarts = <String, _PendingStart>{};
  final _closingSessions = <String, Future<void>>{};
  var _profileResetting = false;
  static const _maxOwnedSessions = 4;
  static final _nativeOwners = <_LinuxNativeOwner>{};
  static _LinuxNativeOwner? _profileOwner;
  static Object? _profileWipeOwner;
  final _liveNavigations = StreamController<BrowserLiveNavigation>.broadcast();
  @override
  Stream<BrowserLiveNavigation> get liveNavigations => _liveNavigations.stream;
  var _disposed = false;

  @override
  Map<String, Object?> tabMetadata(String sessionId) => Map.unmodifiable({
    ...?_sessions[sessionId]?.tabFacts,
    'new_tab_ids': const <String>[],
  });

  @override
  Future<Map<String, Object?>> tabs(
    BrowserSession session, {
    required String action,
    Uri? url,
    String? tabId,
    bool activate = true,
  }) async {
    final method = switch (action) {
      'list' => 'tabsList',
      'open' => 'tabsOpen',
      'switch' => 'tabsSwitch',
      'close' => 'tabsClose',
      _ => throw _missing,
    };
    final state = _require(session);
    final result = await _request(state, method, {
      if (action == 'open') 'url': url.toString(),
      if (action == 'open') 'activate': activate,
      if (action == 'switch' || action == 'close') 'tab_id': tabId,
    });
    if (result is! Map) throw _unavailable;
    final records = result['tabs'];
    return {
      ...result.cast<String, Object?>(),
      if (records is List)
        'tabs': [
          for (final row in records)
            if (row is Map)
              {
                ...row.cast<String, Object?>(),
                'tab_id': row['id'],
                'url': safeBrowserUrl(
                  Uri.tryParse(row['url']?.toString() ?? ''),
                )?.toString(),
              },
        ],
    };
  }

  @override
  Object? activeLiveTabIdentity(String sessionId) =>
      _sessions[sessionId]?.selectionIdentity;

  @override
  BrowserLiveTabSelection? currentLiveTabSelection(String sessionId) {
    final state = _sessions[sessionId];
    if (state == null || state.closed || state.selectedUrl == null) return null;
    return BrowserLiveTabSelection(
      BrowserSession(
        id: state.id,
        runId: state.runId,
        status: BrowserSessionStatus.active,
        currentUrl: state.selectedUrl!,
        createdAt: state.createdAt,
        updatedAt: _now().toUtc(),
      ),
      state.selectionIdentity,
      title: state.selectedTitle,
    );
  }

  @override
  Future<BrowserLiveTabSelection> selectLiveTab(
    String sessionId,
    String tabId,
  ) async {
    final state = _requireId(sessionId);
    await tabs(
      BrowserSession(
        id: state.id,
        runId: state.runId,
        status: BrowserSessionStatus.active,
        currentUrl: state.selectedUrl ?? _fallbackUrl,
        createdAt: state.createdAt,
        updatedAt: _now().toUtc(),
      ),
      action: 'switch',
      tabId: tabId,
    );
    return currentLiveTabSelection(sessionId) ?? (throw _unavailable);
  }

  @override
  Future<Map<String, Object?>> pendingTabDialog(
    BrowserSession session,
    String tabId,
  ) async {
    final result = await _request(_require(session), 'dialogState', {
      'tab_id': tabId,
    });
    if (result is! Map) throw _unavailable;
    return result.cast<String, Object?>();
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
    final result = await _request(_require(session), 'answerDialog', {
      'tab_id': tabId,
      'page_id': pageId,
      'dialog_id': dialogId,
      'accept': accept,
      'promptText': ?promptText,
    });
    return result is Map && result['answered'] == true;
  }

  @override
  Widget? buildLiveView(String sessionId) => null;

  /// Enables preview capture for a visible Linux panel.
  Future<void> attachLive(String sessionId) async {
    await _request(_requireId(sessionId), 'live_attach');
  }

  /// Stops all preview capture for a hidden Linux panel.
  Future<void> detachLive(String sessionId) async {
    final state = _sessions[sessionId];
    if (state != null && !state.closed) {
      await _request(state, 'live_detach');
    }
  }

  @override
  Future<Uint8List?> captureLiveThumbnail(
    String sessionId, {
    bool force = false,
  }) async {
    final state = _sessions[sessionId];
    if (state == null || state.closed) return null;
    final raw = await _request(state, force ? 'action_frame' : 'live_frame');
    if (raw is! String) return null;
    final bytes = base64Decode(raw);
    return bytes.length <= 60 * 1024 ? bytes : null;
  }

  _Session _requireId(String sessionId) {
    final state = _sessions[sessionId];
    if (state == null || state.closed) throw _missing;
    return state;
  }

  /// Sends user input only while service takeover is active.
  Future<void> userInput(
    String sessionId,
    String method,
    Map<String, Object?> params,
  ) async {
    await _request(_requireId(sessionId), method, params);
  }

  /// Returns finished files from the helper's private download area.
  @override
  Future<List<BrowserDownloadCandidate>> takeDownloads(String sessionId) async {
    final raw = await _request(_requireId(sessionId), 'take_downloads');
    if (raw is! List) return const [];
    return [
      for (final entry in raw)
        if (entry is Map &&
            entry['path'] is String &&
            entry['name'] is String &&
            entry['bytes'] is int)
          BrowserDownloadCandidate(
            path: entry['path'] as String,
            name: entry['name'] as String,
            bytes: entry['bytes'] as int,
            mimeType: entry['mimeType'] is String
                ? entry['mimeType'] as String
                : null,
          ),
    ];
  }

  @override
  Future<void> acknowledgeDownload(String sessionId, String path) async {
    await _request(_requireId(sessionId), 'ack_download', {'path': path});
  }

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    if (_disposed) throw const BrowserSessionException.cancelled();
    if (_profileResetting || _profileWipeOwner != null) throw _busy;
    final existing = _sessions[sessionId];
    if (existing != null && (existing.runId != runId || existing.closed)) {
      throw _missing;
    }
    if (_pendingStarts.containsKey(sessionId) || existing?.opening == true) {
      throw _busy;
    }
    _PendingStart? start;
    if (existing == null) {
      if (_ownedSessionCount >= _maxOwnedSessions ||
          _nativeOwners.length >= _maxOwnedSessions) {
        throw _busy;
      }
      final owner = _LinuxNativeOwner(this, sessionId)..starting = true;
      _nativeOwners.add(owner);
      start = _PendingStart(owner);
      _pendingStarts[sessionId] = start;
    }
    _Session? state = existing;
    try {
      final persistent = existing?.persistent ?? await _persistentSignIn();
      _requireStart(start);
      if (existing == null && persistent && _profileOwner != null) {
        throw _busy;
      }
      state ??= _create(sessionId, runId, persistent);
      state.opening = true;
      final reason = await _authorize(state, url.toString(), navigation: false);
      if (reason != null) {
        if (existing == null) await _closeFailedStart(state);
        return BrowserNavigationResult.failed(
          sessionId: sessionId,
          status: BrowserNavigationStatus.blocked,
          errorType: reason,
        );
      }
      _requireStart(start);
      if (state.closed) throw const BrowserSessionException.cancelled();
      // Containment/setup admission must precede destructive profile work.
      if (state.channel case final PlaywrightPreparedChannel prepared) {
        await prepared.prepare();
      }
      _requireStart(start);
      if (state.closed) throw const BrowserSessionException.cancelled();
      if (existing == null && !persistent && _profileOwner == null) {
        if (_profileResetting || _profileWipeOwner != null) throw _busy;
        final wipeOwner = Object();
        _profileResetting = true;
        _profileWipeOwner = wipeOwner;
        try {
          final profile = Directory(await _profilePath());
          _requireStart(start);
          final exists = await profile.exists();
          _requireStart(start);
          if (state.closed) throw const BrowserSessionException.cancelled();
          if (exists) await profile.delete(recursive: true);
        } finally {
          _profileResetting = false;
          if (identical(_profileWipeOwner, wipeOwner)) _profileWipeOwner = null;
        }
      }
      _requireStart(start);
      if (state.closed) throw const BrowserSessionException.cancelled();
      state.admittedHost = url.host.toLowerCase();
      final result = await _navigation(state, 'navigate', {
        'url': url.toString(),
      });
      if (existing == null &&
          result.status != BrowserNavigationStatus.completed) {
        await _closeFailedStart(state);
      }
      return result;
    } catch (error, stack) {
      if (existing == null && state != null) {
        try {
          // This exact close does not join the start that is currently unwinding.
          await _closeState(state);
        } catch (cleanupError) {
          _reportCleanup(cleanupError); // Retained state remains close-only.
        }
      }
      Error.throwWithStackTrace(error, stack);
    } finally {
      state?.opening = false;
      if (start != null) {
        if (identical(_pendingStarts[sessionId], start)) {
          _pendingStarts.remove(sessionId);
        }
        start.owner.starting = false;
        if (state == null || start.owner.resourceClosed) {
          _releaseOwner(start.owner);
        }
        start.settled.complete();
      }
    }
  }

  static void _releaseOwner(_LinuxNativeOwner owner) {
    if (owner.starting) return;
    _nativeOwners.remove(owner);
    if (identical(_profileOwner, owner)) _profileOwner = null;
    owner.retiredCleanup = null;
  }

  Future<void> _recoverRetiredOwners() async {
    final retired = _nativeOwners
        .where(
          (owner) =>
              !identical(owner.engine, this) && owner.retiredCleanup != null,
        )
        .toList();
    await Future.wait(retired.map((owner) => owner.recover()));
  }

  int get _ownedSessionCount => {
    ..._sessions.keys,
    ..._pendingStarts.keys,
    ..._closingSessions.keys,
  }.length;

  void _requireStart(_PendingStart? start) {
    if (_disposed || start?.cancelled == true) {
      throw const BrowserSessionException.cancelled();
    }
  }

  static void _reportCleanup(Object error) {
    AppLogger.instance.event(
      LogEvents.agentBrowserSessionCleanupDegraded,
      fields: {'failureType': LogValue.errorType(error)},
    );
  }

  Future<void> _closeFailedStart(_Session state) async {
    try {
      await _closeState(state);
    } catch (error) {
      // Preserve the original blocked/failed navigation result. This exact
      // closed state still owns retryable cleanup; it never regains actions.
      _reportCleanup(error);
    }
  }

  _Session _create(String id, int runId, bool persistent) {
    if (_disposed) throw const BrowserSessionException.cancelled();
    if (_profileResetting ||
        _profileWipeOwner != null ||
        (!_pendingStarts.containsKey(id) &&
            _ownedSessionCount >= _maxOwnedSessions)) {
      throw _busy;
    }
    final admitted = _pendingStarts[id]?.owner;
    if (admitted == null && _nativeOwners.length >= _maxOwnedSessions) {
      throw _busy;
    }
    if (persistent && _profileOwner != null) throw _busy;
    final owner = admitted ?? _LinuxNativeOwner(this, id);
    _nativeOwners.add(owner);
    if (persistent) _profileOwner = owner;
    final state = _Session(
      owner: owner,
      id: id,
      runId: runId,
      createdAt: _now().toUtc(),
      persistent: persistent,
    );
    Future<String?> authorize(String url, {required bool navigation}) =>
        _authorize(state, url, navigation: navigation);
    try {
      state.channel =
          _channelFactory?.call(authorize) ??
          PlaywrightBrowserProcess(
            paths: _paths,
            authorize: authorize,
            ownerDirectory: _nativeOwnerDirectory,
          );
    } catch (error, stack) {
      // The production constructor allocates no native resource. An admitted
      // start still owns its callback until the outer start finally settles.
      if (admitted == null) _releaseOwner(owner);
      Error.throwWithStackTrace(error, stack);
    }
    if (state.channel is PlaywrightBrowserEventChannel) {
      state.navigationUpdates = (state.channel as PlaywrightBrowserEventChannel)
          .liveNavigations
          .listen((event) {
            if (state.closed || _liveNavigations.isClosed) return;
            final url = Uri.tryParse(event.url);
            if (url == null) return;
            state.selectedUrl = url;
            state.selectedTitle = event.title;
            _liveNavigations.add(
              BrowserLiveNavigation(
                sessionId: state.id,
                url: url,
                title: event.title,
                canGoBack: event.canGoBack,
                canGoForward: event.canGoForward,
              ),
            );
          });
    }
    _sessions[id] = state;
    if (persistent) _activeProfileSession = id;
    return state;
  }

  Future<String> _profilePath() async =>
      _profileDirectory ??
      '${(await getApplicationSupportDirectory()).path}/agent-browser-profile';

  Future<Directory> _nativeOwnerDirectory() async => Directory(
    '${Directory(await _profilePath()).parent.path}/agent-browser-native-owners',
  );

  Future<String?> _authorize(
    _Session state,
    String raw, {
    required bool navigation,
  }) async {
    if (state.closed || _disposed) return 'blocked_url_host';
    // WebSocket interception is an additional best-effort guard. Its URL
    // receives the same public-host checks as HTTP subresources.
    final parsed = Uri.tryParse(raw);
    final url = switch (parsed?.scheme) {
      'ws' => parsed!.replace(scheme: 'http').toString(),
      'wss' => parsed!.replace(scheme: 'https').toString(),
      _ => raw,
    };
    final validation = (_testUrlPolicy ?? BrowserUrlPolicy.validate)(url);
    if (!validation.allowed) return validation.errorType ?? 'invalid_url';
    final host = validation.navigationUri!.host.toLowerCase();
    if (_testUrlPolicy != null) {
      return state.closed || _disposed ? 'blocked_url_host' : null;
    }
    try {
      await resolvePublicBrowserHost(host, lookup: _hostLookup);
      // log-hygiene: ignore The returned policy denial is surfaced as a blocked navigation result.
    } on BrowserHostResolutionException {
      return 'blocked_url_host';
    }
    return state.closed || _disposed ? 'blocked_url_host' : null;
  }

  Future<Object?> _request(
    _Session state,
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    if (state.closed) throw const BrowserSessionException.cancelled();
    final prior = state.requestTail;
    final done = Completer<void>();
    state.requestTail = done.future;
    await prior;
    if (state.closed) {
      done.complete();
      throw const BrowserSessionException.cancelled();
    }
    state.busy = true;
    try {
      await (state.initializing ??= _initialize(state));
      if (state.closed) throw const BrowserSessionException.cancelled();
      final result = await state.channel.request(method, params);
      if (result is Map) {
        final tabId = result['active_tab_id'];
        if (tabId is String && tabId != state.tabFacts['active_tab_id']) {
          state.selectionIdentity = Object();
        }
        for (final key in [
          'active_tab_id',
          'tab_id',
          'tab_count',
          'platform_limits',
        ]) {
          if (result.containsKey(key)) state.tabFacts[key] = result[key];
        }
        final rows = result['tabs'];
        if (rows is List) {
          state.tabFacts['tab_count'] = rows.length;
          for (final row in rows) {
            if (row is Map && row['active'] == true) {
              state.selectedUrl = Uri.tryParse(row['url']?.toString() ?? '');
              state.selectedTitle = row['title'] as String?;
            }
          }
        }
        if (result['url'] is String) {
          state.selectedUrl = Uri.tryParse(result['url'] as String);
        }
        if (result['title'] is String) {
          state.selectedTitle = result['title'] as String;
        }
      }
      return result;
    } finally {
      state.busy = false;
      done.complete();
    }
  }

  Future<void> _initialize(_Session state) async {
    final bridge = BrowserPageBridgeScript(
      contentWorld: ContentWorld.world(name: 'unboundAgent'),
    );
    final agent = BrowserPageAgentScript(
      contentWorld: ContentWorld.world(name: 'unboundAgent'),
    );
    if (state.channel case final PlaywrightPreparedChannel prepared) {
      await prepared.prepare();
    }
    final profile = state.persistent ? await _profilePath() : null;
    if (state.closed) throw const BrowserSessionException.cancelled();
    final response = await state.channel.request('initialize', {
      'runId': state.runId,
      'sessionId': state.id,
      'browserExecutable': _paths.chromium,
      'bridgeName': bridge.bridgeName,
      'bridgeSource': bridge.initializerSource,
      'agentName': agent.bridgeName,
      'agentSource': agent.initializerSource,
      'width': 1280,
      'height': 900,
      'persistent': state.persistent,
      'profileDir': ?profile,
    });
    if (response is! Map || response['ready'] != true) throw _unavailable;
  }

  Future<BrowserNavigationResult> _navigation(
    _Session state,
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    try {
      final response = await _request(state, method, params);
      if (response is! Map || response['url'] is! String) throw _unavailable;
      final validation = (_testUrlPolicy ?? BrowserUrlPolicy.validate)(
        response['url'] as String,
      );
      if (!validation.allowed) throw _unavailable;
      return BrowserNavigationResult.completed(
        session: BrowserSession(
          id: state.id,
          runId: state.runId,
          status: BrowserSessionStatus.active,
          createdAt: state.createdAt,
          updatedAt: _now().toUtc(),
          currentUrl: validation.navigationUri,
          canGoBack: response['hasBack'] == true,
          canGoForward: response['hasForward'] == true,
          screenshotSupported: true,
        ),
      );
      // log-hygiene: ignore The typed navigation failure is returned to the service and user.
    } on BrowserSessionException catch (error) {
      return BrowserNavigationResult.failed(
        sessionId: state.id,
        status: error.status,
        errorType: error.errorType,
      );
    }
  }

  @override
  Future<BrowserNavigationResult> goBack(BrowserSession session) =>
      session.canGoBack
      ? _navigation(_require(session), 'back')
      : Future.value(_failed(session, 'history_unavailable'));

  @override
  Future<BrowserNavigationResult> goForward(BrowserSession session) =>
      session.canGoForward
      ? _navigation(_require(session), 'forward')
      : Future.value(_failed(session, 'history_unavailable'));

  @override
  Future<BrowserNavigationResult> reload(BrowserSession session) =>
      _navigation(_require(session), 'reload');

  @override
  String inputTransport(String sessionId) => 'native';

  @override
  Future<Map<String, Object?>> coordinateTarget(
    BrowserSession session, {
    required String doc,
    required double x,
    required double y,
  }) async {
    final raw = await _request(_require(session), 'axCoordinate', {
      'doc': doc,
      'x': x,
      'y': y,
    });
    if (raw is! Map) return {'code': 'NEEDS_USER'};
    return Map<String, Object?>.from(raw);
  }

  /// Optional native facts over the owning Playwright CDP session.
  Future<BrowserCdpObservationResult> cdpObservations(
    BrowserSession session,
    BrowserAxSnapshot snapshot,
  ) async {
    final state = _require(session);
    Future<Object?> request(String method, Map<String, Object?> args) =>
        bounded<Object?>(
          _request(state, method, {'doc': snapshot.doc, ...args}),
          within: const Duration(seconds: 3),
          onTimeout: LogEvents.performanceBoundedOperationFailed,
        );
    final reader = BrowserCdpObservations(
      transport: (method, args) =>
          request('axObservationCdp', {'method': method, 'args': args}),
      isCurrent: () => !state.closed && identical(_sessions[state.id], state),
      sanitizeObservationText: (texts) async {
        final result = await request('axSanitize', {'texts': texts});
        if (result is! Map || result['texts'] is! List) {
          throw const FormatException('CDP labels unavailable');
        }
        return (result['texts'] as List).cast<String>();
      },
    );
    return reader.readPage(
      snapshot: snapshot,
      resolveBackendNode: (ref) async {
        final result = await request('axObservationTarget', {'ref': ref});
        return result is Map ? result['backendNodeId'] as int? : null;
      },
    );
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
  Future<BrowserAxSnapshot> snapshot(
    BrowserSession session, {
    int? sinceRev,
    String? scopeRef,
    bool interactiveOnly = false,
    int maxChars = 12000,
    int offset = 0,
    Map<String, Object?>? continuation,
  }) async => BrowserAxSnapshot.parse(
    await _request(_require(session), 'axSnapshot', {
      'since': ?sinceRev,
      'scope_ref': ?scopeRef,
      'interactive_only': interactiveOnly,
      'max_chars': maxChars,
      'offset': offset,
      'continuation': ?continuation,
    }),
    sessionId: session.id,
    classifyField: classifyBrowserFormField,
  );

  @override
  Future<List<Map<String, Object?>>> getImages(BrowserSession session) async =>
      parseBrowserImages(await _request(_require(session), 'getImages'));

  @override
  Future<Map<String, Object?>> console(
    BrowserSession session, {
    bool clear = false,
  }) async {
    final raw = await _request(_require(session), 'console', {'clear': clear});
    if (raw is! Map) throw _unavailable;
    final messages = <Map<String, String>>[];
    final errors = <Map<String, String>>[];
    for (final item
        in (raw['console_messages'] is List
            ? raw['console_messages'] as List
            : const [])) {
      if (messages.length >= 100) break;
      if (item is Map && item['text'] is String) {
        final type = item['type'] is String ? item['type'] as String : 'log';
        messages.add({
          'type': type.substring(0, type.length.clamp(0, 20)),
          'text': redactBrowserConsoleText(item['text'] as String),
        });
      }
    }
    for (final item
        in (raw['js_errors'] is List ? raw['js_errors'] as List : const [])) {
      if (errors.length >= 100) break;
      if (item is Map && item['message'] is String) {
        errors.add({
          'message': redactBrowserConsoleText(item['message'] as String),
          'source': 'exception',
        });
      }
    }
    return {
      'console_messages': messages,
      'js_errors': errors,
      'total_messages': messages.length,
      'total_errors': errors.length,
    };
  }

  @override
  Future<List<BrowserAnnotationBox>> annotations(
    BrowserSession session,
  ) async => parseBrowserAnnotationBoxes(
    await _request(_require(session), 'annotations'),
  );

  @override
  String? uploadLimit(String sessionId) => null;

  @override
  Future<Map<String, Object?>> inspectUpload(
    BrowserSession session, {
    required String doc,
    required String ref,
  }) async {
    final raw = await _request(_require(session), 'axUploadInspect', {
      'doc': doc,
      'ref': ref,
    });
    if (raw is! Map) {
      throw const BrowserUploadException(AppErrorCode.browserUploadChanged);
    }
    return {...Map<String, Object?>.from(raw), 'ref': ref};
  }

  @override
  Future<Map<String, Object?>> assignUpload(
    BrowserSession session, {
    required BrowserUploadPermit permit,
  }) async {
    final target = permit.target;
    final file = permit.file;
    final state = _require(session);
    final rawPermit = await _request(state, 'axUploadPermit', {
      'run': session.runId,
      'target': target,
      'file': file.metadata,
    });
    if (rawPermit is! Map || rawPermit['permit'] is! String) {
      throw const BrowserUploadException(AppErrorCode.browserUploadChanged);
    }
    for (var offset = 0; offset < file.bytes.length; offset += 65536) {
      await _request(state, 'axUploadChunk', {
        'run': session.runId,
        'permit': rawPermit['permit'],
        'offset': offset,
        'bytes': base64Encode(
          file.bytes.sublist(
            offset,
            (offset + 65536).clamp(0, file.bytes.length),
          ),
        ),
      });
    }
    final raw = await _request(state, 'axUpload', {
      'run': session.runId,
      'permit': rawPermit['permit'],
      'file': file.metadata,
    });
    if (raw is! Map) {
      throw const BrowserUploadException(AppErrorCode.browserUploadChanged);
    }
    return Map<String, Object?>.from(raw);
  }

  @override
  Future<BrowserActionOutcome> act(
    BrowserSession session,
    BrowserActionRequest request,
  ) async {
    final raw = await _request(_require(session), 'axAct', request.toJson());
    return BrowserTabActionOutcome(
      BrowserActionOutcome.parse(raw),
      raw is Map ? Map<String, Object?>.from(raw) : const {},
    );
  }

  @override
  Future<BrowserEffectClassification> classifyEffect(
    BrowserSession session,
    String ref,
    String action, {
    String? key,
  }) async => BrowserEffectClassification.parse(
    await _request(_require(session), 'axClassify', {
      'ref': ref,
      'action': action,
      'key': ?key,
    }),
  );

  @override
  Future<Map<String, Object?>> extract(
    BrowserSession session, {
    String? scopeRef,
    int maxChars = 20000,
  }) async {
    final raw = await _request(_require(session), 'axExtract', {
      'scope_ref': ?scopeRef,
      'format': 'markdown',
      'max_chars': maxChars,
    });
    if (raw is! Map) throw _unavailable;
    return raw.map((key, value) => MapEntry(key.toString(), value));
  }

  @override
  Future<Map<String, Object?>> waitFor(
    BrowserSession session, {
    String? text,
    String? goneRef,
    String? urlContains,
    int timeoutMs = 5000,
  }) async {
    final raw = await _request(_require(session), 'axWait', {
      'text': ?text,
      'gone_ref': ?goneRef,
      'url_contains': ?urlContains,
      'timeout_ms': timeoutMs,
    });
    if (raw is! Map) throw _unavailable;
    return raw.map((key, value) => MapEntry(key.toString(), value));
  }

  @override
  Future<BrowserImageBytes?> screenshotBytes(
    BrowserSession session, {
    int maxWidth = 1280,
  }) async {
    final raw = await _request(_require(session), 'screenshot');
    if (raw is! String) return null;
    final bytes = base64Decode(raw);
    if (bytes.isEmpty || bytes.length > 8 * 1024 * 1024) return null;
    final snap = await snapshot(session, interactiveOnly: true, maxChars: 200);
    return BrowserImageBytes(
      bytes: bytes,
      mimeType: 'image/jpeg',
      viewport: snap.viewport,
    );
  }

  @override
  Future<Map<String, Object?>> pendingDialog(BrowserSession session) async {
    final raw = await _request(_require(session), 'dialogState');
    if (raw is! Map) throw _unavailable;
    return raw.map((key, value) => MapEntry(key.toString(), value));
  }

  @override
  Future<bool> answerDialog(
    BrowserSession session, {
    required bool accept,
    String? promptText,
  }) async {
    final pending = await pendingDialog(session);
    if (pending['pending'] != true) return false;
    return answerTabDialog(
      session,
      tabId: pending['tab_id'] as String,
      pageId: pending['page_id'] as String,
      dialogId: pending['dialog_id'] as String,
      accept: accept,
      promptText: promptText,
    );
  }

  @override
  Future<BrowserPageSnapshot> inspect(
    BrowserSession session, {
    required int maxTextChars,
  }) async => parseBrowserPageSnapshot(
    payload: await _request(_require(session), 'inspect', {
      'maxTextChars': maxTextChars,
      'maxElements': 200,
    }),
    sessionId: session.id,
    fallbackUrl: session.currentUrl ?? _fallbackUrl,
    capturedAt: _now().toUtc(),
  );

  @override
  Future<BrowserFormInspection> inspectForms(
    BrowserSession session, {
    required int maxFields,
  }) async => parseBrowserFormInspection(
    payload: await _request(_require(session), 'forms', {
      'maxFields': maxFields,
    }),
    sessionId: session.id,
    fallbackUrl: session.currentUrl ?? _fallbackUrl,
    capturedAt: _now().toUtc(),
  );

  Future<BrowserSubmitInspection?> inspectSubmit(
    BrowserSession session,
    String elementId,
  ) async {
    final raw = await _request(_require(session), 'submitPayload', {
      'elementId': elementId,
    });
    if (raw is! String || raw.length > 256 * 1024) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
      // log-hygiene: ignore null blocks approval as browser_submit_payload_unverifiable
    } on FormatException {
      return null;
    }
    if (decoded is! Map ||
        decoded['ok'] != true ||
        decoded['url'] is! String ||
        decoded['method'] != 'post' ||
        decoded['fields'] is! List ||
        decoded['sensitive'] is! List) {
      return null;
    }
    final url = (_testUrlPolicy ?? BrowserUrlPolicy.validate)(
      decoded['url'] as String,
    );
    if (!url.allowed) return null;
    final fields = <List<String>>[];
    for (final pair in decoded['fields'] as List) {
      if (pair is! List ||
          pair.length != 2 ||
          pair[0] is! String ||
          pair[1] is! String) {
        return null;
      }
      fields.add([pair[0] as String, pair[1] as String]);
    }
    final sensitive = decoded['sensitive'] as List;
    if (sensitive.any((value) => value is! String)) return null;
    return BrowserSubmitInspection(
      url: decoded['url'] as String,
      method: 'post',
      enctype: decoded['enctype'] as String,
      fields: fields,
      sensitiveNames: sensitive.cast<String>().toSet(),
    );
  }

  @override
  Future<BrowserScreenshot?> screenshot(BrowserSession session) async {
    final payload = await _request(_require(session), 'screenshot');
    if (payload is! String || payload.isEmpty) return null;
    try {
      final bytes = base64Decode(payload);
      if (bytes.isEmpty || bytes.length > 8 * 1024 * 1024) return null;
      return BrowserScreenshot(
        mimeType: 'image/jpeg',
        byteCount: bytes.length,
        capturedAt: _now().toUtc(),
      );
    } on FormatException {
      throw _unavailable;
    }
  }

  @override
  Future<BrowserNavigationResult> click(
    BrowserSession session, {
    required String elementId,
  }) => _navigation(_require(session), 'activate', {'elementId': elementId});

  @override
  Future<BrowserNavigationResult> followLink(
    BrowserSession session, {
    required String elementId,
  }) async {
    final state = _require(session);
    final href = parseBrowserScriptLinkHref(
      await _request(state, 'linkHref', {'elementId': elementId}),
    );
    if (href == null) return _failed(session, 'link_not_found');
    final reason = await _authorize(state, href, navigation: true);
    if (reason != null) {
      return BrowserNavigationResult.failed(
        sessionId: session.id,
        status: BrowserNavigationStatus.blocked,
        errorType: reason,
      );
    }
    return _navigation(state, 'navigate', {'url': href});
  }

  @override
  Future<BrowserNavigationResult> applyFillDraft(
    BrowserSession session,
    BrowserActionDraft draft,
  ) async {
    if (draft.fieldValues.isEmpty) {
      return _failed(session, 'invalid_field_values');
    }
    for (final id in draft.fieldValues.keys) {
      if (draft.fieldSensitivity[id]?.blocksAgentProvidedValue == true) {
        return _failed(session, 'blocked_field_value');
      }
    }
    final filled = parseBrowserScriptFillResult(
      await _request(_require(session), 'fill', {'values': draft.fieldValues}),
    );
    return filled.appliedCount > 0
        ? BrowserNavigationResult.completed(
            session: session.copyWith(updatedAt: _now().toUtc()),
          )
        : _failed(session, 'fill_failed');
  }

  @override
  Future<BrowserNavigationResult> executeSubmitDraft(
    BrowserSession session,
    BrowserActionDraft draft,
  ) async => BrowserNavigationResult.failed(
    sessionId: session.id,
    status: BrowserNavigationStatus.blocked,
    errorType: 'browser_submit_payload_unverifiable',
  );

  Future<BrowserNavigationResult> executeApprovedSubmitDraft(
    BrowserSession session,
    BrowserActionDraft draft,
    BrowserApprovedSubmit approved,
  ) {
    final id = draft.targetElementId;
    return id == null || id.isEmpty
        ? Future.value(_failed(session, 'invalid_element_id'))
        : _navigation(_require(session), 'activate', {
            'elementId': id,
            'approvedSubmit': {
              'url': approved.url,
              'method': approved.method,
              'enctype': approved.enctype,
              'digest': approved.digest,
            },
          });
  }

  _Session _require(BrowserSession session) {
    final state = _sessions[session.id];
    if (state == null || state.runId != session.runId || state.closed) {
      throw _missing;
    }
    if (state.opening) throw _busy;
    return state;
  }

  @override
  Future<void> closeSession(String sessionId) {
    final joining = _closingSessions[sessionId];
    if (joining != null) return joining;
    final start = _pendingStarts[sessionId];
    start?.cancelled = true;
    final state = _sessions[sessionId];
    state?.closed = true; // Revoke action/read authority before any await.
    late final Future<void> owned;
    owned =
        (() async {
          Object? failure;
          StackTrace? stack;
          try {
            if (state != null) await _closeState(state);
          } catch (error, trace) {
            failure = error;
            stack = trace;
          }
          // Joining held preferences/DNS/profile/init keeps admission ownership
          // until all original callbacks have settled; it is never an age receipt.
          if (start != null) await start.settled.future;
          if (failure != null) Error.throwWithStackTrace(failure, stack!);
        })().whenComplete(() {
          _closingSessions.remove(sessionId);
        });
    _closingSessions[sessionId] = owned;
    return owned;
  }

  Future<void> _closeState(_Session state) => state.closing ??=
      (() async {
        state.closed = true;
        Object? failure;
        StackTrace? stack;
        try {
          await state.navigationUpdates?.cancel();
          state.navigationUpdates = null;
        } catch (error, trace) {
          failure = error;
          stack = trace;
          _reportCleanup(error);
        }
        try {
          if (!state.channelClosed) {
            await state.channel.close();
            state.channelClosed = true;
          }
        } catch (error, trace) {
          failure ??= error;
          stack ??= trace;
          _reportCleanup(error);
        }
        if (failure != null) {
          state.owner.retiredCleanup = () => closeSession(state.id);
          Error.throwWithStackTrace(failure, stack!);
        }
        state.owner.resourceClosed = true;
        _releaseOwner(state.owner);
        if (identical(_sessions[state.id], state)) _sessions.remove(state.id);
        if (_activeProfileSession == state.id) _activeProfileSession = null;
      })().whenComplete(() {
        state.closing = null;
      });

  Future<void> _closeAllOwned() async {
    final ids = {
      ..._pendingStarts.keys,
      ..._sessions.keys,
      ..._closingSessions.keys,
    };
    for (final start in _pendingStarts.values) {
      start.cancelled = true;
    }
    for (final state in _sessions.values) {
      state.closed = true;
    }
    await Future.wait(ids.map(closeSession));
  }

  /// Removes the private Chromium profile after every owning start/close joins.
  @override
  Future<void> forgetAllData() async {
    if (_profileResetting || _profileWipeOwner != null) throw _busy;
    final wipeOwner = Object();
    _profileResetting = true;
    _profileWipeOwner = wipeOwner;
    try {
      await _closeAllOwned();
      await _recoverRetiredOwners();
      // Trusted recovery may close only retired owners. Another facade's
      // active native/profile session is never delegated or wiped here.
      if (_nativeOwners.isNotEmpty) throw _busy;
      if (_channelFactory == null) {
        await PlaywrightBrowserProcess.recoverRetiredOwners(
          await _nativeOwnerDirectory(),
        );
      }
      final directory = Directory(await _profilePath());
      if (await directory.exists()) await directory.delete(recursive: true);
    } finally {
      _profileResetting = false;
      if (identical(_profileWipeOwner, wipeOwner)) _profileWipeOwner = null;
    }
  }

  Future<T> _withProfile<T>(Future<T> Function(_Session state) body) async {
    if (_profileResetting || _profileWipeOwner != null) throw _busy;
    final active = _activeProfileSession == null
        ? null
        : _sessions[_activeProfileSession];
    if (active != null) return body(active);
    const id = 'browser-profile-inspection';
    final state = _create(id, -1, true);
    try {
      return await body(state);
    } finally {
      await closeSession(id);
    }
  }

  @override
  Future<Set<String>> cookieDomains(Iterable<String> visitedHosts) async {
    final raw = await _withProfile((state) => _request(state, 'cookies'));
    if (raw is! List) return const {};
    return raw
        .whereType<String>()
        .map((domain) => domain.replaceFirst(RegExp(r'^\.'), '').toLowerCase())
        .toSet();
  }

  @override
  Future<void> forgetSiteCookies(
    String domain,
    Iterable<String> visitedHosts,
  ) async {
    await _withProfile(
      (state) => _request(state, 'forget_site', {'domain': domain}),
    );
  }

  Future<void> dispose() async {
    _disposed = true;
    try {
      await _closeAllOwned();
      await _recoverRetiredOwners();
    } finally {
      if (!_liveNavigations.isClosed) await _liveNavigations.close();
    }
  }

  static BrowserNavigationResult _failed(BrowserSession session, String code) =>
      BrowserNavigationResult.failed(
        sessionId: session.id,
        status: BrowserNavigationStatus.failed,
        errorType: code,
        url: session.currentUrl,
      );
  static final _fallbackUrl = Uri.parse('http://invalid.invalid/');
  static const _busy = BrowserSessionException(
    status: BrowserNavigationStatus.failed,
    errorType: 'browser_session_busy',
  );
  static const _missing = BrowserSessionException(
    status: BrowserNavigationStatus.failed,
    errorType: 'browser_session_not_found',
  );
  static const _unavailable = BrowserSessionException(
    status: BrowserNavigationStatus.failed,
    errorType: 'browser_engine_unavailable',
  );
}

class _Session {
  _Session({
    required this.owner,
    required this.id,
    required this.runId,
    required this.createdAt,
    required this.persistent,
  });
  final _LinuxNativeOwner owner;
  final String id;
  final int runId;
  final DateTime createdAt;
  final bool persistent;
  late final PlaywrightBrowserChannel channel;
  Future<void>? initializing;
  Future<void>? closing;
  final tabFacts = <String, Object?>{};
  Object selectionIdentity = Object();
  Uri? selectedUrl;
  String? selectedTitle;
  bool channelClosed = false;
  String? admittedHost;
  bool closed = false;
  bool busy = false;
  bool opening = false;
  Future<void> requestTail = Future.value();
  StreamSubscription<PlaywrightLiveNavigation>? navigationUpdates;
}

class _PendingStart {
  _PendingStart(this.owner);
  final _LinuxNativeOwner owner;
  final settled = Completer<void>();
  bool cancelled = false;
}

// Process-static physical ownership is independent of a Riverpod facade.
// These callbacks expose trusted close recovery only, never page actions.
class _LinuxNativeOwner {
  _LinuxNativeOwner(this.engine, this.sessionId);
  final PlaywrightBrowserSessionEngine engine;
  final String sessionId;
  bool starting = false;
  bool resourceClosed = false;
  Future<void> Function()? retiredCleanup;
  Future<void>? _recovering;

  Future<void> recover() {
    final joining = _recovering;
    if (joining != null) return joining;
    final cleanup = retiredCleanup;
    if (cleanup == null) return Future<void>.value();
    late final Future<void> owned;
    owned = Future<void>.sync(cleanup).whenComplete(() {
      if (identical(_recovering, owned)) _recovering = null;
    });
    _recovering = owned;
    return owned;
  }
}
