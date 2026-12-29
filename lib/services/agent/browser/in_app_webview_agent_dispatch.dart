part of 'in_app_webview_browser_session_engine.dart';

// Command transport stays separate from view creation and retirement. Every
// native call still uses the original session owner; actions never retry.
mixin _WebViewAgentDispatch on _WebViewPageObservations
    implements
        BrowserUploadSessionEngine,
        BrowserActionAvailabilityEngine,
        BrowserActionUnavailableReasonEngine {
  TargetPlatform get _platform;
  Map<String, _EngineSession> get _sessions;
  _EngineSession? _rootLiveSession(String sessionId);
  AndroidBrowserActionChannel Function(String) get _androidChannelFactory;

  @override
  Future<void> closeSession(String sessionId);

  @override
  String? uploadLimit(String sessionId) => _platform == TargetPlatform.windows
      // CDP returns before a path-backed File has finished serving page reads.
      // Windows ACL and source lifetime need physical qualification first.
      ? AppErrorCode.browserUploadWindowsQualificationRequired
      : AppErrorCode.browserUploadTakeoverRequired;

  Future<T> _withUploadTarget<T>(
    BrowserSession session,
    String doc,
    String ref,
    Future<T> Function(
      _EngineSession state,
      BrowserCdpTransport transport,
      bool Function() current,
      Future<({String objectId, Map<String, Object?> binding})> Function()
      resolve,
    )
    body,
  ) async {
    final limit = uploadLimit(session.id);
    if (limit != null) {
      throw BrowserUploadException(limit);
    }
    final state = _rootLiveSession(session.id);
    if (state == null || _platform != TargetPlatform.windows) {
      throw const BrowserUploadException(
        AppErrorCode.browserUploadTakeoverRequired,
      );
    }
    state.requireNoPendingDialog();
    final generation = state.documentGeneration;
    final selection = state.group?.selectionIdentity;
    final selectionRevision = state.group?.selectionRevision;
    bool current() =>
        identical(state.group?.selectionIdentity, selection) &&
        !state.retired &&
        state.documentGeneration == generation &&
        identical(_rootLiveSession(session.id), state);
    Future<Object?> transport(String method, Map<String, Object?> args) async {
      if (!current()) {
        throw const BrowserUploadException(AppErrorCode.browserUploadChanged);
      }
      state.requireNoPendingDialog();
      if (state.nativeCdpPending != null) {
        throw TimeoutException('Upload settlement pending');
      }
      final pending = state.controller.callDevToolsProtocolMethod(
        methodName: method,
        parameters: Map<String, dynamic>.from(args),
      );
      state.nativeCdpPending = pending;
      final observed = pending.whenComplete(() {
        if (identical(state.nativeCdpPending, pending)) {
          state.nativeCdpPending = null;
        }
      });
      final reply = await bounded<Object?>(
        observed,
        within: const Duration(seconds: 5),
        onTimeout: LogEvents.performanceBoundedOperationFailed,
      );
      if (!current()) {
        throw const BrowserUploadException(AppErrorCode.browserUploadChanged);
      }
      return reply;
    }

    final objects = <String>[];
    Future<({String objectId, Map<String, Object?> binding})> resolve() async {
      final tree = await transport('Page.getFrameTree', {});
      final treeValue = tree is Map ? tree['frameTree'] : null;
      final rawFrame = treeValue is Map ? treeValue['frame'] : null;
      final frame = rawFrame is Map ? rawFrame : null;
      if (frame == null || ref.startsWith('f')) {
        // Child-frame native upload has not been qualified for WebView2.
        throw const BrowserUploadException(
          AppErrorCode.browserUploadTakeoverRequired,
        );
      }
      final world = await transport('Page.createIsolatedWorld', {
        'frameId': frame['id'],
        'worldName': state.agent.contentWorld.name,
      });
      final context = world is Map ? world['executionContextId'] : null;
      final evaluated = await transport('Runtime.evaluate', {
        'expression': state.agent.call('observationTarget', {
          'doc': doc,
          'ref': ref,
        }),
        'contextId': context,
      });
      final result = evaluated is Map ? evaluated['result'] : null;
      final object = result is Map ? result['objectId'] as String? : null;
      if (object == null) {
        throw const BrowserUploadException(AppErrorCode.browserUploadChanged);
      }
      objects.add(object);
      final described = await transport('DOM.describeNode', {
        'objectId': object,
        'depth': 0,
      });
      final facts = await transport('Runtime.callFunctionOn', {
        'objectId': object,
        'functionDeclaration': browserUploadFactsFunction,
        'returnByValue': true,
      });
      final factResult = facts is Map ? facts['result'] : null;
      final value = factResult is Map ? factResult['value'] : null;
      if (value is! Map) {
        throw const BrowserUploadException(AppErrorCode.browserUploadChanged);
      }
      final describedNode = described is Map ? described['node'] : null;
      return (
        objectId: object,
        binding: {
          'tab': state.sessionId,
          'doc': doc,
          'ref': ref,
          'frame': frame['id'],
          'loader': frame['loaderId'],
          'generation': generation,
          'selection': selectionRevision,
          'backend_node': describedNode is Map
              ? describedNode['backendNodeId']
              : null,
          ...Map<String, Object?>.from(value),
        },
      );
    }

    try {
      return await body(state, transport, current, resolve);
    } finally {
      if (current() && state.nativeCdpPending == null) {
        for (final object in objects) {
          try {
            await transport('Runtime.releaseObject', {'objectId': object});
          } on Object catch (error) {
            AppLogger.instance.event(
              LogEvents.agentBrowserNativeBindingDegraded,
              fields: {
                'stage': LogValue.token('upload_object_cleanup'),
                'errorRuntimeType': LogValue.errorType(error),
              },
            );
          }
        }
      }
    }
  }

  @override
  Future<Map<String, Object?>> inspectUpload(
    BrowserSession session, {
    required String doc,
    required String ref,
  }) => _withUploadTarget(
    session,
    doc,
    ref,
    (state, transport, current, resolve) async => (await resolve()).binding,
  );

  @override
  Future<Map<String, Object?>> assignUpload(
    BrowserSession session, {
    required BrowserUploadPermit permit,
  }) => _withUploadTarget(
    session,
    permit.target['doc'] as String,
    permit.target['ref'] as String,
    (state, transport, current, resolve) => BrowserCdpUploadTransport(
      transport: transport,
      resolve: resolve,
      isCurrent: current,
      settlement: () => state.nativeCdpPending,
    ).assign(expected: permit.target, file: permit.file),
  );

  @override
  bool? pageActionsAvailable(String sessionId) {
    final state = _rootLiveSession(sessionId);
    if (_platform != TargetPlatform.android || state == null || state.retired) {
      return null;
    }
    return state.androidBridge?.actionsAvailable ?? false;
  }

  @override
  String? pageActionsUnavailableReason(String sessionId) {
    if (pageActionsAvailable(sessionId) != false) return null;
    return _rootLiveSession(sessionId)?.androidBridge?.unavailableReason ??
        'browser_page_bridge_unavailable';
  }

  void _requirePageActions(_EngineSession state) {
    if (_platform == TargetPlatform.android &&
        !(state.androidBridge?.actionsAvailable ?? false)) {
      throw BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType:
            pageActionsUnavailableReason(state.sessionId) ??
            'browser_page_bridge_unavailable',
      );
    }
  }

  Future<void> _bindAndroidWorld(
    _EngineSession state,
    HeadlessInAppWebView headless,
  ) async {
    try {
      final native = _androidChannelFactory(state.sessionId);
      state.androidBridge = native;
      await native.bind(
        headless.id,
        state.agent.nativeInitializerSource,
        state.agent.bridgeName,
      );
      // log-hygiene: ignore logBrowserStartupIssue records the isolated_world_bind stage as agent.browser_startup.degraded/timed_out.
    } on Object catch (error) {
      logBrowserStartupIssue(
        stage: 'isolated_world_bind',
        error: error,
        reason: 'read_only_fallback',
      );
    }
  }

  @override
  Future<Object?> _agentScript(
    _EngineSession state,
    String method,
    Map<String, Object?> args, {
    bool retryOnMissing = true,
  }) async {
    if (state.retired) throw const BrowserSessionException.cancelled();
    state.requireNoPendingDialog();
    if (method == 'act') _requirePageActions(state);
    if (_platform == TargetPlatform.windows && method == 'act') {
      return _windowsAction(state, args);
    }
    final controller = state.controller;
    final agent = state.agent;
    final readOnly =
        retryOnMissing &&
        (const {
              'snapshot',
              'extract',
              'classifyEffect',
              'getImages',
              'annotations',
              'errors',
            }.contains(method) ||
            _platform == TargetPlatform.android &&
                const {'waitFor', 'waitStable'}.contains(method));
    var documentRetries = 0;
    for (var attempt = 0; ; attempt++) {
      if (state.retired) throw const BrowserSessionException.cancelled();
      state.requireNoPendingDialog();
      Object? result;
      var tornDown = false;
      PlatformException? nativeRefusal;
      StackTrace? nativeRefusalStack;
      try {
        if (_platform == TargetPlatform.windows &&
            const {'waitFor', 'waitStable'}.contains(method)) {
          result = await _windowsPageAgent(state).call(method, args);
        } else if (_platform == TargetPlatform.android &&
            (state.androidBridge?.actionsAvailable ?? false)) {
          result = await state.androidBridge!.call(method, args);
        } else if (_platform == TargetPlatform.android &&
            (method == 'waitFor' || method == 'waitStable')) {
          result = (await controller.callAsyncJavaScript(
            functionBody: 'return await ${agent.call(method, args)};',
            contentWorld: agent.contentWorld,
          ))?.value;
        } else {
          result = await controller.evaluateJavascript(
            source: agent.call(method, args),
            contentWorld: agent.contentWorld,
          );
        }
      } on PlatformException catch (error, stack) {
        nativeRefusal = error;
        nativeRefusalStack = stack;
        if (error.code == 'browser_native_document_changed') {
          if (!readOnly || documentRetries++ >= 1) rethrow;
          tornDown = true;
        } else {
          final detail = '${error.code} ${error.message}'.toLowerCase();
          if (!detail.contains('document_not_ready') &&
              !detail.contains('context') &&
              !detail.contains('frame') &&
              !detail.contains('navigation')) {
            rethrow;
          }
          tornDown = true;
        }
      } on TimeoutException {
        if (method != 'act') await closeSession(state.sessionId);
        rethrow;
      }
      if (!tornDown && result != BrowserPageAgentScript.absentSentinel) {
        if (result != null) return result;
        break;
      }
      if (!readOnly || attempt >= 12) {
        // A known native refusal remains diagnosable after read retries exhaust.
        if (nativeRefusal is BrowserNativeException) {
          Error.throwWithStackTrace(nativeRefusal, nativeRefusalStack!);
        }
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    throw const BrowserSessionException(
      status: BrowserNavigationStatus.failed,
      errorType: 'browser_page_bridge_unavailable',
    );
  }

  WebView2PageAgent _windowsPageAgent(_EngineSession state) {
    final generation = state.documentGeneration;
    bool current() =>
        !state.retired &&
        state.documentGeneration == generation &&
        identical(_sessions[state.sessionId], state);
    Future<Object?> transport(String method, Map<String, Object?> args) async {
      if (!current()) throw const BrowserSessionException.cancelled();
      state.requireNoPendingDialog();
      if (state.nativeCdpPending != null) {
        throw TimeoutException('Native input settlement pending');
      }
      final pending = state.controller.callDevToolsProtocolMethod(
        methodName: method,
        parameters: Map<String, dynamic>.from(args),
      );
      state.nativeCdpPending = pending;
      // Keep the native owner until the real reply, even after Dart times out.
      // WebView2PageAgent bounds the whole request with one 25-second budget.
      return pending.whenComplete(() {
        if (identical(state.nativeCdpPending, pending)) {
          state.nativeCdpPending = null;
        }
      });
    }

    return WebView2PageAgent(
      transport: transport,
      agent: state.agent,
      isCurrent: current,
    );
  }

  Future<Object?> _windowsAction(
    _EngineSession state,
    Map<String, Object?> input,
  ) async {
    final page = _windowsPageAgent(state);
    String? objectId;
    try {
      return await WebView2BrowserActions(
        transport: page.send,
        call: page.callMap,
        isCurrent: page.isCurrent,
        targetObject: (owner) async {
          objectId = await page.targetObject(owner);
          return objectId;
        },
      ).act(input);
    } finally {
      if (objectId != null &&
          page.isCurrent() &&
          state.nativeCdpPending == null) {
        try {
          // Cleanup gets its own short budget after input has settled.
          await bounded<Object?>(
            page.transport('Runtime.releaseObject', {'objectId': objectId}),
            within: const Duration(seconds: 3),
            onTimeout: LogEvents.performanceBoundedOperationFailed,
          );
        } on Object catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.agentBrowserNativeBindingDegraded,
            fields: {'stage': LogValue.token('input_object_cleanup')},
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
    }
  }
}
