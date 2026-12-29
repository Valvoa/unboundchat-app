// SPDX-License-Identifier: MIT
const agentBrowserRecoveryMetadataKey = 'agentBrowserRecovery';
const agentBrowserRecoveryResultKey = 'browser_recovery';
const agentBrowserRecoveryMetadataVersion = 1;

enum AgentBrowserRecoveryStatus {
  pending,
  resolved;

  String get jsonName => switch (this) {
    AgentBrowserRecoveryStatus.pending => 'pending',
    AgentBrowserRecoveryStatus.resolved => 'resolved',
  };

  static AgentBrowserRecoveryStatus? fromJson(Object? value) {
    final text = value?.toString().trim();
    for (final status in values) {
      if (status.jsonName == text || status.name == text) return status;
    }
    return null;
  }
}

enum AgentBrowserBlockedReason {
  loginRequired,
  captchaRequired,
  unsupportedPage,
  navigationTimeout,
  ambiguousTarget,
  missingUserInput,
  manualInputRequired;

  String get jsonName => switch (this) {
    AgentBrowserBlockedReason.loginRequired => 'login_required',
    AgentBrowserBlockedReason.captchaRequired => 'captcha_required',
    AgentBrowserBlockedReason.unsupportedPage => 'unsupported_page',
    AgentBrowserBlockedReason.navigationTimeout => 'navigation_timeout',
    AgentBrowserBlockedReason.ambiguousTarget => 'ambiguous_target',
    AgentBrowserBlockedReason.missingUserInput => 'missing_user_input',
    AgentBrowserBlockedReason.manualInputRequired => 'manual_input_required',
  };

  static AgentBrowserBlockedReason? fromJson(Object? value) {
    final text = value?.toString().trim();
    for (final reason in values) {
      if (reason.jsonName == text || reason.name == text) return reason;
    }
    return null;
  }
}

enum AgentBrowserRecoveryAction {
  openBrowser,
  chooseTarget,
  attachMissingInfo,
  tryHttpFetchFallback;

  String get jsonName => switch (this) {
    AgentBrowserRecoveryAction.openBrowser => 'open_browser',
    AgentBrowserRecoveryAction.chooseTarget => 'choose_target',
    AgentBrowserRecoveryAction.attachMissingInfo => 'attach_missing_info',
    AgentBrowserRecoveryAction.tryHttpFetchFallback =>
      'try_http_fetch_fallback',
  };

  static AgentBrowserRecoveryAction? fromJson(Object? value) {
    final text = value?.toString().trim();
    for (final action in values) {
      if (action.jsonName == text || action.name == text) return action;
    }
    return null;
  }
}

class AgentBrowserRecovery {
  const AgentBrowserRecovery({
    required this.status,
    required this.reason,
    required this.action,
    required this.createdAt,
    this.id,
    this.capabilityName,
    this.sessionId,
    this.host,
    this.path,
    this.targetId,
    this.targetCount,
    this.fieldCount,
    this.linkCount,
    this.statusCode,
    this.timedOut = false,
    this.fallbackUrl,
    this.resolvedAt,
    this.feedbackByteCount,
  });

  factory AgentBrowserRecovery.pending({
    required AgentBrowserBlockedReason reason,
    required AgentBrowserRecoveryAction action,
    DateTime? createdAt,
    String? id,
    String? capabilityName,
    String? sessionId,
    String? host,
    String? path,
    String? targetId,
    int? targetCount,
    int? fieldCount,
    int? linkCount,
    int? statusCode,
    bool timedOut = false,
    Uri? fallbackUrl,
  }) {
    return AgentBrowserRecovery(
      id: _safeToken(id, maxChars: 80),
      status: AgentBrowserRecoveryStatus.pending,
      reason: reason,
      action: action,
      capabilityName: _safeToken(capabilityName, maxChars: 120),
      sessionId: _safeToken(sessionId, maxChars: 80),
      host: _safeHost(host),
      path: _safePath(path),
      targetId: _safeToken(targetId, maxChars: 120),
      targetCount: _safeNonNegativeInt(targetCount),
      fieldCount: _safeNonNegativeInt(fieldCount),
      linkCount: _safeNonNegativeInt(linkCount),
      statusCode: _safeStatusCode(statusCode),
      timedOut: timedOut,
      fallbackUrl: _safeFallbackUrl(fallbackUrl),
      createdAt: (createdAt ?? DateTime.now()).toUtc(),
    );
  }

  final String? id;
  final AgentBrowserRecoveryStatus status;
  final AgentBrowserBlockedReason reason;
  final AgentBrowserRecoveryAction action;
  final String? capabilityName;
  final String? sessionId;
  final String? host;
  final String? path;
  final String? targetId;
  final int? targetCount;
  final int? fieldCount;
  final int? linkCount;
  final int? statusCode;
  final bool timedOut;
  final Uri? fallbackUrl;
  final DateTime createdAt;
  final DateTime? resolvedAt;
  final int? feedbackByteCount;

  bool get isPending => status == AgentBrowserRecoveryStatus.pending;

  AgentBrowserRecovery copyWith({
    String? id,
    AgentBrowserRecoveryStatus? status,
    AgentBrowserBlockedReason? reason,
    AgentBrowserRecoveryAction? action,
    String? capabilityName,
    String? sessionId,
    String? host,
    String? path,
    String? targetId,
    int? targetCount,
    int? fieldCount,
    int? linkCount,
    int? statusCode,
    bool? timedOut,
    Uri? fallbackUrl,
    DateTime? createdAt,
    DateTime? resolvedAt,
    int? feedbackByteCount,
  }) {
    return AgentBrowserRecovery(
      id: _safeToken(id ?? this.id, maxChars: 80),
      status: status ?? this.status,
      reason: reason ?? this.reason,
      action: action ?? this.action,
      capabilityName: _safeToken(
        capabilityName ?? this.capabilityName,
        maxChars: 120,
      ),
      sessionId: _safeToken(sessionId ?? this.sessionId, maxChars: 80),
      host: _safeHost(host ?? this.host),
      path: _safePath(path ?? this.path),
      targetId: _safeToken(targetId ?? this.targetId, maxChars: 120),
      targetCount: _safeNonNegativeInt(targetCount ?? this.targetCount),
      fieldCount: _safeNonNegativeInt(fieldCount ?? this.fieldCount),
      linkCount: _safeNonNegativeInt(linkCount ?? this.linkCount),
      statusCode: _safeStatusCode(statusCode ?? this.statusCode),
      timedOut: timedOut ?? this.timedOut,
      fallbackUrl: _safeFallbackUrl(fallbackUrl ?? this.fallbackUrl),
      createdAt: (createdAt ?? this.createdAt).toUtc(),
      resolvedAt: resolvedAt?.toUtc() ?? this.resolvedAt,
      feedbackByteCount: _safeNonNegativeInt(
        feedbackByteCount ?? this.feedbackByteCount,
      ),
    );
  }

  AgentBrowserRecovery markResolved({DateTime? now, int? feedbackByteCount}) {
    return copyWith(
      status: AgentBrowserRecoveryStatus.resolved,
      resolvedAt: now ?? DateTime.now(),
      feedbackByteCount: feedbackByteCount,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'version': agentBrowserRecoveryMetadataVersion,
      if (id != null) 'id': id,
      'status': status.jsonName,
      'reason': reason.jsonName,
      'action': action.jsonName,
      if (capabilityName != null) 'capability_name': capabilityName,
      if (sessionId != null) 'session_id': sessionId,
      if (host != null) 'host': host,
      if (path != null) 'path': path,
      if (targetId != null) 'target_id': targetId,
      if (targetCount != null) 'target_count': targetCount,
      if (fieldCount != null) 'field_count': fieldCount,
      if (linkCount != null) 'link_count': linkCount,
      if (statusCode != null) 'status_code': statusCode,
      if (timedOut) 'timed_out': true,
      'created_at': createdAt.toUtc().toIso8601String(),
      if (resolvedAt != null)
        'resolved_at': resolvedAt!.toUtc().toIso8601String(),
      if (feedbackByteCount != null) 'feedback_byte_count': feedbackByteCount,
    };
  }

  Map<String, dynamic> toCapabilityResultJson() {
    final json = toJson();
    final safeFallbackUrl = _safeFallbackUrl(fallbackUrl);
    if (safeFallbackUrl != null) {
      json['fallback_url'] = safeFallbackUrl.toString();
      json['fallback_available'] = true;
    }
    return json;
  }

  static AgentBrowserRecovery? fromRunMetadata(Map<String, dynamic>? metadata) {
    return tryFromJson(metadata?[agentBrowserRecoveryMetadataKey]);
  }

  static AgentBrowserRecovery? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final version = _intValue(raw['version']);
    if (version != agentBrowserRecoveryMetadataVersion) return null;
    final status = AgentBrowserRecoveryStatus.fromJson(raw['status']);
    final reason = AgentBrowserBlockedReason.fromJson(raw['reason']);
    final action = AgentBrowserRecoveryAction.fromJson(raw['action']);
    final createdAt = _dateValue(raw['created_at']);
    if (status == null ||
        reason == null ||
        action == null ||
        createdAt == null) {
      return null;
    }
    return AgentBrowserRecovery(
      id: _safeToken(raw['id'], maxChars: 80),
      status: status,
      reason: reason,
      action: action,
      capabilityName: _safeToken(raw['capability_name'], maxChars: 120),
      sessionId: _safeToken(raw['session_id'], maxChars: 80),
      host: _safeHost(raw['host']),
      path: _safePath(raw['path']),
      targetId: _safeToken(raw['target_id'], maxChars: 120),
      targetCount: _safeNonNegativeInt(_intValue(raw['target_count'])),
      fieldCount: _safeNonNegativeInt(_intValue(raw['field_count'])),
      linkCount: _safeNonNegativeInt(_intValue(raw['link_count'])),
      statusCode: _safeStatusCode(_intValue(raw['status_code'])),
      timedOut: raw['timed_out'] == true,
      createdAt: createdAt,
      resolvedAt: _dateValue(raw['resolved_at']),
      feedbackByteCount: _safeNonNegativeInt(
        _intValue(raw['feedback_byte_count']),
      ),
    );
  }

  static AgentBrowserRecovery? fromCapabilityResult({
    required String capabilityName,
    required Map<String, dynamic> data,
    DateTime? now,
  }) {
    // Local-file and malformed URL failures need a tool correction, not a
    // browser session or a request to attach the same file again.
    final browser =
        capabilityName.startsWith('agent_browser_') ||
        capabilityName.startsWith('v2_browser_');
    final httpPage =
        capabilityName == 'v2_web_extract_url' &&
        _safeFallbackUrl(_uriValue(data['url'])) != null;
    if (!browser && !httpPage) return null;
    if (const {
      'missing_url',
      'absolute_url_required',
      'invalid_url',
      'unsupported_url_scheme',
      'missing_url_host',
    }.contains(data['error_type'] ?? data['blocked_reason'])) {
      return null;
    }
    final rawNested = data[agentBrowserRecoveryResultKey];
    final nested = tryFromJson(rawNested);
    if (nested != null) {
      final nestedFallback = rawNested is Map
          ? _safeFallbackUrl(_uriValue(rawNested['fallback_url']))
          : null;
      return nested.copyWith(
        capabilityName: capabilityName,
        fallbackUrl: nestedFallback,
      );
    }
    final taxonomy = AgentBrowserRecoveryTaxonomy.classify(
      errorType: data['error_type'] ?? data['blocked_reason'],
      navigationStatus: data['navigation_status'],
      timedOut: data['timed_out'] == true,
    );
    if (taxonomy == null) return null;
    final fallbackUrl = _safeFallbackUrl(_uriValue(data['fallback_url']));
    final safeUrl = _safeFallbackUrl(_uriValue(data['url']));
    return AgentBrowserRecovery.pending(
      reason: taxonomy,
      action: AgentBrowserRecoveryTaxonomy.actionFor(
        taxonomy,
        hasHttpFallback: fallbackUrl != null || safeUrl != null,
      ),
      capabilityName: capabilityName,
      sessionId: data['session_id']?.toString(),
      host: data['host']?.toString() ?? safeUrl?.host,
      path: data['path']?.toString() ?? safeUrl?.path,
      targetId:
          data['target_id']?.toString() ??
          data['target_element_id']?.toString() ??
          data['target_form_id']?.toString(),
      targetCount:
          _intValue(data['target_count']) ??
          _intValue(data['available_action_count']) ??
          _intValue(data['returned_count']),
      fieldCount:
          _intValue(data['field_count']) ?? _intValue(data['form_field_count']),
      linkCount: _intValue(data['link_count']),
      statusCode: _intValue(data['status_code']),
      timedOut: data['timed_out'] == true,
      fallbackUrl: fallbackUrl ?? safeUrl,
      createdAt: now,
    );
  }
}

class AgentBrowserRecoveryTaxonomy {
  const AgentBrowserRecoveryTaxonomy._();

  static AgentBrowserBlockedReason? classify({
    Object? errorType,
    Object? navigationStatus,
    bool timedOut = false,
  }) {
    final error = _safeErrorToken(errorType);
    final navigation = _safeErrorToken(navigationStatus);
    if (timedOut || navigation == 'timed_out' || error == 'timeout') {
      return AgentBrowserBlockedReason.navigationTimeout;
    }
    return switch (error) {
      'login_required' ||
      'auth_required' ||
      'authentication_required' ||
      'signin_required' => AgentBrowserBlockedReason.loginRequired,
      'captcha_required' ||
      'captcha_detected' ||
      'recaptcha_required' ||
      'hcaptcha_required' ||
      'anti_bot_required' ||
      'anti-bot_required' => AgentBrowserBlockedReason.captchaRequired,
      'browser_engine_unavailable' ||
      'unsupported_browser_engine' ||
      'unsupported_js_engine' ||
      'unsupported_javascript' ||
      'unsupported_browser_page' ||
      'unsupported_page' ||
      'unsupported_url_scheme' ||
      'missing_url_host' ||
      'url_userinfo_not_allowed' ||
      'blocked_url_host' ||
      'unsafe_link_target' => AgentBrowserBlockedReason.unsupportedPage,
      'browser_link_not_found' ||
      'browser_submit_control_not_found' ||
      'browser_control_not_high_risk' ||
      'browser_submit_target_changed' ||
      'invalid_link_id' ||
      'invalid_control_id' ||
      'cross_domain_requires_confirmation' ||
      'cross_domain_navigation' ||
      'navigation_page_limit_reached' ||
      'same_domain_hop_limit_reached' =>
        AgentBrowserBlockedReason.ambiguousTarget,
      'missing_url' ||
      'absolute_url_required' ||
      'invalid_url' ||
      'invalid_field_values' ||
      'invalid_sensitive_field_ids' ||
      'browser_field_not_found' ||
      'browser_action_draft_not_found' ||
      'invalid_draft_id' => AgentBrowserBlockedReason.missingUserInput,
      'prohibited_browser_field_value' ||
      'external_confirmation_required' ||
      'invalid_confirmation' => AgentBrowserBlockedReason.manualInputRequired,
      _ => null,
    };
  }

  static AgentBrowserRecoveryAction actionFor(
    AgentBrowserBlockedReason reason, {
    bool hasHttpFallback = false,
  }) {
    return switch (reason) {
      AgentBrowserBlockedReason.loginRequired ||
      AgentBrowserBlockedReason.captchaRequired ||
      AgentBrowserBlockedReason.manualInputRequired =>
        AgentBrowserRecoveryAction.openBrowser,
      AgentBrowserBlockedReason.ambiguousTarget =>
        AgentBrowserRecoveryAction.chooseTarget,
      AgentBrowserBlockedReason.missingUserInput =>
        AgentBrowserRecoveryAction.attachMissingInfo,
      AgentBrowserBlockedReason.unsupportedPage ||
      AgentBrowserBlockedReason.navigationTimeout =>
        hasHttpFallback
            ? AgentBrowserRecoveryAction.tryHttpFetchFallback
            : AgentBrowserRecoveryAction.attachMissingInfo,
    };
  }
}

Map<String, dynamic> browserRecoveryResultFields({
  required AgentBrowserBlockedReason reason,
  required AgentBrowserRecoveryAction action,
  String? capabilityName,
  String? sessionId,
  String? host,
  String? path,
  String? targetId,
  int? targetCount,
  int? fieldCount,
  int? linkCount,
  int? statusCode,
  bool timedOut = false,
  Uri? fallbackUrl,
  DateTime? now,
}) {
  final recovery = AgentBrowserRecovery.pending(
    reason: reason,
    action: action,
    capabilityName: capabilityName,
    sessionId: sessionId,
    host: host,
    path: path,
    targetId: targetId,
    targetCount: targetCount,
    fieldCount: fieldCount,
    linkCount: linkCount,
    statusCode: statusCode,
    timedOut: timedOut,
    fallbackUrl: fallbackUrl,
    createdAt: now,
  );
  return {
    'browser_recovery_status': recovery.status.jsonName,
    'browser_recovery_reason': recovery.reason.jsonName,
    'browser_recovery_action': recovery.action.jsonName,
    if (recovery.fallbackUrl != null) 'fallback_available': true,
    agentBrowserRecoveryResultKey: recovery.toCapabilityResultJson(),
  };
}

String? _safeToken(Object? raw, {required int maxChars}) {
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty || value.length > maxChars) return null;
  if (!RegExp(r'^[A-Za-z0-9_.:-]+$').hasMatch(value)) return null;
  return value;
}

String? _safeHost(Object? raw) {
  final value = raw?.toString().trim().toLowerCase();
  if (value == null || value.isEmpty || value.length > 253) return null;
  if (!RegExp(r'^[a-z0-9.-]+$').hasMatch(value)) return null;
  return value;
}

String? _safePath(Object? raw) {
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty || value == '/') return null;
  if (value.contains('?') || value.contains('#')) return null;
  final collapsed = value
      .replaceAll(RegExp(r'[\x00-\x1F\x7F]+'), '')
      .replaceAll(RegExp(r'\s+'), '%20');
  if (collapsed.isEmpty || collapsed.length > 240) return null;
  return collapsed.startsWith('/') ? collapsed : '/$collapsed';
}

Uri? _safeFallbackUrl(Uri? uri) {
  if (uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty) return null;
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return null;
  if (uri.hasQuery || uri.hasFragment) return null;
  final host = _safeHost(uri.host);
  if (host == null) return null;
  return Uri(
    scheme: scheme,
    host: host,
    port: _explicitPort(uri),
    path: _safePath(uri.path) ?? '',
  );
}

Uri? _uriValue(Object? raw) {
  if (raw is Uri) return raw;
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty || value.length > 2048) return null;
  return Uri.tryParse(value);
}

int? _explicitPort(Uri uri) {
  if (!uri.hasPort) return null;
  final defaultPort = uri.scheme.toLowerCase() == 'https' ? 443 : 80;
  return uri.port == defaultPort ? null : uri.port;
}

int? _safeNonNegativeInt(int? value) {
  if (value == null || value < 0) return null;
  return value > 1000000 ? 1000000 : value;
}

int? _safeStatusCode(int? value) {
  if (value == null || value < 100 || value > 999) return null;
  return value;
}

int? _intValue(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value);
  return null;
}

DateTime? _dateValue(Object? value) {
  final text = value?.toString();
  if (text == null || text.isEmpty) return null;
  return DateTime.tryParse(text)?.toUtc();
}

String? _safeErrorToken(Object? raw) {
  final value = raw?.toString().trim().toLowerCase();
  if (value == null || value.isEmpty) return null;
  final sanitized = value.replaceAll(RegExp(r'[^a-z0-9_.$-]'), '_');
  return sanitized.isEmpty ? null : sanitized;
}
