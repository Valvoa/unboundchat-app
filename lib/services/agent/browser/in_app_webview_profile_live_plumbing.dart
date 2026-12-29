part of 'in_app_webview_browser_session_engine.dart';

// Cookie profiles, downloads, and the attached native view share WebView state.
mixin _WebViewProfileLivePlumbing
    implements
        BrowserProfileSessionEngine,
        BrowserDownloadSessionEngine,
        BrowserLiveSessionEngine {
  TargetPlatform get _platform;
  Map<String, _EngineSession> get _sessions;
  Future<List<Cookie>> Function(String host)? get _cookiesForHost;
  Future<void> Function(String domain)? get _forgetSite;
  Future<void> Function()? get _clearCookies;
  Future<bool> Function() get _persistentSignIn;
  Future<void> Function()? get _clearAppleWebsiteData;
  Future<List<WebsiteDataRecord>> Function()? get _fetchAppleWebsiteData;
  Future<void> Function(List<WebsiteDataRecord>)? get _removeAppleWebsiteData;
  Future<void> Function(String domain)? get _deleteAppleSiteCookies;
  Future<List<Cookie>> Function(Uri url)? get _downloadCookiesForUrl;
  Dio Function()? get _downloadClientFactory;
  Future<Directory> Function(String sessionId)?
  get _downloadDirectoryForTesting;
  Future<WebViewEnvironment>? get _windowsEnvironment;
  set _windowsEnvironment(Future<WebViewEnvironment>? value);
  Future<void> dispose();
  Future<void> closeAllSessions();
  set _profileResetting(bool value);
  Future<String?> navigationBlockError(Uri url, {required bool isMainFrame});
  _EngineSession _requireSession(String sessionId);
  _EngineSession? _rootLiveSession(String sessionId);

  final _liveTabBindings =
      <
        String,
        ({
          _EngineSession root,
          _EngineSession tab,
          Object identity,
          BrowserLiveTabOwner owner,
        })
      >{};

  /// Phase B maps a public tab ID to this already guarded native session.
  /// Root and child must share the exact run; takeover keeps the root ID.
  void activateLiveTab(
    String sessionId,
    String tabSessionId, {
    required BrowserLiveTabOwner tabs,
  }) {
    final root = _rootLiveSession(sessionId);
    if (root == null) throw const BrowserSessionException.cancelled();
    final tab = _requireSession(tabSessionId);
    if (root.retired ||
        tab.retired ||
        root.runId != tab.runId ||
        tabs.runId != root.runId ||
        tabs.sessionId != sessionId ||
        !tabs.ownsLivePage(tab)) {
      throw const BrowserSessionException.cancelled();
    }
    _liveTabBindings[sessionId] = (
      root: root,
      tab: tab,
      identity: Object(),
      owner: tabs,
    );
  }

  /// Each selection has a fresh token so late frames cannot cross a switch.
  Object? activeLiveTabIdentity(String sessionId) {
    final state = _liveSession(sessionId);
    return state == null
        ? null
        : _liveTabBindings[sessionId]?.identity ?? state;
  }

  /// Called when the owning run/session has actually retired.
  void clearLiveTab(String sessionId) => _liveTabBindings.remove(sessionId);

  _EngineSession? _liveSession(String sessionId) {
    final root = _rootLiveSession(sessionId);
    if (root == null || root.retired) {
      _liveTabBindings.remove(sessionId);
      return null;
    }
    final binding = _liveTabBindings[sessionId];
    if (binding == null) return root;
    if (!identical(binding.root, root) ||
        binding.tab.retired ||
        !binding.owner.ownsLivePage(binding.tab) ||
        !identical(_sessions[binding.tab.sessionId], binding.tab)) {
      _liveTabBindings.remove(sessionId);
      return root;
    }
    return binding.tab;
  }

  Future<Directory> _windowsProfileDirectory() async => Directory(
    '${(await getApplicationSupportDirectory()).path}/agent-browser-profile',
  );

  Future<WebViewEnvironment> _getWindowsEnvironment() =>
      _windowsEnvironment ??= () async {
        final folder = await _windowsProfileDirectory();
        return WebViewEnvironment.create(
          settings: WebViewEnvironmentSettings(userDataFolder: folder.path),
        );
      }();

  /// Clears the dedicated browser profile after closing its WebViews.
  @override
  Future<void> forgetAllData() async {
    _profileResetting = true;
    try {
      await closeAllSessions();
      if (_platform == TargetPlatform.android) {
        await (_clearCookies?.call() ??
            CookieManager.instance().deleteAllCookies());
        await WebStorageManager.instance().deleteAllData();
        await InAppWebViewController.clearAllCache();
      } else if (_isApple(_platform)) {
        await (_clearCookies?.call() ??
            CookieManager.instance().deleteAllCookies());
        await (_clearAppleWebsiteData?.call() ??
            WebStorageManager.instance().removeDataModifiedSince(
              dataTypes: WebsiteDataType.ALL,
              date: DateTime.fromMillisecondsSinceEpoch(0),
            ));
      } else if (_platform == TargetPlatform.windows) {
        await _wipeWindowsProfile();
      }
    } finally {
      _profileResetting = false;
    }
  }

  Future<CookieManager> _cookieManager() async => CookieManager.instance(
    webViewEnvironment: _platform == TargetPlatform.windows
        ? await _getWindowsEnvironment()
        : null,
  );

  Future<List<Cookie>> _cookies(String host) async {
    final override = _cookiesForHost;
    if (override != null) return override(host);
    return (await _cookieManager()).getCookies(url: WebUri('https://$host/'));
  }

  @override
  Future<Set<String>> cookieDomains(Iterable<String> visitedHosts) async {
    if (_isApple(_platform) && !await _persistentSignIn()) return const {};
    final domains = <String>{};
    for (final host in visitedHosts) {
      final cookies = await _cookies(host);
      if (cookies.isEmpty) continue;
      for (final cookie in cookies) {
        domains.add(
          (cookie.domain ?? host)
              .replaceFirst(RegExp(r'^\.'), '')
              .toLowerCase(),
        );
      }
    }
    return domains;
  }

  @override
  Future<void> forgetSiteCookies(
    String domain,
    Iterable<String> visitedHosts,
  ) async {
    final override = _forgetSite;
    if (override != null) return override(domain);
    if (_isApple(_platform)) {
      final deleteCookies = _deleteAppleSiteCookies;
      if (deleteCookies != null) {
        await deleteCookies(domain);
      } else {
        final manager = await _cookieManager();
        final deleted = <String>{};
        for (final cookie in await manager.getAllCookies()) {
          final cookieDomain = cookie.domain?.replaceFirst(RegExp(r'^\.'), '');
          if (cookieDomain != domain &&
              (cookieDomain == null || !cookieDomain.endsWith('.$domain'))) {
            continue;
          }
          final key = '${cookie.domain}\n${cookie.path ?? '/'}';
          if (!deleted.add(key)) continue;
          await manager.deleteCookies(
            url: WebUri('https://$domain/'),
            domain: cookie.domain,
            path: cookie.path ?? '/',
          );
        }
      }
      final records =
          await (_fetchAppleWebsiteData?.call() ??
              WebStorageManager.instance().fetchDataRecords(
                dataTypes: WebsiteDataType.ALL,
              ));
      final matching = records.where((record) {
        final name = record.displayName?.toLowerCase();
        return name == domain || (name?.endsWith('.$domain') ?? false);
      }).toList();
      if (matching.isNotEmpty) {
        await (_removeAppleWebsiteData?.call(matching) ??
            WebStorageManager.instance().removeDataFor(
              dataTypes: WebsiteDataType.ALL,
              dataRecords: matching,
            ));
      }
      return;
    }
    final manager = await _cookieManager();
    for (final host in visitedHosts) {
      if (host != domain && !host.endsWith('.$domain')) continue;
      final url = WebUri('https://$host/');
      for (final cookie in await _cookies(host)) {
        final cookieDomain = cookie.domain?.replaceFirst(RegExp(r'^\.'), '');
        if (cookieDomain != null &&
            cookieDomain != domain &&
            !cookieDomain.endsWith('.$domain')) {
          continue;
        }
        await manager.deleteCookie(
          url: url,
          name: cookie.name,
          domain: cookie.domain,
          path: cookie.path ?? '/',
        );
      }
    }
  }

  @override
  Future<List<BrowserDownloadCandidate>> takeDownloads(String sessionId) async {
    final root = _rootLiveSession(sessionId);
    if (root == null) return const [];
    final group = root.group;
    final sources = group == null
        ? [root]
        : [for (final tab in group.tabs.list()) group.tabs.pageFor(tab.id)];
    final completed = <BrowserDownloadCandidate>[];
    for (final state in sources) {
      await Future.wait(state.downloadTasks.toList());
      final failure = state.downloadFailure;
      state.downloadFailure = null;
      if (failure != null) {
        throw BrowserSessionException(
          status: BrowserNavigationStatus.failed,
          errorType: failure,
        );
      }
      for (final candidate in state.downloads) {
        group?.downloadOwners[candidate.path] = state;
        completed.add(candidate);
      }
      // The importer owns one in-flight publication batch per session via
      // _downloadImports. Keep candidates until its acknowledgement, so a
      // saver refusal or a later tab failure cannot lose retryable sources.
    }
    return completed;
  }

  @override
  Future<void> acknowledgeDownload(String sessionId, String path) async {
    final root = _rootLiveSession(sessionId);
    final state = root?.group?.downloadOwners[path] ?? _sessions[sessionId];
    // No staged debt means this path is already acknowledged (including a
    // child-tab path whose downloadOwners entry was retired). Never delete an
    // unowned path.
    if (state == null || !state.stagedDownloadPaths.containsKey(path)) return;
    final folder = await _downloadDirectory(state.sessionId);
    if (!path.startsWith('${folder.path}${Platform.pathSeparator}')) {
      throw ArgumentError.value(path, 'path');
    }
    // Acknowledgement proves publication settled. Retire the candidate before
    // source cleanup so a deletion failure cannot publish the same bytes twice;
    // stagedDownloadPaths keeps the cleanup/quota debt owned by this session.
    state.downloads.removeWhere((candidate) => candidate.path == path);
    try {
      await File(path).delete();
    } on FileSystemException catch (error) {
      // Missing staging is the desired cleanup result. All other I/O failures
      // propagate to the importer; its publication receipt prevents replay.
      if (error is! PathNotFoundException) rethrow;
    }
    root?.group?.downloadOwners.remove(path);
    // Concurrent acknowledgements may both finish deletion. Release quota once.
    final bytes = state.stagedDownloadPaths.remove(path);
    if (bytes != null) {
      state.stagedDownloadBytes -= bytes;
      state.reservedDownloadFiles--;
    }
  }

  Future<Directory> _downloadDirectory(String sessionId) async =>
      _downloadDirectoryForTesting?.call(sessionId) ??
      Directory(
        '${(await getApplicationSupportDirectory()).path}/agent-browser-downloads/$sessionId',
      );

  /// Saves a native download through the same path used in production.
  @visibleForTesting
  Future<void> saveDownloadForTesting(
    String sessionId,
    DownloadStartRequest request,
  ) => _trackDownload(_requireSession(sessionId), request);

  /// Reads download cookies from the selected browser store.
  @visibleForTesting
  Future<List<Cookie>> downloadCookiesForTesting(
    Uri url, {
    required bool persistent,
  }) => _downloadCookies(url, persistent: persistent);

  Future<List<Cookie>> _downloadCookies(
    Uri url, {
    required bool persistent,
  }) async {
    // The plugin's CookieManager reads WKWebsiteDataStore.default() even when
    // this WebView uses a non-persistent store. Never attach another profile's
    // cookies to a private-session download.
    if (_isApple(_platform) && !persistent) return const [];
    final override = _downloadCookiesForUrl;
    if (override != null) return override(url);
    return (await _cookieManager()).getCookies(url: WebUri(url.toString()));
  }

  void _requireDownloadOwner(_EngineSession state) {
    if (state.retired || !identical(_sessions[state.sessionId], state)) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.cancelled,
        errorType: 'browser_session_closed',
      );
    }
  }

  Future<void> _trackDownload(
    _EngineSession state,
    DownloadStartRequest request,
  ) {
    _requireDownloadOwner(state);
    if (state.downloadTasks.length >= 2) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_download_busy',
      );
    }
    if (state.reservedDownloadFiles >= 32) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_download_file_limit',
      );
    }
    final cleanup = _DownloadCleanup(state);
    state.reservedDownloadFiles++;
    state.downloadCleanups.add(cleanup);
    final operation = _saveDownload(state, request, cleanup);
    late Future<void> settled;
    settled = operation
        .then<void>(
          (_) {},
          onError: (Object error) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.agentBrowserObservationTimedOut
                  : LogEvents.agentBrowserObservationDegraded,
              fields: asyncFailureFields(
                error,
                source: 'in_app_webview_profile_live_plumbing',
                operation: 'track_download',
                category: 'agent',
              ),
            );

            if (!state.retired) {
              state.downloadFailure = error is BrowserSessionException
                  ? error.errorType
                  : 'browser_download_failed';
            }
          },
        )
        .whenComplete(() => state.downloadTasks.remove(settled));
    state.downloadTasks.add(settled);
    return operation;
  }

  Future<void> _saveDownload(
    _EngineSession state,
    DownloadStartRequest request,
    _DownloadCleanup cleanup,
  ) async {
    const maxBytes = 50 * 1024 * 1024;
    const maxStagedBytes = 100 * 1024 * 1024;
    Object? primaryFailure;
    StackTrace? primaryStack;
    try {
      final cancellation = CancelToken();
      state.downloadCancellations.add(cancellation);
      cleanup.cancellation = cancellation;
      final dio =
          _downloadClientFactory?.call() ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 15),
              receiveTimeout: const Duration(seconds: 20),
            ),
          );
      cleanup.dio = dio;
      ApiLoggingInterceptor.attachTo(dio);
      final deadline = Timer(const Duration(seconds: 30), () {
        cancellation.cancel('browser_download_timed_out');
        dio.close(force: true);
      });
      cleanup.deadline = deadline;
      Future<T> admitted<T>(Future<T> work) async {
        // Cancellation revokes the result, but native policy/cookie/setup I/O
        // still belongs to this session until its actual callback settles.
        late Future<void> settled;
        settled = work
            .then<void>(
              (_) {},
              onError: (Object error) {
                AppLogger.instance.event(
                  error is TimeoutException
                      ? LogEvents.agentBrowserObservationTimedOut
                      : LogEvents.agentBrowserObservationDegraded,
                  fields: asyncFailureFields(
                    error,
                    source: 'in_app_webview_profile_live_plumbing',
                    operation: 'admitted',
                    category: 'agent',
                  ),
                );

                if (state.retired || cancellation.isCancelled) {
                  AppLogger.instance.event(
                    LogEvents.agentBrowserSessionCleanupDegraded,
                    fields: {
                      'failureType': LogValue.errorType(error),
                      'phase': LogValue.token('download_setup_settlement'),
                    },
                  );
                }
              },
            )
            .whenComplete(() {
              cleanup.pendingSetup.remove(settled);
            });
        cleanup.pendingSetup.add(settled);
        final value = await Future.any<T>([
          work,
          cancellation.whenCancel.then<T>(
            (_) => throw const BrowserSessionException(
              status: BrowserNavigationStatus.cancelled,
              errorType: 'browser_download_cancelled',
            ),
          ),
        ]);
        _requireDownloadOwner(state);
        return value;
      }

      _requireDownloadOwner(state);
      if (request.contentLength > maxBytes) {
        throw const BrowserSessionException(
          status: BrowserNavigationStatus.blocked,
          errorType: 'browser_download_too_large',
        );
      }
      var url = request.url.toString();
      for (var redirects = 0; redirects <= 5; redirects++) {
        _requireDownloadOwner(state);
        final checked = BrowserUrlPolicy.validate(url);
        final uri = checked.navigationUri;
        if (!checked.allowed ||
            uri == null ||
            await admitted(navigationBlockError(uri, isMainFrame: true)) !=
                null) {
          throw const BrowserSessionException(
            status: BrowserNavigationStatus.blocked,
            errorType: 'browser_download_url_blocked',
          );
        }
        final cookies = await admitted(
          _downloadCookies(uri, persistent: state.persistent),
        );
        final http = dio.getUri<ResponseBody>(
          uri,
          cancelToken: cancellation,
          options: Options(
            responseType: ResponseType.stream,
            followRedirects: false,
            validateStatus: (status) => status != null && status < 400,
            headers: {
              if (cookies.isNotEmpty)
                'Cookie': cookies
                    .map((cookie) => '${cookie.name}=${cookie.value}')
                    .join('; '),
              if (request.userAgent != null) 'User-Agent': request.userAgent,
            },
          ),
        );
        cleanup.httpSettled = http.then<void>(
          (response) async {
            if (state.retired || cancellation.isCancelled) {
              await response.data?.stream.listen((_) {}).cancel();
            }
          },
          onError: (Object error) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.agentBrowserObservationTimedOut
                  : LogEvents.agentBrowserObservationDegraded,
              fields: asyncFailureFields(
                error,
                source: 'in_app_webview_profile_live_plumbing',
                operation: 'save_download',
                category: 'agent',
              ),
            );

            if (state.retired || cancellation.isCancelled) {
              AppLogger.instance.event(
                LogEvents.agentBrowserLiveControlFailed,
                fields: {
                  'failureType': LogValue.errorType(error),
                  'phase': LogValue.token('download_settlement'),
                },
              );
            }
          },
        );
        final response = await admitted(http);
        final body = StreamIterator(response.data!.stream);
        cleanup.body = body;
        cleanup.bodyCancellation = null;
        if ((response.statusCode ?? 0) >= 300) {
          final location = response.headers.value('location');
          cleanup.bodyCancellation = body.cancel();
          await cleanup.bodyCancellation;
          cleanup.body = null;
          cleanup.bodyCancellation = null;
          if (location == null) break;
          url = uri.resolve(location).toString();
          continue;
        }
        final folder = await admitted(_downloadDirectory(state.sessionId));
        // File I/O is never raced: the owner joins it before deleting staging.
        _requireDownloadOwner(state);
        await folder.create(recursive: true);
        state.createdDownloadDirectory = true;
        _requireDownloadOwner(state);
        final partial = File('${folder.path}/${const Uuid().v4()}');
        cleanup.partial = partial;
        final output = await partial.open(mode: FileMode.write);
        cleanup.output = output;
        _requireDownloadOwner(state);
        while (await admitted(body.moveNext())) {
          final chunk = body.current;
          if (chunk.length > maxBytes - cleanup.written ||
              chunk.length > maxStagedBytes - state.stagedDownloadBytes) {
            throw const BrowserSessionException(
              status: BrowserNavigationStatus.blocked,
              errorType: 'browser_download_too_large',
            );
          }
          _requireDownloadOwner(state);
          cleanup.written += chunk.length;
          state.stagedDownloadBytes += chunk.length;
          await output.writeFrom(chunk);
          _requireDownloadOwner(state);
        }
        await output.flush();
        await output.close();
        cleanup.output = null;
        _requireDownloadOwner(state);
        state.downloads.add(
          BrowserDownloadCandidate(
            path: partial.path,
            name: request.suggestedFilename ?? 'download',
            bytes: cleanup.written,
            mimeType: response.headers
                .value(Headers.contentTypeHeader)
                ?.split(';')
                .first
                .trim(),
          ),
        );
        state.stagedDownloadPaths[partial.path] = cleanup.written;
        cleanup.published = true;
        return;
      }
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_download_redirect_limit',
      );
    } on Object catch (error, stack) {
      primaryFailure = error;
      primaryStack = stack;
      rethrow;
    } finally {
      try {
        await cleanup.finish();
      } on Object {
        // Every cleanup failure is already diagnosed and retained by its owner.
        // Preserve the initial operation failure when cleanup also failed.
        if (primaryFailure != null) {
          AppLogger.instance.event(
            LogEvents.agentBrowserSessionCleanupDegraded,
            fields: {
              'failureType': LogValue.errorType(primaryFailure),
              'phase': LogValue.token('download_primary'),
            },
          );
          Error.throwWithStackTrace(primaryFailure, primaryStack!);
        }
        rethrow;
      }
    }
  }

  Future<void> _wipeWindowsProfile() async {
    final environment = _windowsEnvironment;
    _windowsEnvironment = null;
    if (environment != null) await (await environment).dispose();
    final folder = await _windowsProfileDirectory();
    if (await folder.exists()) await folder.delete(recursive: true);
  }

  @override
  Widget? buildLiveView(String sessionId) {
    final session = _liveSession(sessionId);
    final headless = session?.webView;
    if (headless == null) return null;
    final size = browserViewport(_platform);
    final existing = headless.platform.params;
    return FittedBox(
      key: ValueKey(activeLiveTabIdentity(sessionId)),
      fit: BoxFit.contain,
      child: SizedBox(
        width: size.width,
        height: size.height,
        child: _LiveCallbackHandback(
          onUnmounted: () => _returnLiveCallbacks(session),
          child: InAppWebView.fromPlatformCreationParams(
            params: PlatformInAppWebViewWidgetCreationParams(
              headlessWebView: headless.platform,
              keepAlive: session!.keepAlive,
              webViewEnvironment: existing.webViewEnvironment,
              controllerFromPlatform: existing.controllerFromPlatform,
              initialSettings: existing.initialSettings,
              initialUserScripts: existing.initialUserScripts,
              onWebViewCreated: (_) => session.liveViewMounted = true,
              onDownloadStartRequest: existing.onDownloadStartRequest,
              shouldOverrideUrlLoading: existing.shouldOverrideUrlLoading,
              shouldInterceptRequest: existing.shouldInterceptRequest,
              onUpdateVisitedHistory: existing.onUpdateVisitedHistory,
              onTitleChanged: existing.onTitleChanged,
              onLoadStart: existing.onLoadStart,
              onLoadStop: existing.onLoadStop,
              onConsoleMessage: existing.onConsoleMessage,
              onReceivedError: existing.onReceivedError,
              onReceivedHttpError: existing.onReceivedHttpError,
              onJsConfirm: existing.onJsConfirm,
              onJsPrompt: existing.onJsPrompt,
              onJsAlert: existing.onJsAlert,
              onJsBeforeUnload: existing.onJsBeforeUnload,
              onCreateWindow: existing.onCreateWindow,
            ),
          ),
        ),
      ),
    );
  }

  /// Mounting the live widget gives its controller this view's native
  /// callbacks (they share one channel id). A closed keep-alive widget leaves
  /// that disposed controller as the handler, which answers every callback
  /// with null: load-stop never arrived, the next navigation timed out after
  /// 20 s and closed the session mid-run (N18). Hand the callbacks back to a
  /// session-owned controller built from the session's own parameters.
  void _returnLiveCallbacks(_EngineSession session) {
    final headless = session.webView;
    if (headless == null ||
        session.retired ||
        !identical(_sessions[session.sessionId], session)) {
      return;
    }
    try {
      // Disposing first clears the dead handler; the new owner replaces it.
      session.callbackOwner?.dispose();
      session.callbackOwner = InAppWebViewController.fromPlatformCreationParams(
        params: PlatformInAppWebViewControllerCreationParams(
          id: headless.id,
          webviewParams: headless.platform.params,
        ),
      );
    } on Object catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentBrowserLiveControlFailed,
        fields: {'phase': LogValue.token('callback_handback')},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  @override
  Future<Uint8List?> captureLiveThumbnail(
    String sessionId, {
    bool force = false,
  }) async {
    final state = _liveSession(sessionId);
    if (state == null) return null;
    // A live tile captures twice a second. A default screenshot is a
    // lossless PNG of the whole viewport at device resolution (2.6 to 4.6 MP
    // on a current phone), compressed on the platform's main thread and
    // decoded by pure Dart. Scale and compress natively instead, and bound the
    // frame off the UI isolate, so previews never stall input or frames.
    final raw = await state.controller.takeScreenshot(
      screenshotConfiguration: ScreenshotConfiguration(
        snapshotWidth: liveThumbnailSnapshotWidth,
        compressFormat: CompressFormat.JPEG,
        quality: 60,
      ),
    );
    if (raw == null || raw.isEmpty) return null;
    return Isolate.run(() => boundLiveThumbnail(raw));
  }
}

/// Logical width requested from the platform for a live preview frame.
///
/// Platforms scale it by their pixel density, so a 3x phone returns about
/// 480 pixels: the bound [boundLiveThumbnail] enforces anyway.
@visibleForTesting
const double liveThumbnailSnapshotWidth = 160;

/// Bounds one preview frame to 480 pixels wide and 60 KB of JPEG.
///
/// Pure Dart image work, so callers run it on a background isolate.
@visibleForTesting
Uint8List? boundLiveThumbnail(Uint8List raw) {
  final decoded = image.decodeImage(raw);
  if (decoded == null) return null;
  final resized = decoded.width > 480
      ? image.copyResize(decoded, width: 480)
      : decoded;
  for (final quality in const [60, 45, 30, 20]) {
    final jpeg = Uint8List.fromList(image.encodeJpg(resized, quality: quality));
    if (jpeg.length <= 60 * 1024) return jpeg;
  }
  return null;
}

/// Runs [onUnmounted] after the live WebView widget below it has disposed:
/// Flutter unmounts children before their parent.
class _LiveCallbackHandback extends StatefulWidget {
  const _LiveCallbackHandback({required this.onUnmounted, required this.child});

  final VoidCallback onUnmounted;
  final Widget child;

  @override
  State<_LiveCallbackHandback> createState() => _LiveCallbackHandbackState();
}

class _LiveCallbackHandbackState extends State<_LiveCallbackHandback> {
  @override
  void dispose() {
    widget.onUnmounted();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
