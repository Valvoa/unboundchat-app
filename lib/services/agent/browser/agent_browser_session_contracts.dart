part of 'agent_browser_session_service.dart';

/// Tracks bounded navigation counts and hosts for a browser session.
class BrowserNavigationTrail {
  const BrowserNavigationTrail({
    required this.sessionId,
    required this.pageCount,
    required this.sameDomainHopCount,
    required this.createdAt,
    required this.updatedAt,
    this.rootHost,
    this.currentHost,
  });

  final String sessionId;
  final int pageCount;
  final int sameDomainHopCount;
  final String? rootHost;
  final String? currentHost;
  final DateTime createdAt;
  final DateTime updatedAt;

  Map<String, dynamic> toSafeMetadata() => {
    'session_id': sessionId,
    'page_count': pageCount,
    'same_domain_hop_count': sameDomainHopCount,
    if (rootHost != null) 'root_host': rootHost,
    if (currentHost != null) 'current_host': currentHost,
    'created_at': createdAt.toUtc().toIso8601String(),
    'updated_at': updatedAt.toUtc().toIso8601String(),
  };
}

/// The exact successful form controls prepared in the isolated browser world.
class BrowserSubmitInspection {
  const BrowserSubmitInspection({
    required this.url,
    required this.method,
    required this.enctype,
    required this.fields,
    required this.sensitiveNames,
  });

  final String url;
  final String method;
  final String enctype;
  final List<List<String>> fields;
  final Set<String> sensitiveNames;
}

/// The request target and body digest bound to one confirmed submit.
class BrowserApprovedSubmit {
  const BrowserApprovedSubmit({
    required this.url,
    required this.method,
    required this.enctype,
    required this.digest,
  });

  final String url;
  final String method;
  final String enctype;
  final String digest;
}

/// Binds a confirmed submit to its exact session, tab, page and payload.
String browserActionOperationBinding(
  String sessionId,
  BrowserActionRequest request,
  BrowserEffectClassification effect, {
  Object? tabId,
}) => agentExternalActionOperationBindingHash(
  provider: 'browser',
  actionType: effect.risk == 'payment'
      ? AgentExternalActionType.paymentSubmit
      : AgentExternalActionType.browserSubmit,
  payload: {
    'session_id': sessionId,
    'tab_id': ?tabId,
    'doc': request.doc,
    'ref': request.ref,
    'action': request.action,
    'method': effect.method,
    'action_url': effect.actionUrl,
    'enctype': effect.enctype,
    'payload_fields': effect.payloadFields,
    'risk': effect.risk,
  },
);

/// Popup receipts owned by one action result, independent of later page reads.
class BrowserTabActionOutcome extends BrowserActionOutcome {
  BrowserTabActionOutcome(
    BrowserActionOutcome outcome,
    Map<String, Object?> receipts,
  ) : tabReceipts = Map.unmodifiable({
        for (final key in ['new_tab_ids', 'popup_limit', 'popup_url'])
          if (receipts.containsKey(key)) key: receipts[key],
      }),
      super(
        code: outcome.code,
        beforeRev: outcome.beforeRev,
        afterRev: outcome.afterRev,
        url: outcome.url,
        navigated: outcome.navigated,
        changedRefs: outcome.changedRefs,
        detail: outcome.detail,
        input: outcome.input,
        movement: outcome.movement,
      );

  final Map<String, Object?> tabReceipts;

  @override
  Map<String, Object?> toToolJson() => {...super.toToolJson(), ...tabReceipts};
}

/// Defines the platform browser operations used by agent browser sessions.
abstract class BrowserSessionEngine {
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  });

  Future<BrowserNavigationResult> goBack(BrowserSession session);

  Future<BrowserNavigationResult> goForward(BrowserSession session);

  Future<BrowserPageSnapshot> inspect(
    BrowserSession session, {
    required int maxTextChars,
  });

  Future<BrowserFormInspection> inspectForms(
    BrowserSession session, {
    required int maxFields,
  });

  Future<BrowserScreenshot?> screenshot(BrowserSession session);

  Future<BrowserNavigationResult> click(
    BrowserSession session, {
    required String elementId,
  });

  Future<BrowserNavigationResult> followLink(
    BrowserSession session, {
    required String elementId,
  });

  Future<BrowserNavigationResult> applyFillDraft(
    BrowserSession session,
    BrowserActionDraft draft,
  );

  Future<BrowserNavigationResult> executeSubmitDraft(
    BrowserSession session,
    BrowserActionDraft draft,
  );

  Future<void> closeSession(String sessionId);
}

/// Optional tab operations. The public session owns the whole group.
abstract interface class BrowserTabsSessionEngine {
  Future<Map<String, Object?>> tabs(
    BrowserSession session, {
    required String action,
    Uri? url,
    String? tabId,
    bool activate = true,
  });

  /// Current bounded facts from the same native selection as page results.
  Map<String, Object?> tabMetadata(String sessionId);

  Future<Map<String, Object?>> pendingTabDialog(
    BrowserSession session,
    String tabId,
  );

  Future<bool> answerTabDialog(
    BrowserSession session, {
    required String tabId,
    required String pageId,
    required String dialogId,
    required bool accept,
    String? promptText,
  });
}

/// Engine notification of the facade's existing human-control gate.
abstract interface class BrowserTakeoverSessionEngine {
  void setUserTakeover(String sessionId, bool active);
}

/// Optional live-view functions implemented by engines with a visible page.
abstract interface class BrowserLiveSessionEngine {
  /// Returns a native view of the running page when the platform supports it.
  Widget? buildLiveView(String sessionId);

  /// Captures a JPEG at most 480 pixels wide and 60 KB in size.
  Future<Uint8List?> captureLiveThumbnail(
    String sessionId, {
    bool force = false,
  });
}

/// Native page changes that can refresh a visible browser during takeover.
class BrowserLiveNavigation {
  const BrowserLiveNavigation({
    required this.sessionId,
    required this.url,
    required this.title,
    required this.canGoBack,
    required this.canGoForward,
  });

  final String sessionId;
  final Uri url;
  final String? title;
  final bool canGoBack;
  final bool canGoForward;
}

abstract interface class BrowserLiveNavigationEngine {
  Stream<BrowserLiveNavigation> get liveNavigations;
}

/// Optional browser engine queue of finished downloads.
abstract interface class BrowserDownloadSessionEngine {
  Future<List<BrowserDownloadCandidate>> takeDownloads(String sessionId);

  Future<void> acknowledgeDownload(String sessionId, String path);
}

/// Cookie operations for the browser's private sign-in profile.
abstract interface class BrowserProfileSessionEngine {
  Future<Set<String>> cookieDomains(Iterable<String> visitedHosts);

  Future<void> forgetSiteCookies(String domain, Iterable<String> visitedHosts);

  Future<void> forgetAllData();
}

/// Optional runtime provider fact. Null keeps other platform contracts unchanged.
abstract interface class BrowserActionAvailabilityEngine {
  bool? pageActionsAvailable(String sessionId);
}

/// Distinguishes an old provider from a native binding failure.
abstract interface class BrowserActionUnavailableReasonEngine {
  String? pageActionsUnavailableReason(String sessionId);
}

/// The v2 page-agent contract, separate from the legacy engine test doubles.
abstract interface class BrowserAxSessionEngine {
  Future<BrowserNavigationResult> reload(BrowserSession session);

  Future<BrowserAxSnapshot> snapshot(
    BrowserSession session, {
    int? sinceRev,
    String? scopeRef,
    bool interactiveOnly,
    int maxChars,
    int offset,
  });

  Future<BrowserActionOutcome> act(
    BrowserSession session,
    BrowserActionRequest request,
  );

  Future<BrowserEffectClassification> classifyEffect(
    BrowserSession session,
    String ref,
    String action, {
    String? key,
  });

  Future<Map<String, Object?>> extract(
    BrowserSession session, {
    String? scopeRef,
    int maxChars,
  });

  Future<Map<String, Object?>> waitFor(
    BrowserSession session, {
    String? text,
    String? goneRef,
    String? urlContains,
    int timeoutMs,
  });

  Future<BrowserImageBytes?> screenshotBytes(
    BrowserSession session, {
    int maxWidth,
  });

  Future<Map<String, Object?>> pendingDialog(BrowserSession session);

  Future<bool> answerDialog(
    BrowserSession session, {
    required bool accept,
    String? promptText,
  });
}

/// Read-only page extras supported by both browser engines.
abstract interface class BrowserExtrasSessionEngine {
  /// Returns bounded image metadata from the current document.
  Future<List<Map<String, Object?>>> getImages(BrowserSession session);

  /// Returns console messages and uncaught errors since navigation.
  Future<Map<String, Object?>> console(
    BrowserSession session, {
    bool clear = false,
  });

  /// Returns visible interactive boxes with the page agent's snapshot refs.
  Future<List<BrowserAnnotationBox>> annotations(BrowserSession session);
}

/// Returns explicit unavailable failures on platforms without a browser engine.
class UnavailableBrowserSessionEngine implements BrowserSessionEngine {
  const UnavailableBrowserSessionEngine();

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    return BrowserNavigationResult.failed(
      sessionId: sessionId,
      status: BrowserNavigationStatus.failed,
      errorType: 'browser_engine_unavailable',
      url: url,
    );
  }

  @override
  Future<BrowserNavigationResult> goBack(BrowserSession session) async =>
      _unavailable(session);

  @override
  Future<BrowserNavigationResult> goForward(BrowserSession session) async =>
      _unavailable(session);

  @override
  Future<BrowserPageSnapshot> inspect(
    BrowserSession session, {
    required int maxTextChars,
  }) async {
    throw const BrowserSessionException(
      status: BrowserNavigationStatus.failed,
      errorType: 'browser_engine_unavailable',
    );
  }

  @override
  Future<BrowserFormInspection> inspectForms(
    BrowserSession session, {
    required int maxFields,
  }) async {
    throw const BrowserSessionException(
      status: BrowserNavigationStatus.failed,
      errorType: 'browser_engine_unavailable',
    );
  }

  @override
  Future<BrowserScreenshot?> screenshot(BrowserSession session) async => null;

  @override
  Future<BrowserNavigationResult> click(
    BrowserSession session, {
    required String elementId,
  }) async => _unavailable(session);

  @override
  Future<BrowserNavigationResult> followLink(
    BrowserSession session, {
    required String elementId,
  }) async => _unavailable(session);

  @override
  Future<BrowserNavigationResult> applyFillDraft(
    BrowserSession session,
    BrowserActionDraft draft,
  ) async => _unavailable(session);

  @override
  Future<BrowserNavigationResult> executeSubmitDraft(
    BrowserSession session,
    BrowserActionDraft draft,
  ) async => _unavailable(session);

  @override
  Future<void> closeSession(String sessionId) async {}

  BrowserNavigationResult _unavailable(BrowserSession session) {
    return BrowserNavigationResult.failed(
      sessionId: session.id,
      status: BrowserNavigationStatus.failed,
      errorType: 'browser_engine_unavailable',
      url: session.currentUrl,
    );
  }
}

/// Exposes audit-safe metadata for a captured browser screenshot.
class BrowserScreenshot {
  const BrowserScreenshot({
    required this.mimeType,
    required this.byteCount,
    required this.capturedAt,
  });

  final String mimeType;
  final int byteCount;
  final DateTime capturedAt;

  Map<String, dynamic> toSafeMetadata() => {
    'mime_type': mimeType,
    'byte_count': byteCount,
    'captured_at': capturedAt.toUtc().toIso8601String(),
  };
}

/// Validates public HTTP(S) navigation targets and rejects unsafe URL forms.
class BrowserUrlPolicy {
  static const maxUrlLength = 2048;

  static BrowserUrlValidation validate(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) {
      return const BrowserUrlValidation.blocked('missing_url');
    }
    if (trimmed.length > maxUrlLength || _hasControlChars(trimmed)) {
      return const BrowserUrlValidation.blocked('invalid_url');
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme) {
      return const BrowserUrlValidation.blocked('absolute_url_required');
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return const BrowserUrlValidation.blocked('unsupported_url_scheme');
    }
    if (uri.host.isEmpty) {
      return const BrowserUrlValidation.blocked('missing_url_host');
    }
    if (uri.userInfo.isNotEmpty) {
      return const BrowserUrlValidation.blocked('url_userinfo_not_allowed');
    }
    if (_isBlockedHost(uri.host)) {
      return const BrowserUrlValidation.blocked('blocked_url_host');
    }
    final navigationUri = Uri(
      scheme: scheme,
      host: uri.host,
      port: _explicitPort(uri),
      path: uri.path,
      query: uri.query.isEmpty ? null : uri.query,
    );
    final safeUri = Uri(
      scheme: scheme,
      host: uri.host,
      port: _explicitPort(uri),
      path: uri.path,
    );
    return BrowserUrlValidation.allowed(
      navigationUri: navigationUri,
      safeUri: safeUri,
    );
  }

  static bool _hasControlChars(String value) {
    for (var i = 0; i < value.length; i++) {
      final code = value.codeUnitAt(i);
      if (code < 0x20 || code == 0x7F) return true;
    }
    return false;
  }

  static int? _explicitPort(Uri uri) {
    if (!uri.hasPort) return null;
    final defaultPort = uri.scheme.toLowerCase() == 'https' ? 443 : 80;
    return uri.port == defaultPort ? null : uri.port;
  }

  static bool _isBlockedHost(String host) {
    final normalized = host.toLowerCase();
    if (normalized == 'localhost' ||
        normalized.endsWith('.localhost') ||
        normalized == '0' ||
        normalized == '::' ||
        normalized == '::1') {
      return true;
    }
    final compact = normalized.replaceAll('[', '').replaceAll(']', '');
    final address = InternetAddress.tryParse(compact);
    if (address == null) return false;
    // Shared raw-address check covers private/loopback/link-local ranges and
    // IPv4-mapped IPv6 literals such as ::ffff:127.0.0.1. Hostnames that
    // merely resolve to blocked addresses are rejected asynchronously by the
    // engine via browserHostResolvesToBlockedAddress.
    return isBlockedBrowserAddress(address);
  }
}

/// Carries either sanitized navigation URLs or a URL-policy rejection reason.
class BrowserUrlValidation {
  const BrowserUrlValidation.allowed({
    required this.navigationUri,
    required this.safeUri,
  }) : errorType = null;

  const BrowserUrlValidation.blocked(this.errorType)
    : navigationUri = null,
      safeUri = null;

  final Uri? navigationUri;
  final Uri? safeUri;
  final String? errorType;

  bool get allowed => errorType == null;
}

/// Signals a typed browser-session timeout, cancellation, or validation failure.
class BrowserSessionException with LoggableError implements Exception {
  const BrowserSessionException({
    required this.status,
    required this.errorType,
  });

  const BrowserSessionException.timedOut()
    : status = BrowserNavigationStatus.timedOut,
      errorType = 'timeout';

  const BrowserSessionException.cancelled()
    : status = BrowserNavigationStatus.cancelled,
      errorType = 'cancelled';

  const BrowserSessionException.dialogPending()
    : status = BrowserNavigationStatus.blocked,
      errorType = AppErrorCode.agentBrowserDialogPending;

  final BrowserNavigationStatus status;
  final String errorType;

  @override
  String get errorCode => switch (errorType) {
    'blocked_url_host' => AppErrorCode.agentBrowserHostBlockedOrUnresolved,
    'browser_actions_require_webview_update' =>
      AppErrorCode.agentBrowserWebViewUpdateRequired,
    'timeout' => AppErrorCode.agentBrowserTimedOut,
    'cancelled' => AppErrorCode.agentBrowserCancelled,
    'dialog_pending' => AppErrorCode.agentBrowserDialogPending,
    'browser_session_not_found' => AppErrorCode.agentBrowserSessionNotFound,
    'browser_action_draft_not_found' =>
      AppErrorCode.agentBrowserActionDraftNotFound,
    'browser_engine_unavailable' => AppErrorCode.agentBrowserEngineUnavailable,
    'invalid_field_values' => AppErrorCode.agentBrowserInvalidFieldValues,
    'browser_session_busy' => AppErrorCode.agentBrowserSessionBusy,
    'browser_page_bridge_unavailable' || 'browser_native_reply_invalid' =>
      AppErrorCode.agentBrowserPageBridgeUnavailable,
    'element_not_found' => AppErrorCode.agentBrowserElementNotFound,
    'activation_failed' => AppErrorCode.agentBrowserActivationFailed,
    _ => AppErrorCode.agentBrowserFailureUnclassified,
  };

  @override
  Map<String, LogValue> get fields => {
    'status': LogValue.token(status.jsonName),
  };

  @override
  String toString() => 'BrowserSessionException($errorType)';
}

String? _safeId(String? raw) {
  final value = raw?.trim();
  if (value == null || value.isEmpty || value.length > 80) return null;
  if (!RegExp(r'^[A-Za-z0-9_.:-]+$').hasMatch(value)) return null;
  return value;
}

String _safeElementId(String raw) {
  final value = raw.trim();
  if (value.isEmpty || value.length > 120) return '';
  if (!RegExp(r'^[A-Za-z0-9_.:-]+$').hasMatch(value)) return '';
  return value;
}

Map<String, String> _safeFieldValues(Map<String, String> raw) {
  if (raw.isEmpty || raw.length > 80) {
    throw const BrowserSessionException(
      status: BrowserNavigationStatus.failed,
      errorType: 'invalid_field_values',
    );
  }
  final values = <String, String>{};
  for (final entry in raw.entries) {
    final id = _safeElementId(entry.key);
    final value = _safeFieldValue(entry.value);
    if (id.isEmpty || value == null) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.failed,
        errorType: 'invalid_field_values',
      );
    }
    values[id] = value;
  }
  return values;
}

Set<String> _safeFieldIdSet(Set<String> raw) {
  final values = <String>{};
  for (final rawId in raw.take(80)) {
    final id = _safeElementId(rawId);
    if (id.isNotEmpty) values.add(id);
  }
  return values;
}

Map<String, BrowserFormFieldSensitivity> _safeFieldSensitivity(
  Map<String, BrowserFormFieldSensitivity> raw,
) {
  final values = <String, BrowserFormFieldSensitivity>{};
  for (final entry in raw.entries.take(80)) {
    final id = _safeElementId(entry.key);
    if (id.isEmpty) continue;
    values[id] = entry.value;
  }
  return values;
}

String? _safeFieldValue(String raw) {
  final value = raw.replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]'), '');
  if (value.length > 2000) return null;
  return value;
}

/// Optional richer reads. Implementations must use the guarded isolated world,
/// redact before returning, and bind continuation to document/scope/content.
abstract interface class BrowserStructuredReadSessionEngine {
  Future<Map<String, Object?>> readPage(
    BrowserSession session, {
    required String operation,
    required Map<String, Object?> arguments,
  });
}

/// Optional run-owned tab backend supplied by the tab lane.
abstract interface class BrowserTabSessionEngine {
  Future<Map<String, Object?>> manageTabs(
    BrowserSession session, {
    required String operation,
    String? tabId,
    Uri? url,
  });
}

/// File selection itself discloses bytes. Only the upload lane may construct
/// permits after exact approval, byte verification and destination enforcement.
abstract interface class BrowserUploadSessionEngine {
  String? uploadLimit(String sessionId);
  Future<Map<String, Object?>> inspectUpload(
    BrowserSession session, {
    required String doc,
    required String ref,
  });
  Future<Map<String, Object?>> assignUpload(
    BrowserSession session, {
    required BrowserUploadPermit permit,
  });
}

/// One consumed user draft. The private constructor prevents callers from
/// turning raw page facts into disclosure authority.
final class BrowserUploadPermit {
  BrowserUploadPermit._(this.runId, this.sessionId, this.bindingHash);
  final int runId;
  final String sessionId;
  final String bindingHash;
  Map<String, Object?>? _target;
  BrowserUploadFile? _file;
  bool _used = false;

  Map<String, Object?> get target =>
      Map<String, Object?>.from(jsonDecode(jsonEncode(_target!)) as Map);
  BrowserUploadFile get file => _file!;

  /// Freezes only facts matching the already consumed draft's exact binding.
  void bind({
    required Map<String, Object?> target,
    required BrowserUploadFile file,
  }) {
    final frozen = Map<String, Object?>.from(
      jsonDecode(jsonEncode(target)) as Map,
    );
    final actual = agentExternalActionOperationBindingHash(
      provider: 'browser',
      actionType: AgentExternalActionType.browserSubmit,
      payload: {
        'operation': 'upload',
        'run_id': runId,
        'session_id': sessionId,
        'target': frozen,
        'file': file.metadata,
      },
    );
    if (_used || _file != null || actual != bindingHash) {
      _used = true;
      throw const BrowserUploadException(AppErrorCode.browserUploadChanged);
    }
    _target = Map.unmodifiable(frozen);
    _file = file;
  }
}

/// Rich-read admission reuses the original cancellation and session owner.
extension BrowserStructuredReads on AgentBrowserSessionService {
  /// Observe one bounded page or resume its document-bound continuation.
  Future<BrowserAxSnapshot> _readSnapshot({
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
  }) async {
    final session = _requireSession(sessionId, runId);
    if (continuation != null && _engine is! BrowserContinuationSnapshotEngine) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_snapshot_continuation_unavailable',
      );
    }
    final result = await _guarded(
      sessionId: sessionId,
      timeout: timeout,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: null,
      body: () =>
          continuation != null && _engine is BrowserContinuationSnapshotEngine
          ? (_engine as BrowserContinuationSnapshotEngine).continuationSnapshot(
              session,
              continuation: continuation,
              scopeRef: scopeRef,
              interactiveOnly: interactiveOnly,
              maxChars: maxChars.clamp(200, 50000),
            )
          : _axEngine.snapshot(
              session,
              sinceRev: sinceRev,
              scopeRef: scopeRef,
              interactiveOnly: interactiveOnly,
              maxChars: maxChars.clamp(200, 50000),
              offset: offset.clamp(0, 3000),
            ),
    );
    _unknownPageStates.remove(sessionId);
    final current = _live[sessionId];
    if (current != null) {
      _emitLive(
        current.copyWith(url: safeBrowserUrl(result.url), title: result.title),
      );
    }
    return result;
  }

  /// Resolve coordinates to current indexed targets without granting new authority.
  Future<Map<String, Object?>> coordinateTarget({
    required int runId,
    required String sessionId,
    required String doc,
    required double x,
    required double y,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final session = _requireSession(sessionId, runId);
    final engine = _engine;
    if (engine is! BrowserCoordinateTargetEngine) return {'code': 'NEEDS_USER'};
    return _guarded(
      sessionId: sessionId,
      timeout: null,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: null,
      body: () => (engine as BrowserCoordinateTargetEngine).coordinateTarget(
        session,
        doc: doc,
        x: x,
        y: y,
      ),
    );
  }

  /// Feature facts are actual backend interfaces, not platform guesses.
  Map<String, Object?> featureFacts(String sessionId) => {
    'actions': pageActionsAvailable(sessionId),
    'structured_reads': _engine is BrowserStructuredReadSessionEngine,
    'snapshot_continuation': _engine is BrowserContinuationSnapshotEngine,
    'coordinate_targeting': _engine is BrowserCoordinateTargetEngine,
    'observed_search_find': _engine is BrowserAxSessionEngine,
    'tabs': _engine is BrowserTabSessionEngine,
    'approved_upload':
        _engine is BrowserUploadSessionEngine && uploadLimit(sessionId) == null,
    'upload_limit': uploadLimit(sessionId),
    'native_input': _engine is BrowserInputTransportEngine
        ? (_engine as BrowserInputTransportEngine).inputTransport(sessionId)
        : 'unqualified',
  };

  /// Unsupported reads fail explicitly; they never evaluate arbitrary scripts.
  Future<Map<String, Object?>> readPage({
    required int runId,
    required String sessionId,
    required String operation,
    required Map<String, Object?> arguments,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) {
    final session = _requireSession(sessionId, runId);
    final engine = _engine;
    if (engine is! BrowserStructuredReadSessionEngine) {
      if (operation == 'search' ||
          operation == 'find' ||
          operation == 'extract' && !arguments.containsKey('continuation')) {
        return _readObservedPage(
          runId,
          sessionId,
          operation,
          arguments,
          isCancelled,
          cancellationSignal,
        );
      }
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_feature_unsupported',
      );
    }
    return _guarded(
      sessionId: sessionId,
      timeout: null,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      body: () => (engine as BrowserStructuredReadSessionEngine).readPage(
        session,
        operation: operation,
        arguments: arguments,
      ),
    );
  }
}

extension _ObservedBrowserReads on AgentBrowserSessionService {
  Future<Map<String, Object?>> _readObservedPage(
    int runId,
    String sessionId,
    String operation,
    Map<String, Object?> args,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  ) async {
    final page = await snapshot(
      runId: runId,
      sessionId: sessionId,
      scopeRef: args['scope_ref'] as String?,
      maxChars: 50000,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
    );
    final limit = (args['max_results'] as int? ?? 25).clamp(1, 100);
    final result = <String, Object?>{
      'doc': page.doc,
      'rev': page.rev,
      'url': page.toToolJson()['url'],
      'partial': true,
      'truncated': page.truncated,
      'scope_ref': args['scope_ref'],
      'limits':
          'Search/count covers the bounded observation, not every page element.',
    };
    if (operation == 'search') {
      final query = args['text'] as String;
      final sensitive = args['case_sensitive'] == true;
      final source = sensitive ? page.text : page.text.toLowerCase();
      final needle = sensitive ? query : query.toLowerCase();
      final context = (args['context_chars'] as int? ?? 150).clamp(0, 500);
      final matches = <Map<String, Object?>>[];
      var offset = 0;
      while (matches.length < limit) {
        final index = source.indexOf(needle, offset);
        if (index < 0) break;
        final end = index + query.length;
        matches.add({
          'offset': index,
          'text': page.text.substring(
            (index - context).clamp(0, page.text.length),
            (end + context).clamp(0, page.text.length),
          ),
        });
        offset = end;
      }
      return {...result, 'matches': matches, 'count': matches.length};
    }
    final attrs = (args['attributes'] as List? ?? const []).cast<String>();
    if (attrs.any((key) => key == 'href' || key == 'src')) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_feature_unsupported',
      );
    }
    final matches = page.nodes
        .where(
          (node) =>
              node.view != 'hidden' &&
              node.sensitive == null &&
              (args['role'] == null || node.role == args['role']) &&
              (args['name'] == null ||
                  node.name.contains(args['name'] as String)),
        )
        .toList();
    final rows = [
      for (final node in matches.take(limit))
        {
          'ref': node.ref,
          'role': node.role,
          'name': node.name,
          if (attrs.contains('checked')) 'checked': node.checked,
          if (attrs.contains('disabled')) 'disabled': node.disabled,
          if (attrs.contains('value') && node.value != null)
            'value': node.value,
          if (attrs.contains('hint') && node.hint != null) 'hint': node.hint,
        },
    ];
    return {
      ...result,
      'rows': rows,
      'count': rows.length,
      'total': matches.length,
      'truncated': page.truncated || matches.length > limit,
    };
  }
}

/// Guard facts stay outside the capability's model-visible JSON payload.
/// They grant no page authority and contain only refs, keyed hashes and counts.
class BrowserGuardedCapabilityResult extends AgentCapabilityResult {
  BrowserGuardedCapabilityResult({
    required super.data,
    required Map<String, String> targetIdentities,
    required this.interactiveNodeCount,
  }) : targetIdentities = Map.unmodifiable(targetIdentities);

  final Map<String, String> targetIdentities;
  final int interactiveNodeCount;

  /// Separate loop metadata; this map is never part of the model content.
  Map<String, Object?> get guardData => {
    'session_id': data['session_id'],
    'target_identities': targetIdentities,
    'interactive_node_count': interactiveNodeCount,
  };
}

/// Keeps private run hashes with the browser session owner.
extension BrowserRunProgressHashes on AgentBrowserSessionService {
  Future<void> _retireRunProgressHash(
    int runId, {
    required bool preserveTakeover,
  }) async {
    try {
      await _closeRunSessionsBounded(runId, preserveTakeover: preserveTakeover);
    } finally {
      // Runtime cleanup ends the run. Closing a view alone must keep its key.
      _progressHashes.remove(runId);
    }
  }

  /// Hides low-entropy page facts with a random key shared only within this run.
  /// Keys never leave memory and survive tool-level close until run cleanup.
  String progressDigest({required String sessionId, required Object? facts}) {
    final session = _sessions[sessionId];
    if (session == null) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.failed,
        errorType: 'browser_session_not_found',
      );
    }
    final runId = session.runId;
    if (!_progressHashes.containsKey(runId)) {
      final random = Random.secure();
      _progressHashes[runId] = Hmac(
        sha256,
        List.generate(32, (_) => random.nextInt(256)),
      );
    }
    return _progressHashes[runId]!
        .convert(utf8.encode(jsonEncode(facts)))
        .toString();
  }
}

/// Engines that retain document-bound snapshot paging state.
abstract interface class BrowserContinuationSnapshotEngine {
  Future<BrowserAxSnapshot> continuationSnapshot(
    BrowserSession session, {
    required Map<String, Object?> continuation,
    String? scopeRef,
    bool interactiveOnly = false,
    int maxChars = 12000,
  });
}

/// Resolves a viewport point to an already indexed, safe current-page ref.
abstract interface class BrowserCoordinateTargetEngine {
  Future<Map<String, Object?>> coordinateTarget(
    BrowserSession session, {
    required String doc,
    required double x,
    required double y,
  });
}

/// Reports transport facts without claiming platform qualification.
abstract interface class BrowserInputTransportEngine {
  String inputTransport(String sessionId);
}

// Tab operations use the existing run, takeover and download owners.
mixin _AgentBrowserTabs
    on _AgentBrowserLiveController, _AgentBrowserProfileManager {
  BrowserSession _requireSession(String sessionId, int runId);
  BrowserUrlValidation Function(String)? get _testUrlPolicy;
  BrowserAxSessionEngine get _axEngine;

  /// Changes tabs under the same run, takeover and Stop checks as actions.
  Future<Map<String, Object?>> tabs({
    required int runId,
    required String sessionId,
    required String action,
    String? url,
    String? tabId,
    bool activate = true,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final session = _requireSession(sessionId, runId);
    final engine = _engine;
    if (engine is! BrowserTabsSessionEngine) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'popup_unsupported',
      );
    }
    Uri? target;
    if (action == 'open') {
      final validation = (_testUrlPolicy ?? BrowserUrlPolicy.validate)(
        url ?? '',
      );
      if (!validation.allowed) {
        throw BrowserSessionException(
          status: BrowserNavigationStatus.blocked,
          errorType: validation.errorType ?? 'invalid_url',
        );
      }
      target = validation.navigationUri;
    }
    return _guarded(
      sessionId: sessionId,
      timeout: null,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: () => closeSession(sessionId),
      body: () async {
        if (action == 'close') await _settleDownloadPublications(sessionId);
        final result = await (engine as BrowserTabsSessionEngine).tabs(
          session,
          action: action,
          url: target,
          tabId: tabId,
          activate: activate,
        );
        if (engine is BrowserActiveTabLiveEngine) {
          final selection = (engine as BrowserActiveTabLiveEngine)
              .currentLiveTabSelection(sessionId);
          if (selection != null) {
            _applyLiveSelection(
              sessionId,
              selection,
              engine as BrowserActiveTabLiveEngine,
            );
          }
        }
        return result;
      },
    );
  }

  /// Tab facts contain IDs and bounded policy metadata, never authority.
  Map<String, Object?> tabMetadata(String sessionId) =>
      _engine is BrowserTabsSessionEngine
      ? (_engine as BrowserTabsSessionEngine).tabMetadata(sessionId)
      : const {};

  Future<bool> answerDialog({
    required int runId,
    required String sessionId,
    required bool accept,
    String? promptText,
    String? tabId,
    String? pageId,
    String? dialogId,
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
        if (_engine is BrowserTabsSessionEngine) {
          if (tabId == null || pageId == null || dialogId == null) {
            throw const BrowserSessionException(
              status: BrowserNavigationStatus.blocked,
              errorType: 'browser_dialog_changed',
            );
          }
          return (_engine as BrowserTabsSessionEngine).answerTabDialog(
            session,
            tabId: tabId,
            pageId: pageId,
            dialogId: dialogId,
            accept: accept,
            promptText: promptText,
          );
        }
        return _axEngine.answerDialog(
          session,
          accept: accept,
          promptText: promptText,
        );
      },
    );
  }
}

BrowserUploadFileReader _scopedBrowserUploadReader(
  Ref ref,
  LocalDataIdentity identity,
) {
  final liveRef = ref.read(identityPinnedReaderProvider(identity));
  return (call, path) async {
    final turn = ref
        .read(runtimeRunContextRegistryProvider)
        .lookup(call.run.id);
    if (turn == null) {
      throw const BrowserUploadException(
        AppErrorCode.agentRuntimeContextMissing,
      );
    }
    final files = await liveRef.readFuture(workspaceFileStoreProvider);
    return BrowserUploadFile.readWorkspace(
      store: files,
      scope: turn.workspace,
      path: path,
      checkCurrent: () {
        call.throwIfCancelled();
        turn.token.throwIfCancelled();
      },
    );
  };
}

/// Keeps binary assignment under the existing run, takeover and Stop owner.
extension BrowserApprovedUploads on AgentBrowserSessionService {
  /// A typed limit does not open a picker or disclose a file.
  String? uploadLimit(String sessionId) => _engine is BrowserUploadSessionEngine
      ? (_engine as BrowserUploadSessionEngine).uploadLimit(sessionId)
      : AppErrorCode.browserUploadTakeoverRequired;

  /// Resolves an exact current file input without sending file bytes.
  Future<Map<String, Object?>> inspectUpload({
    required int runId,
    required String sessionId,
    required String doc,
    required String ref,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) {
    final session = _requireSession(sessionId, runId);
    return _guarded(
      sessionId: sessionId,
      timeout: null,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: () => closeSession(sessionId),
      body: () => (_engine as BrowserUploadSessionEngine).inspectUpload(
        session,
        doc: doc,
        ref: ref,
      ),
    );
  }

  /// Claims approval before any preparation, so refusals spend it too.
  Future<BrowserUploadPermit> consumeUploadDraft({
    required AgentRunRepository repository,
    required int runId,
    required String sessionId,
    required String draftId,
    required String confirmationToken,
  }) async {
    final approval = await repository.lookupConfirmedExternalActionDraft(
      runId: runId,
      draftId: draftId,
      confirmationToken: confirmationToken,
      provider: 'browser',
      actionType: AgentExternalActionType.browserSubmit,
    );
    final binding = approval.draft?.operationBindingHash;
    if (!approval.allowed ||
        binding == null ||
        approval.draft?.context['operation'] != 'upload') {
      throw const BrowserUploadException(AppErrorCode.browserUploadChanged);
    }
    final consumed = await repository.markExternalActionDraftExecuting(
      runId: runId,
      draftId: draftId,
      confirmationToken: confirmationToken,
      provider: 'browser',
      actionType: AgentExternalActionType.browserSubmit,
      requiredOperationBindingHash: binding,
    );
    if (!consumed.applied) {
      throw const BrowserUploadException(AppErrorCode.browserUploadChanged);
    }
    _requireSession(sessionId, runId);
    return BrowserUploadPermit._(runId, sessionId, binding);
  }

  /// A sealed, consumed and byte-bound permit is the sink's only input.
  Future<Map<String, Object?>> assignUpload({
    required BrowserUploadPermit permit,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) {
    if (permit._used) {
      throw const BrowserUploadException(AppErrorCode.browserUploadChanged);
    }
    // Even preparation/session refusal consumes the grant.
    permit._used = true;
    final session = _requireSession(permit.sessionId, permit.runId);
    if (permit._target == null || permit._file == null) {
      throw const BrowserUploadException(AppErrorCode.browserUploadChanged);
    }
    return _guarded(
      sessionId: permit.sessionId,
      timeout: null,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      abort: () => closeSession(permit.sessionId),
      body: () => (_engine as BrowserUploadSessionEngine).assignUpload(
        session,
        permit: permit,
      ),
    );
  }
}
