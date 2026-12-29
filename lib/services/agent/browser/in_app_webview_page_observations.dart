part of 'in_app_webview_browser_session_engine.dart';

// Page observations share the engine's existing session and script authority.
// Session creation, native navigation and retirement stay with the engine.
mixin _WebViewPageObservations
    implements
        BrowserSessionEngine,
        BrowserAxSessionEngine,
        BrowserExtrasSessionEngine {
  DateTime Function() get _now;
  _EngineSession _activeSession(String sessionId);
  void _recordTabObservation(_EngineSession state, BrowserAxSnapshot snapshot);
  Future<Uri?> _currentUrl(_EngineSession engineSession);
  Future<Object?> _script(_EngineSession engineSession, String call);
  Future<Object?> _agentScript(
    _EngineSession state,
    String method,
    Map<String, Object?> args,
  );

  bool _windowsObservationPlatform();

  /// Optional native facts on Windows; other WebViews keep their JS facts.
  Future<BrowserCdpObservationResult> cdpObservations(
    BrowserSession session,
    BrowserAxSnapshot snapshot,
  ) async {
    final state = _activeSession(session.id);
    final generation = state.documentGeneration;
    bool current() => !state.retired && state.documentGeneration == generation;
    Future<Object?> send(String method, Map<String, Object?> args) =>
        bounded<Object?>(
          state.controller.callDevToolsProtocolMethod(
            methodName: method,
            parameters: Map<String, dynamic>.from(args),
          ),
          within: const Duration(seconds: 3),
          onTimeout: LogEvents.performanceBoundedOperationFailed,
        );
    if (!_windowsObservationPlatform()) {
      return BrowserCdpObservationResult(
        doc: snapshot.doc,
        status: 'unsupported',
        facts: const {},
        features: const {},
        limited: false,
      );
    }
    final tree = await send('Page.getFrameTree', {});
    if (tree is! Map) {
      throw const FormatException('CDP frame unavailable');
    }
    final frame = ((tree['frameTree'] as Map)['frame'] as Map)['id'];
    final world = await send('Page.createIsolatedWorld', {
      'frameId': frame,
      'worldName': state.agent.contentWorld.name,
    });
    if (world is! Map) throw const FormatException('CDP world unavailable');
    Future<Map?> evaluate(
      String method,
      Map<String, Object?> args, {
      bool value = true,
    }) async {
      if (!current()) return null;
      final evaluated = await send('Runtime.evaluate', {
        'expression': state.agent.call(method, args),
        'contextId': world['executionContextId'],
        'returnByValue': value,
        'awaitPromise': true,
      });
      return evaluated is Map ? evaluated['result'] as Map? : null;
    }

    final identity = await evaluate('documentIdentity', {});
    final identityValue = identity?['value'];
    if (identityValue is! Map || identityValue['doc'] != snapshot.doc) {
      return BrowserCdpObservationResult(
        doc: snapshot.doc,
        status: 'stale',
        facts: const {},
        features: const {},
        limited: true,
      );
    }
    final reader = BrowserCdpObservations(
      transport: send,
      isCurrent: current,
      sanitizeObservationText: (texts) async {
        final result = await evaluate('sanitizeCdp', {'texts': texts});
        final value = result?['value'];
        if (value is! Map || value['texts'] is! List) {
          throw const FormatException('CDP labels unavailable');
        }
        return (value['texts'] as List).cast<String>();
      },
    );
    return reader.readPage(
      snapshot: snapshot,
      resolveBackendNode: (ref) async {
        final resolved = await evaluate('observationTarget', {
          'doc': snapshot.doc,
          'ref': ref,
        }, value: false);
        final objectId = resolved?['objectId'];
        if (objectId is! String) return null;
        try {
          final described = await send('DOM.describeNode', {
            'objectId': objectId,
            'depth': 0,
          });
          final node = described is Map ? described['node'] : null;
          return node is Map ? node['backendNodeId'] as int? : null;
        } finally {
          await send('Runtime.releaseObject', {'objectId': objectId});
        }
      },
    );
  }

  @override
  Future<BrowserAxSnapshot> snapshot(
    BrowserSession session, {
    int? sinceRev,
    String? scopeRef,
    bool interactiveOnly = false,
    int maxChars = 12000,
    int offset = 0,
    Map<String, Object?>? continuation,
  }) async {
    final state = _activeSession(session.id);
    final snapshot = BrowserAxSnapshot.parse(
      await _agentScript(state, 'snapshot', {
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
    _recordTabObservation(state, snapshot);
    return snapshot;
  }

  @override
  Future<List<Map<String, Object?>>> getImages(BrowserSession session) async {
    final raw = await _agentScript(
      _activeSession(session.id),
      'getImages',
      const {},
    );
    return parseBrowserImages(raw);
  }

  @override
  Future<Map<String, Object?>> console(
    BrowserSession session, {
    bool clear = false,
  }) async {
    final state = _activeSession(session.id);
    final raw = await _agentScript(state, 'errors', {'clear': clear});
    final scriptErrors = raw is List
        ? raw
              .whereType<String>()
              .take(100)
              .map(
                (message) => {
                  'message': redactBrowserConsoleText(message),
                  'source': 'exception',
                },
              )
              .toList()
        : <Map<String, String>>[];
    final errors = <Map<String, String>>[];
    final seen = <String>{};
    for (final item in [
      ...scriptErrors,
      ...state.consoleBuffer.readErrors(clear: clear),
    ]) {
      final message = item['message'];
      if (message != null && seen.add(message) && errors.length < 100) {
        errors.add(item);
      }
    }
    final messages = state.consoleBuffer.read(clear: clear);
    return {
      'console_messages': messages,
      'js_errors': errors,
      'total_messages': messages.length,
      'total_errors': errors.length,
    };
  }

  @override
  Future<List<BrowserAnnotationBox>> annotations(BrowserSession session) async {
    final raw = await _agentScript(
      _activeSession(session.id),
      'annotations',
      const {},
    );
    return parseBrowserAnnotationBoxes(raw);
  }

  @override
  Future<BrowserEffectClassification> classifyEffect(
    BrowserSession session,
    String ref,
    String action, {
    String? key,
  }) async => BrowserEffectClassification.parse(
    await _agentScript(_activeSession(session.id), 'classifyEffect', {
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
    Map<String, Object?>? continuation,
  }) async {
    final raw = await _agentScript(_activeSession(session.id), 'extract', {
      'scope_ref': ?scopeRef,
      'format': 'markdown',
      'max_chars': maxChars,
      'continuation': ?continuation,
    });
    if (raw is! Map) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.failed,
        errorType: 'browser_page_bridge_unavailable',
      );
    }
    return parseBrowserReadResult(raw, requireCode: false);
  }

  // The runtime lane adds these to its read contract. They deliberately use
  // the same private script/session owner as snapshots and extraction.
  Future<Map<String, Object?>> search(
    BrowserSession session, {
    required String text,
    String? scopeRef,
    String mode = 'literal',
    bool caseSensitive = false,
    int limit = 20,
    Map<String, Object?>? continuation,
  }) async => parseBrowserReadResult(
    await _agentScript(_activeSession(session.id), 'search', {
      'text': text,
      'scope_ref': ?scopeRef,
      'mode': mode,
      'case_sensitive': caseSensitive,
      'limit': limit,
      'continuation': ?continuation,
    }),
  );

  Future<Map<String, Object?>> query(
    BrowserSession session, {
    String? scopeRef,
    String? role,
    String? name,
    String? tag,
    String? selector,
    List<String> attributes = const [],
    int limit = 20,
    Map<String, Object?>? continuation,
  }) async => parseBrowserReadResult(
    await _agentScript(_activeSession(session.id), 'query', {
      'scope_ref': ?scopeRef,
      'role': ?role,
      'name': ?name,
      'tag': ?tag,
      'selector': ?selector,
      'attributes': attributes,
      'limit': limit,
      'continuation': ?continuation,
    }),
  );

  @override
  Future<Map<String, Object?>> waitFor(
    BrowserSession session, {
    String? text,
    String? goneRef,
    String? urlContains,
    int timeoutMs = 5000,
  }) async {
    final raw = await _agentScript(_activeSession(session.id), 'waitFor', {
      'text': ?text,
      'gone_ref': ?goneRef,
      'url_contains': ?urlContains,
      'timeout_ms': timeoutMs,
    });
    if (raw is! Map) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.failed,
        errorType: 'browser_page_bridge_unavailable',
      );
    }
    return raw.map((key, value) => MapEntry(key.toString(), value));
  }

  @override
  Future<BrowserImageBytes?> screenshotBytes(
    BrowserSession session, {
    int maxWidth = 1280,
  }) async {
    final state = _activeSession(session.id);
    state.requireNoPendingDialog();
    final bytes = await state.controller.takeScreenshot();
    if (bytes == null || bytes.isEmpty || bytes.length > 8 * 1024 * 1024) {
      return null;
    }
    late final Uint8List scaled;
    try {
      scaled = await _limitScreenshotWidth(bytes, maxWidth.clamp(1, 1280));
      // log-hygiene: ignore The screenshot tool reports browser_screenshot_unavailable to the model.
    } on Object {
      return null;
    }
    if (scaled.length > 8 * 1024 * 1024) return null;
    final snap = await snapshot(session, interactiveOnly: true, maxChars: 200);
    return BrowserImageBytes(
      bytes: scaled,
      mimeType: 'image/jpeg',
      viewport: snap.viewport,
    );
  }

  // Pure Dart decode of a device-resolution PNG takes hundreds of
  // milliseconds; off the UI isolate the transcript keeps scrolling.
  Future<Uint8List> _limitScreenshotWidth(Uint8List bytes, int maxWidth) =>
      Isolate.run(() => _limitScreenshotWidthSync(bytes, maxWidth));

  @override
  Future<BrowserPageSnapshot> inspect(
    BrowserSession session, {
    required int maxTextChars,
  }) async {
    final engineSession = _activeSession(session.id);
    final payload = await _script(
      engineSession,
      engineSession.bridge.snapshotCall(
        maxTextChars: maxTextChars,
        maxElements: 200,
      ),
    );
    return parseBrowserPageSnapshot(
      payload: payload,
      sessionId: session.id,
      fallbackUrl:
          await _currentUrl(engineSession) ??
          InAppWebViewBrowserSessionEngine._aboutBlank,
      capturedAt: _now().toUtc(),
      statusCode: engineSession.lastHttpErrorStatus,
    );
  }

  @override
  Future<BrowserFormInspection> inspectForms(
    BrowserSession session, {
    required int maxFields,
  }) async {
    final engineSession = _activeSession(session.id);
    final payload = await _script(
      engineSession,
      engineSession.bridge.formsCall(maxFields: maxFields),
    );
    return parseBrowserFormInspection(
      payload: payload,
      sessionId: session.id,
      fallbackUrl:
          await _currentUrl(engineSession) ??
          InAppWebViewBrowserSessionEngine._aboutBlank,
      capturedAt: _now().toUtc(),
    );
  }

  @override
  Future<BrowserScreenshot?> screenshot(BrowserSession session) async {
    final engineSession = _activeSession(session.id);
    engineSession.requireNoPendingDialog();
    try {
      final bytes = await engineSession.controller.takeScreenshot();
      if (bytes == null || bytes.isEmpty) return null;
      return BrowserScreenshot(
        mimeType: 'image/png',
        byteCount: bytes.length,
        capturedAt: _now().toUtc(),
      );
    } on Object {
      return null;
    }
  }
}
