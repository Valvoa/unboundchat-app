// SPDX-License-Identifier: MIT
const agentPermissionsMetadataKey = 'agentPermissions';
const agentObservedUrlDigestsMetadataKey = 'agentObservedUrlDigests';

/// `urlProvenance` value on a pending approval preview whose URL the model
/// built itself: it appeared in neither the user's task nor any tool result.
/// Only these approvals tell the user the agent wrote the address.
const agentUrlProvenanceModelBuilt = 'model_built';

enum AgentAutonomyMode {
  askEveryTime,
  semiAutonomous,
  fullyAutonomous;

  String get jsonName => switch (this) {
    askEveryTime => 'ask_every_time',
    semiAutonomous => 'semi_autonomous',
    fullyAutonomous => 'fully_autonomous',
  };

  static AgentAutonomyMode? tryFromJson(Object? value) {
    if (value is! String) return null;
    for (final mode in values) {
      if (value == mode.jsonName || value == mode.name) return mode;
    }
    return null;
  }
}

enum AgentPermissionCategory {
  workspaceMetadataList,
  workspaceContentRead,
  workspaceArtifactWrite,
  projectVaultRead,
  projectVaultWrite,
  webSearch,
  urlFetch,
  exportShare,
  connectorMetadataRead,
  connectorContentRead,
  connectorExternalWrite,
  browserInspect,
  browserInteract,
  browserSubmit,
  ocrImageExtraction,
  memoryRead,
  memoryWrite,
  historyRead,
  sshAccess,
  codeExecution,
  deviceNotification,
  mcpToolCall,
}

enum AgentPermissionDecision { allow, deny, needsConfirmation }

const _askEveryTimeGrants = <AgentPermissionCategory>{
  AgentPermissionCategory.workspaceMetadataList,
  AgentPermissionCategory.workspaceContentRead,
  AgentPermissionCategory.projectVaultRead,
  AgentPermissionCategory.historyRead,
  AgentPermissionCategory.memoryRead,
};

/// A fixed seed table. SSH still uses its separate per-chat grant at runtime.
final Map<AgentAutonomyMode, Set<AgentPermissionCategory>> agentAutonomyGrants =
    Map.unmodifiable({
      AgentAutonomyMode.askEveryTime: Set.unmodifiable(_askEveryTimeGrants),
      AgentAutonomyMode.semiAutonomous: Set.unmodifiable(
        AgentPermissionCategory.values,
      ),
      AgentAutonomyMode.fullyAutonomous: Set.unmodifiable(
        AgentPermissionCategory.values,
      ),
    });

AgentPermissionState agentPermissionStateForAutonomy(AgentAutonomyMode mode) {
  final grants = agentAutonomyGrants[mode]!;
  return AgentPermissionState(
    autonomy: mode,
    grants: grants,
    askFirst: AgentPermissionCategory.values.toSet().difference(grants),
  );
}

extension AgentPermissionCategoryJson on AgentPermissionCategory {
  String get jsonName {
    return switch (this) {
      AgentPermissionCategory.workspaceMetadataList =>
        'workspace_metadata_list',
      AgentPermissionCategory.workspaceContentRead => 'workspace_content_read',
      AgentPermissionCategory.workspaceArtifactWrite =>
        'workspace_artifact_write',
      AgentPermissionCategory.projectVaultRead => 'project_vault_read',
      AgentPermissionCategory.projectVaultWrite => 'project_vault_write',
      AgentPermissionCategory.webSearch => 'web_search',
      AgentPermissionCategory.urlFetch => 'url_fetch',
      AgentPermissionCategory.exportShare => 'export_share',
      AgentPermissionCategory.connectorMetadataRead =>
        'connector_metadata_read',
      AgentPermissionCategory.connectorContentRead => 'connector_content_read',
      AgentPermissionCategory.connectorExternalWrite =>
        'connector_external_write',
      AgentPermissionCategory.browserInspect => 'browser_inspect',
      AgentPermissionCategory.browserInteract => 'browser_interact',
      AgentPermissionCategory.browserSubmit => 'browser_submit',
      AgentPermissionCategory.ocrImageExtraction => 'ocr_image_extraction',
      AgentPermissionCategory.memoryRead => 'memory_read',
      AgentPermissionCategory.memoryWrite => 'memory_write',
      AgentPermissionCategory.historyRead => 'history_read',
      AgentPermissionCategory.sshAccess => 'ssh_access',
      AgentPermissionCategory.codeExecution => 'code_execution',
      AgentPermissionCategory.deviceNotification => 'device_notification',
      AgentPermissionCategory.mcpToolCall => 'mcp_tool_call',
    };
  }

  /// Every category is permissive by default except irreversible external
  /// actions. URL fetches add host-scoped checks in AgentPermissionService.
  bool get allowsByDefault {
    return this != AgentPermissionCategory.connectorExternalWrite &&
        this != AgentPermissionCategory.browserSubmit;
  }
}

AgentPermissionCategory? agentPermissionCategoryFromJson(String? value) {
  for (final category in AgentPermissionCategory.values) {
    if (category.jsonName == value || category.name == value) {
      return category;
    }
  }
  return null;
}

String? sanitizeAgentPermissionScope(Object? raw) {
  final value = raw?.toString().trim().toLowerCase();
  if (value == null || value.isEmpty || value.length > 253) return null;
  for (var index = 0; index < value.length; index++) {
    final code = value.codeUnitAt(index);
    final allowed =
        (code >= 0x30 && code <= 0x39) ||
        (code >= 0x61 && code <= 0x7a) ||
        code == 0x2d ||
        code == 0x2e ||
        code == 0x3a ||
        code == 0x5f;
    if (!allowed) return null;
  }
  return value;
}

class AgentPermissionRequest {
  /// Durable permission policy, separate from the live wait watchdog.
  static const maximumWait = Duration(hours: 24);

  const AgentPermissionRequest({
    required this.category,
    required this.capabilityName,
    required this.requestedAt,
    this.scope,
    DateTime? expiresAt,
    DateTime? lastObservedAt,
    Duration? remainingAtLastObservation,
    this.backwardJumps = 0,
  }) : _expiresAt = expiresAt,
       _lastObservedAt = lastObservedAt,
       _remainingAtLastObservation = remainingAtLastObservation;

  final AgentPermissionCategory category;
  final String capabilityName;
  final DateTime requestedAt;
  final DateTime? _expiresAt;
  final DateTime? _lastObservedAt;
  final Duration? _remainingAtLastObservation;
  final int backwardJumps;

  DateTime get lastObservedAt => (_lastObservedAt ?? requestedAt).toUtc();
  Duration get remainingAtLastObservation =>
      _remainingAtLastObservation ?? expiresAt.difference(lastObservedAt);

  /// Wall time cannot add credit. Three backward observations fail closed.
  /// Forward jumps may consume the budget early, including across restarts.
  AgentPermissionRequest observe(DateTime time) {
    final now = time.toUtc();
    final backward = now.isBefore(lastObservedAt);
    final jumps = backwardJumps + (backward ? 1 : 0);
    var remaining = remainingAtLastObservation;
    if (!backward) remaining -= now.difference(lastObservedAt);
    final untilDeadline = expiresAt.difference(now);
    if (untilDeadline < remaining) remaining = untilDeadline;
    if (remaining.isNegative || jumps >= 3) remaining = Duration.zero;
    final candidate = now.add(remaining);
    return AgentPermissionRequest(
      category: category,
      capabilityName: capabilityName,
      requestedAt: requestedAt,
      scope: scope,
      expiresAt: candidate.isBefore(expiresAt) ? candidate : expiresAt,
      lastObservedAt: now,
      remainingAtLastObservation: remaining,
      backwardJumps: jumps,
    );
  }

  /// The original permission window never grows when metadata is read again.
  DateTime get expiresAt {
    final limit = requestedAt.toUtc().add(maximumWait);
    final explicit = _expiresAt?.toUtc();
    return explicit != null && explicit.isBefore(limit) ? explicit : limit;
  }

  /// Includes the exact deadline boundary.
  bool isExpired(DateTime now) =>
      backwardJumps >= 3 || !now.toUtc().isBefore(expiresAt);
  final String? scope;

  String get requestKey =>
      [category.jsonName, capabilityName, ?scope].join(':');

  Map<String, dynamic> toJson() => {
    'category': category.jsonName,
    'capability': capabilityName,
    'requestedAt': requestedAt.toUtc().toIso8601String(),
    'expiresAt': expiresAt.toIso8601String(),
    'lastObservedAt': lastObservedAt.toIso8601String(),
    'remainingAtLastObservation': remainingAtLastObservation.inMicroseconds,
    'backwardJumps': backwardJumps,
    if (scope != null) 'scope': scope,
  };

  static DateTime? _parseDeadline(Object? value) {
    if (value is! String ||
        !RegExp(
          r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?Z$',
        ).hasMatch(value)) {
      return null;
    }
    final parsed = DateTime.tryParse(value);
    // DateTime accepts overflowing calendar fields; deadlines must not.
    if (parsed == null ||
        parsed.toIso8601String().substring(0, 19) != value.substring(0, 19)) {
      return null;
    }
    return parsed;
  }

  static bool _malformedObservation(Map json) {
    if (![
      'lastObservedAt',
      'remainingAtLastObservation',
      'backwardJumps',
    ].any(json.containsKey)) {
      return false;
    }
    final remaining = json['remainingAtLastObservation'];
    final jumps = json['backwardJumps'];
    return _parseDeadline(json['lastObservedAt']) == null ||
        remaining is! int ||
        remaining < 0 ||
        remaining > maximumWait.inMicroseconds ||
        jumps is! int ||
        jumps < 0 ||
        jumps > 3;
  }

  /// Persisted budgets move in coarse buckets: live waits recheck every
  /// minute, and rewriting the same budget each time would wake every run
  /// listener ~1440 times per wait.
  static const persistBucket = Duration(minutes: 15);

  /// Near the deadline every observation is precise enough to persist.
  static const persistTail = Duration(minutes: 5);

  /// Whether this observation of [before] is worth a metadata write.
  bool persistsOver(AgentPermissionRequest before) {
    if (backwardJumps != before.backwardJumps) return true;
    if (remainingAtLastObservation <= persistTail) return true;
    final bucket = persistBucket.inMicroseconds;
    return before.remainingAtLastObservation.inMicroseconds ~/ bucket !=
        remainingAtLastObservation.inMicroseconds ~/ bucket;
  }

  /// Re-observes raw persisted requests at [now]. Returns the rewritten list
  /// only when a write is due: a legacy row gains missing fields, or a budget
  /// moved materially. Unreadable entries are kept verbatim.
  static List<Object?>? reobservePersisted(Object? rawPending, DateTime now) {
    if (rawPending is! List) return null;
    var changed = false;
    final pending = rawPending.map((item) {
      final request = tryFromJson(item);
      if (request == null || item is! Map) return item;
      final observation = request.observe(now);
      final next = observation.toJson();
      final backfill = next.keys.any((key) => !item.containsKey(key));
      if (next.entries.every((entry) => item[entry.key] == entry.value) ||
          (!backfill && !observation.persistsOver(request))) {
        return item;
      }
      changed = true;
      return {...item, ...next};
    }).toList();
    return changed ? pending : null;
  }

  static AgentPermissionRequest? tryFromJson(Object? json) {
    if (json is! Map) return null;
    final category = agentPermissionCategoryFromJson(
      json['category']?.toString(),
    );
    final capabilityName = json['capability']?.toString();
    final requestedAt = DateTime.tryParse(
      json['requestedAt']?.toString() ?? '',
    );
    final rawScope = json['scope'];
    final scope = sanitizeAgentPermissionScope(rawScope);
    if (category == null ||
        capabilityName == null ||
        capabilityName.isEmpty ||
        capabilityName.length > 128 ||
        requestedAt == null ||
        (rawScope != null && scope == null)) {
      return null;
    }
    return AgentPermissionRequest(
      category: category,
      capabilityName: capabilityName,
      requestedAt: requestedAt.toUtc(),
      // A malformed explicit deadline is already due, never a fresh window.
      expiresAt: json.containsKey('expiresAt')
          ? _parseDeadline(json['expiresAt']) ??
                DateTime.fromMillisecondsSinceEpoch(0, isUtc: true)
          : null,
      lastObservedAt: _parseDeadline(json['lastObservedAt']),
      remainingAtLastObservation: json['remainingAtLastObservation'] is int
          ? Duration(microseconds: json['remainingAtLastObservation'] as int)
          : null,
      backwardJumps: _malformedObservation(json)
          ? 3
          : (json['backwardJumps'] as int? ?? 0),
      scope: scope,
    );
  }
}

class AgentPermissionState {
  const AgentPermissionState({
    this.version = currentVersion,
    this.autonomy,
    this.grants = const <AgentPermissionCategory>{},
    this.denials = const <AgentPermissionCategory>{},
    this.askFirst = const <AgentPermissionCategory>{},
    this.scopedGrants = const <String>{},
    this.scopedDenials = const <String>{},
    this.pendingRequests = const <AgentPermissionRequest>[],
  });

  static const currentVersion = 4;

  final int version;

  /// Null keeps the exact policy of runs created before autonomy modes.
  final AgentAutonomyMode? autonomy;
  final Set<AgentPermissionCategory> grants;
  final Set<AgentPermissionCategory> denials;
  final Set<AgentPermissionCategory> askFirst;
  final Set<String> scopedGrants;
  final Set<String> scopedDenials;
  final List<AgentPermissionRequest> pendingRequests;

  static const empty = AgentPermissionState();

  factory AgentPermissionState.fromRunMetadata(Map<String, dynamic>? metadata) {
    if (!(metadata?.containsKey(agentPermissionsMetadataKey) ?? false)) {
      return AgentPermissionState.empty;
    }

    final raw = metadata?[agentPermissionsMetadataKey];
    if (raw is! Map) return AgentPermissionState._failClosed();
    final version = _permissionMetadataVersion(
      raw.containsKey('version') ? raw['version'] : 1,
    );
    if (version == null) return AgentPermissionState._failClosed();

    final isVersionOne = version < 2;
    final parsedAutonomy = AgentAutonomyMode.tryFromJson(raw['autonomy']);
    final unknownAutonomy =
        raw.containsKey('autonomy') && parsedAutonomy == null;
    final state = AgentPermissionState(
      version: version,
      autonomy: raw.containsKey('autonomy')
          ? parsedAutonomy ?? AgentAutonomyMode.askEveryTime
          : null,
      grants: unknownAutonomy
          ? _askEveryTimeGrants
          : isVersionOne
          ? _legacyCategorySet(raw['grants'])
          : _categorySet(raw['grants']),
      denials: isVersionOne
          ? _legacyCategorySet(raw['denials'])
          : _categorySet(raw['denials']),
      askFirst: unknownAutonomy
          ? AgentPermissionCategory.values.toSet().difference(
              _askEveryTimeGrants,
            )
          : isVersionOne
          ? const <AgentPermissionCategory>{}
          : _categorySet(raw['askFirst']),
      scopedGrants: version >= 3
          ? _scopedDecisionSet(raw['scopedGrants'])
          : const <String>{},
      scopedDenials: version >= 3
          ? _scopedDecisionSet(raw['scopedDenials'])
          : const <String>{},
    );
    final rawPending = raw['pending'];
    final deadlineMalformed =
        rawPending is List &&
        rawPending.any(
          (item) =>
              item is Map &&
              ((item.containsKey('expiresAt') &&
                      AgentPermissionRequest._parseDeadline(
                            item['expiresAt'],
                          ) ==
                          null) ||
                  AgentPermissionRequest._malformedObservation(item)),
        );
    final parsedPending = rawPending is List
        ? rawPending.map(AgentPermissionRequest.tryFromJson).toList()
        : const <AgentPermissionRequest?>[];
    final pending = parsedPending.nonNulls
        .where(
          (request) =>
              deadlineMalformed ||
              state.decisionForRequest(request) ==
                  AgentPermissionDecision.needsConfirmation,
        )
        .toList(growable: false);
    final categoryDecisionsMalformed = isVersionOne
        ? _legacyCategoryDecisionFieldMalformed(raw, 'grants') ||
              _legacyCategoryDecisionFieldMalformed(raw, 'denials') ||
              raw.containsKey('askFirst')
        : _categoryDecisionFieldMalformed(raw, 'grants') ||
              _categoryDecisionFieldMalformed(raw, 'denials') ||
              _categoryDecisionFieldMalformed(raw, 'askFirst');
    final scopedDecisionsMalformed = version < 3
        ? raw.containsKey('scopedGrants') || raw.containsKey('scopedDenials')
        : _scopedDecisionFieldMalformed(raw, 'scopedGrants') ||
              _scopedDecisionFieldMalformed(raw, 'scopedDenials');
    final pendingMalformed =
        deadlineMalformed ||
        (raw.containsKey('pending') && rawPending is! List) ||
        parsedPending.any((request) => request == null) ||
        (isVersionOne &&
            parsedPending.nonNulls.any(
              (request) => !_isLegacyDecisionCategory(request.category),
            ));
    final malformed =
        _permissionFieldsMalformed(raw, version) ||
        categoryDecisionsMalformed ||
        scopedDecisionsMalformed ||
        pendingMalformed;
    if (malformed) {
      return AgentPermissionState._failClosed(
        denials: state.denials,
        scopedDenials: state.scopedDenials,
        pendingRequests: pending,
      );
    }
    return AgentPermissionState(
      version: state.version,
      autonomy: state.autonomy,
      grants: state.grants,
      denials: state.denials,
      askFirst: state.askFirst,
      scopedGrants: state.scopedGrants,
      scopedDenials: state.scopedDenials,
      pendingRequests: pending,
    );
  }

  Map<String, dynamic> toJson() {
    final normalized = AgentPermissionState(
      version: autonomy == null ? 3 : currentVersion,
      autonomy: autonomy,
      grants: grants,
      denials: denials,
      askFirst: askFirst,
      scopedGrants: scopedGrants,
      scopedDenials: scopedDenials,
    );
    return {
      'version': normalized.version,
      if (normalized.autonomy != null)
        'autonomy': normalized.autonomy!.jsonName,
      'grants': normalized.grants.map((category) => category.jsonName).toList()
        ..sort(),
      'denials':
          normalized.denials.map((category) => category.jsonName).toList()
            ..sort(),
      'askFirst':
          normalized.askFirst.map((category) => category.jsonName).toList()
            ..sort(),
      'scopedGrants': normalized.scopedGrants.toList()..sort(),
      'scopedDenials': normalized.scopedDenials.toList()..sort(),
      'pending': pendingRequests
          .where(
            (request) =>
                normalized.decisionForRequest(request) ==
                AgentPermissionDecision.needsConfirmation,
          )
          .map((request) => request.toJson())
          .toList(growable: false),
    };
  }

  AgentPermissionDecision decisionFor(AgentPermissionCategory category) {
    if (denials.contains(category)) return AgentPermissionDecision.deny;
    if (grants.contains(category)) return AgentPermissionDecision.allow;
    if (askFirst.contains(category)) {
      return AgentPermissionDecision.needsConfirmation;
    }
    if (category.allowsByDefault) return AgentPermissionDecision.allow;
    return AgentPermissionDecision.needsConfirmation;
  }

  AgentPermissionDecision decisionForScope(
    AgentPermissionCategory category,
    String scope,
  ) {
    if (denials.contains(category)) return AgentPermissionDecision.deny;
    final normalizedScope = sanitizeAgentPermissionScope(scope);
    if (normalizedScope == null) return AgentPermissionDecision.deny;
    final key = _scopeDecisionKey(category, normalizedScope);
    if (scopedDenials.contains(key)) return AgentPermissionDecision.deny;
    if (scopedGrants.contains(key)) return AgentPermissionDecision.allow;
    return AgentPermissionDecision.needsConfirmation;
  }

  AgentPermissionDecision decisionForRequest(AgentPermissionRequest request) {
    final scope = request.scope;
    return scope == null
        ? decisionFor(request.category)
        : decisionForScope(request.category, scope);
  }

  AgentPermissionRequest? pendingFor(
    AgentPermissionCategory category, {
    String? scope,
  }) {
    final normalizedScope = sanitizeAgentPermissionScope(scope);
    if (scope != null && normalizedScope == null) return null;
    for (final request in pendingRequests) {
      if (request.category == category &&
          (scope == null || request.scope == normalizedScope)) {
        return request;
      }
    }
    return null;
  }

  AgentPermissionState requestConfirmation({
    required AgentPermissionCategory category,
    required String capabilityName,
    required DateTime requestedAt,
    String? scope,
  }) {
    final normalizedScope = sanitizeAgentPermissionScope(scope);
    if (scope != null && normalizedScope == null) return this;
    final decision = normalizedScope == null
        ? decisionFor(category)
        : decisionForScope(category, normalizedScope);
    if (decision != AgentPermissionDecision.needsConfirmation) {
      return this;
    }

    final request = AgentPermissionRequest(
      category: category,
      capabilityName: capabilityName,
      requestedAt: requestedAt,
      scope: normalizedScope,
    );
    if (pendingRequests.any(
      (existing) => existing.requestKey == request.requestKey,
    )) {
      return this;
    }
    final pending = [
      for (final existing in pendingRequests)
        if (existing.category != category) existing,
      request,
    ];

    return AgentPermissionState(
      version: version,
      autonomy: autonomy,
      grants: grants,
      denials: denials,
      askFirst: askFirst,
      scopedGrants: scopedGrants,
      scopedDenials: scopedDenials,
      pendingRequests: pending,
    );
  }

  AgentPermissionState grantForRun(
    AgentPermissionCategory category, {
    String? scope,
  }) {
    final normalizedScope = sanitizeAgentPermissionScope(scope);
    if (scope != null && normalizedScope == null) return this;
    if (normalizedScope != null) {
      final key = _scopeDecisionKey(category, normalizedScope);
      return AgentPermissionState(
        version: version,
        autonomy: autonomy,
        grants: grants,
        denials: denials,
        askFirst: askFirst,
        scopedGrants: {...scopedGrants, key},
        scopedDenials: scopedDenials.where((item) => item != key).toSet(),
        pendingRequests: pendingRequests
            .where((request) => request.category != category)
            .toList(growable: false),
      );
    }
    return AgentPermissionState(
      version: version,
      autonomy: autonomy,
      grants: {...grants, category},
      denials: denials.where((item) => item != category).toSet(),
      askFirst: askFirst,
      scopedGrants: scopedGrants,
      scopedDenials: scopedDenials,
      pendingRequests: pendingRequests
          .where((request) => request.category != category)
          .toList(growable: false),
    );
  }

  AgentPermissionState denyForRun(
    AgentPermissionCategory category, {
    String? scope,
  }) {
    final normalizedScope = sanitizeAgentPermissionScope(scope);
    if (scope != null && normalizedScope == null) return this;
    if (normalizedScope != null) {
      final key = _scopeDecisionKey(category, normalizedScope);
      return AgentPermissionState(
        version: version,
        autonomy: autonomy,
        grants: grants,
        denials: denials,
        askFirst: askFirst,
        scopedGrants: scopedGrants.where((item) => item != key).toSet(),
        scopedDenials: {...scopedDenials, key},
        pendingRequests: pendingRequests
            .where((request) => request.category != category)
            .toList(growable: false),
      );
    }
    return AgentPermissionState(
      version: version,
      autonomy: autonomy,
      grants: grants.where((item) => item != category).toSet(),
      denials: {...denials, category},
      askFirst: askFirst,
      scopedGrants: scopedGrants,
      scopedDenials: scopedDenials,
      pendingRequests: pendingRequests
          .where((request) => request.category != category)
          .toList(growable: false),
    );
  }

  static String _scopeDecisionKey(
    AgentPermissionCategory category,
    String scope,
  ) {
    return '${category.jsonName}:$scope';
  }

  static AgentPermissionState failClosed() => _failClosed();

  static AgentPermissionState _failClosed({
    Set<AgentPermissionCategory> denials = const <AgentPermissionCategory>{},
    Set<String> scopedDenials = const <String>{},
    List<AgentPermissionRequest> pendingRequests =
        const <AgentPermissionRequest>[],
  }) {
    return AgentPermissionState(
      version: currentVersion,
      denials: Set.unmodifiable(denials),
      askFirst: Set.unmodifiable(AgentPermissionCategory.values),
      scopedDenials: Set.unmodifiable(scopedDenials),
      pendingRequests: List.unmodifiable(pendingRequests),
    );
  }

  static int? _permissionMetadataVersion(Object? raw) {
    if (raw is! num || !raw.isFinite) return null;
    final version = raw.toInt();
    if (raw != version || version < 1 || version > currentVersion) return null;
    return version;
  }

  static bool _permissionFieldsMalformed(
    Map<dynamic, dynamic> raw,
    int version,
  ) {
    final allowed = <String>{
      'version',
      'grants',
      'denials',
      'pending',
      if (version >= 4) 'autonomy',
      if (version >= 2) 'askFirst',
      if (version >= 3) ...{'scopedGrants', 'scopedDenials'},
    };
    return raw.keys.any((key) => key is! String || !allowed.contains(key));
  }

  static bool _categoryDecisionFieldMalformed(
    Map<dynamic, dynamic> raw,
    String field,
  ) {
    if (!raw.containsKey(field)) return false;
    final value = raw[field];
    if (value is! List) return true;
    return value.any(
      (item) =>
          item is! String || agentPermissionCategoryFromJson(item) == null,
    );
  }

  static bool _legacyCategoryDecisionFieldMalformed(
    Map<dynamic, dynamic> raw,
    String field,
  ) {
    if (!raw.containsKey(field)) return false;
    final value = raw[field];
    if (value is! List) return true;
    for (final item in value) {
      if (item is! String) return true;
      final category = agentPermissionCategoryFromJson(item);
      if (category == null || !_isLegacyDecisionCategory(category)) {
        return true;
      }
    }
    return false;
  }

  static bool _scopedDecisionFieldMalformed(
    Map<dynamic, dynamic> raw,
    String field,
  ) {
    if (!raw.containsKey(field)) return false;
    final value = raw[field];
    if (value is! List) return true;
    for (final item in value) {
      if (item is! String) return true;
      final separator = item.indexOf(':');
      if (separator <= 0 ||
          agentPermissionCategoryFromJson(item.substring(0, separator)) ==
              null ||
          sanitizeAgentPermissionScope(item.substring(separator + 1)) == null) {
        return true;
      }
    }
    return false;
  }

  static Set<String> _scopedDecisionSet(Object? raw) {
    if (raw is! List) return const <String>{};
    final result = <String>{};
    for (final item in raw) {
      final value = item?.toString();
      if (value == null) continue;
      final separator = value.indexOf(':');
      if (separator <= 0) continue;
      final category = agentPermissionCategoryFromJson(
        value.substring(0, separator),
      );
      final scope = sanitizeAgentPermissionScope(
        value.substring(separator + 1),
      );
      if (category != null && scope != null) {
        result.add(_scopeDecisionKey(category, scope));
      }
    }
    return result;
  }

  static Set<AgentPermissionCategory> _categorySet(Object? raw) {
    if (raw is! List) return const <AgentPermissionCategory>{};
    return raw
        .map((value) => agentPermissionCategoryFromJson(value?.toString()))
        .nonNulls
        .toSet();
  }

  /// Categories that existed before version 2 introduced the sensitive
  /// connector/browser/OCR/memory categories. Decisions outside this legacy
  /// set make a v1 blob invalid so stale metadata cannot pre-grant a newer
  /// category or silently discard an explicit denial.
  static const _legacyKnownCategories = <AgentPermissionCategory>{
    AgentPermissionCategory.workspaceMetadataList,
    AgentPermissionCategory.workspaceContentRead,
    AgentPermissionCategory.workspaceArtifactWrite,
    AgentPermissionCategory.projectVaultRead,
    AgentPermissionCategory.projectVaultWrite,
    AgentPermissionCategory.webSearch,
    AgentPermissionCategory.urlFetch,
    AgentPermissionCategory.exportShare,
  };

  /// The `allowsByDefault` set as it was when version 1 metadata was written.
  /// Legacy blobs only persisted decisions for non-default categories, so this
  /// filter must keep the historical set even though the live defaults have
  /// since broadened — otherwise legacy explicit denials would be dropped.
  static const _legacyAllowsByDefault = <AgentPermissionCategory>{
    AgentPermissionCategory.workspaceMetadataList,
    AgentPermissionCategory.projectVaultRead,
    AgentPermissionCategory.webSearch,
  };

  static bool _isLegacyDecisionCategory(AgentPermissionCategory category) {
    return _legacyKnownCategories.contains(category) &&
        !_legacyAllowsByDefault.contains(category);
  }

  static Set<AgentPermissionCategory> _legacyCategorySet(Object? raw) {
    return _categorySet(raw).where(_isLegacyDecisionCategory).toSet();
  }
}

class AgentPermissionCheckResult {
  const AgentPermissionCheckResult({
    required this.capabilityName,
    required this.category,
    required this.decision,
    this.pendingRequest,
    this.scope,
  });

  final String capabilityName;
  final AgentPermissionCategory category;
  final AgentPermissionDecision decision;
  final AgentPermissionRequest? pendingRequest;
  final String? scope;

  bool get isAllowed => decision == AgentPermissionDecision.allow;
  bool get isDenied => decision == AgentPermissionDecision.deny;
  bool get needsConfirmation =>
      decision == AgentPermissionDecision.needsConfirmation;
}
