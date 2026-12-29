// SPDX-License-Identifier: MIT
import 'agent_permission.dart';
import 'agent_external_action_draft.dart';

const agentBrowserSessionMetadataVersion = 1;

enum BrowserSessionStatus {
  active,
  closed;

  String get jsonName => switch (this) {
    BrowserSessionStatus.active => 'active',
    BrowserSessionStatus.closed => 'closed',
  };
}

enum BrowserNavigationStatus {
  completed,
  blocked,
  failed,
  timedOut,
  cancelled;

  String get jsonName => switch (this) {
    BrowserNavigationStatus.completed => 'completed',
    BrowserNavigationStatus.blocked => 'blocked',
    BrowserNavigationStatus.failed => 'failed',
    BrowserNavigationStatus.timedOut => 'timed_out',
    BrowserNavigationStatus.cancelled => 'cancelled',
  };
}

enum BrowserElementKind {
  link,
  button,
  input,
  select,
  textarea,
  form,
  text,
  other;

  String get jsonName => switch (this) {
    BrowserElementKind.link => 'link',
    BrowserElementKind.button => 'button',
    BrowserElementKind.input => 'input',
    BrowserElementKind.select => 'select',
    BrowserElementKind.textarea => 'textarea',
    BrowserElementKind.form => 'form',
    BrowserElementKind.text => 'text',
    BrowserElementKind.other => 'other',
  };
}

enum BrowserFormFieldSensitivity {
  safe,
  personal,
  credential,
  payment,
  governmentId,
  oneTimeCode,
  unknown;

  String get jsonName => switch (this) {
    BrowserFormFieldSensitivity.safe => 'safe',
    BrowserFormFieldSensitivity.personal => 'personal',
    BrowserFormFieldSensitivity.credential => 'credential',
    BrowserFormFieldSensitivity.payment => 'payment',
    BrowserFormFieldSensitivity.governmentId => 'government_id',
    BrowserFormFieldSensitivity.oneTimeCode => 'one_time_code',
    BrowserFormFieldSensitivity.unknown => 'unknown',
  };

  bool get blocksAgentProvidedValue =>
      this == BrowserFormFieldSensitivity.credential ||
      this == BrowserFormFieldSensitivity.payment ||
      this == BrowserFormFieldSensitivity.governmentId ||
      this == BrowserFormFieldSensitivity.oneTimeCode;

  bool get requiresConfirmation =>
      this != BrowserFormFieldSensitivity.safe &&
      this != BrowserFormFieldSensitivity.unknown;
}

BrowserFormFieldSensitivity browserFormFieldSensitivityFromJson(String? value) {
  for (final sensitivity in BrowserFormFieldSensitivity.values) {
    if (sensitivity.jsonName == value || sensitivity.name == value) {
      return sensitivity;
    }
  }
  return BrowserFormFieldSensitivity.unknown;
}

enum BrowserActionKind {
  openUrl,
  back,
  forward,
  inspect,
  screenshot,
  click,
  followLink,
  fillDraft,
  applyFill,
  submitDraft,
  executeSubmit;

  String get jsonName => switch (this) {
    BrowserActionKind.openUrl => 'open_url',
    BrowserActionKind.back => 'back',
    BrowserActionKind.forward => 'forward',
    BrowserActionKind.inspect => 'inspect',
    BrowserActionKind.screenshot => 'screenshot',
    BrowserActionKind.click => 'click',
    BrowserActionKind.followLink => 'follow_link',
    BrowserActionKind.fillDraft => 'fill_draft',
    BrowserActionKind.applyFill => 'apply_fill',
    BrowserActionKind.submitDraft => 'submit_draft',
    BrowserActionKind.executeSubmit => 'execute_submit',
  };

  AgentPermissionCategory get permissionCategory => switch (this) {
    BrowserActionKind.openUrl ||
    BrowserActionKind.back ||
    BrowserActionKind.forward ||
    BrowserActionKind.inspect ||
    BrowserActionKind.screenshot => AgentPermissionCategory.browserInspect,
    BrowserActionKind.click ||
    BrowserActionKind.followLink ||
    BrowserActionKind.fillDraft ||
    BrowserActionKind.applyFill => AgentPermissionCategory.browserInteract,
    BrowserActionKind.submitDraft ||
    BrowserActionKind.executeSubmit => AgentPermissionCategory.browserSubmit,
  };
}

class BrowserSession {
  const BrowserSession({
    required this.id,
    required this.runId,
    required this.status,
    required this.createdAt,
    required this.updatedAt,
    this.currentUrl,
    this.canGoBack = false,
    this.canGoForward = false,
    this.screenshotSupported = false,
  });

  factory BrowserSession.create({
    required String id,
    required int runId,
    Uri? currentUrl,
    DateTime? now,
  }) {
    final timestamp = (now ?? DateTime.now()).toUtc();
    return BrowserSession(
      id: id,
      runId: runId,
      status: BrowserSessionStatus.active,
      createdAt: timestamp,
      updatedAt: timestamp,
      currentUrl: currentUrl,
    );
  }

  final String id;
  final int runId;
  final BrowserSessionStatus status;
  final DateTime createdAt;
  final DateTime updatedAt;
  final Uri? currentUrl;
  final bool canGoBack;
  final bool canGoForward;
  final bool screenshotSupported;

  BrowserSession copyWith({
    BrowserSessionStatus? status,
    DateTime? updatedAt,
    Uri? currentUrl,
    bool? canGoBack,
    bool? canGoForward,
    bool? screenshotSupported,
  }) {
    return BrowserSession(
      id: id,
      runId: runId,
      status: status ?? this.status,
      createdAt: createdAt,
      updatedAt: (updatedAt ?? this.updatedAt).toUtc(),
      currentUrl: currentUrl ?? this.currentUrl,
      canGoBack: canGoBack ?? this.canGoBack,
      canGoForward: canGoForward ?? this.canGoForward,
      screenshotSupported: screenshotSupported ?? this.screenshotSupported,
    );
  }

  Map<String, dynamic> toSafeMetadata() {
    final url = safeBrowserUrl(currentUrl);
    return {
      'version': agentBrowserSessionMetadataVersion,
      'session_id': id,
      'run_id': runId,
      'status': status.jsonName,
      if (url != null) ...{
        'url': url.toString(),
        'host': url.host,
        if (url.path.isNotEmpty) 'path': url.path,
      },
      'can_go_back': canGoBack,
      'can_go_forward': canGoForward,
      'screenshot_supported': screenshotSupported,
      'created_at': createdAt.toIso8601String(),
      'updated_at': updatedAt.toIso8601String(),
    };
  }
}

class BrowserPageSnapshot {
  const BrowserPageSnapshot({
    required this.sessionId,
    required this.url,
    required this.capturedAt,
    this.title,
    this.text = '',
    this.elements = const <BrowserElementSummary>[],
    this.truncated = false,
    this.statusCode,
  });

  final String sessionId;
  final Uri url;
  final DateTime capturedAt;
  final String? title;
  final String text;
  final List<BrowserElementSummary> elements;
  final bool truncated;
  final int? statusCode;

  int get textCharCount => text.length;

  int get linkCount => elements
      .where((element) => element.kind == BrowserElementKind.link)
      .length;

  int get formFieldCount => elements
      .where(
        (element) =>
            element.kind == BrowserElementKind.input ||
            element.kind == BrowserElementKind.select ||
            element.kind == BrowserElementKind.textarea,
      )
      .length;

  Map<String, dynamic> toToolJson({
    int maxTextChars = 20000,
    int maxElements = 80,
  }) {
    final safeUrl = safeBrowserUrl(url);
    final clippedText = text.length > maxTextChars
        ? text.substring(0, maxTextChars)
        : text;
    return {
      'session_id': sessionId,
      if (safeUrl != null) 'url': safeUrl.toString(),
      if (title != null && title!.trim().isNotEmpty)
        'title': _boundedText(title!, 200),
      'text': clippedText,
      'text_char_count': text.length,
      'truncated': truncated || clippedText.length < text.length,
      'element_count': elements.length,
      'link_count': linkCount,
      'form_field_count': formFieldCount,
      if (statusCode != null) 'status_code': statusCode,
      'elements': elements
          .take(maxElements)
          .map((element) => element.toToolJson())
          .toList(growable: false),
    };
  }

  Map<String, dynamic> toSafeMetadata() {
    final safeUrl = safeBrowserUrl(url);
    return {
      'version': agentBrowserSessionMetadataVersion,
      'session_id': sessionId,
      if (safeUrl != null) ...{
        'url': safeUrl.toString(),
        'host': safeUrl.host,
        if (safeUrl.path.isNotEmpty) 'path': safeUrl.path,
      },
      'snapshot_text_char_count': text.length,
      'element_count': elements.length,
      'link_count': linkCount,
      'field_count': formFieldCount,
      'truncated': truncated,
      if (statusCode != null) 'status_code': statusCode,
      'captured_at': capturedAt.toUtc().toIso8601String(),
    };
  }
}

class BrowserFormInspection {
  const BrowserFormInspection({
    required this.sessionId,
    required this.url,
    required this.capturedAt,
    this.fields = const <BrowserFormFieldSummary>[],
    this.truncated = false,
  });

  final String sessionId;
  final Uri url;
  final DateTime capturedAt;
  final List<BrowserFormFieldSummary> fields;
  final bool truncated;

  int get fieldCount => fields.length;

  int get sensitiveFieldCount =>
      fields.where((field) => field.sensitive).length;

  int get blockedFieldCount => fields
      .where((field) => field.sensitivity.blocksAgentProvidedValue)
      .length;

  int get currentValueCount =>
      fields.where((field) => field.hasCurrentValue).length;

  int get safeCurrentValueCount => fields
      .where(
        (field) => field.currentValue != null && !field.currentValueRedacted,
      )
      .length;

  int get redactedCurrentValueCount =>
      fields.where((field) => field.currentValueRedacted).length;

  Map<String, dynamic> toToolJson({int maxFields = 80}) {
    final safeUrl = safeBrowserUrl(url);
    return {
      'session_id': sessionId,
      if (safeUrl != null) ...{
        'url': safeUrl.toString(),
        'host': safeUrl.host,
        if (safeUrl.path.isNotEmpty) 'path': safeUrl.path,
      },
      'field_count': fieldCount,
      'sensitive_field_count': sensitiveFieldCount,
      'blocked_field_count': blockedFieldCount,
      'current_value_count': currentValueCount,
      'safe_current_value_count': safeCurrentValueCount,
      'redacted_field_count': redactedCurrentValueCount,
      'truncated': truncated || fields.length > maxFields,
      'fields': fields
          .take(maxFields)
          .map((field) => field.toToolJson())
          .toList(growable: false),
    };
  }

  Map<String, dynamic> toSafeMetadata() {
    final safeUrl = safeBrowserUrl(url);
    return {
      'version': agentBrowserSessionMetadataVersion,
      'session_id': sessionId,
      if (safeUrl != null) ...{
        'url': safeUrl.toString(),
        'host': safeUrl.host,
        if (safeUrl.path.isNotEmpty) 'path': safeUrl.path,
      },
      'field_count': fieldCount,
      'sensitive_field_count': sensitiveFieldCount,
      'blocked_field_count': blockedFieldCount,
      'current_value_count': currentValueCount,
      'safe_current_value_count': safeCurrentValueCount,
      'redacted_field_count': redactedCurrentValueCount,
      'truncated': truncated,
      'captured_at': capturedAt.toUtc().toIso8601String(),
    };
  }
}

class BrowserFormFieldSummary {
  const BrowserFormFieldSummary({
    required this.id,
    required this.kind,
    this.formId,
    this.tagName,
    this.inputType,
    this.label,
    this.required = false,
    this.sensitive = false,
    this.sensitivity = BrowserFormFieldSensitivity.safe,
    this.currentValue,
    this.currentValueRedacted = false,
  });

  final String id;
  final BrowserElementKind kind;
  final String? formId;
  final String? tagName;
  final String? inputType;
  final String? label;
  final bool required;
  final bool sensitive;
  final BrowserFormFieldSensitivity sensitivity;
  final String? currentValue;
  final bool currentValueRedacted;

  bool get hasCurrentValue => currentValue != null || currentValueRedacted;

  BrowserFormFieldSummary copyWith({
    String? id,
    BrowserElementKind? kind,
    String? formId,
    String? tagName,
    String? inputType,
    String? label,
    bool? required,
    bool? sensitive,
    BrowserFormFieldSensitivity? sensitivity,
    String? currentValue,
    bool? currentValueRedacted,
  }) {
    return BrowserFormFieldSummary(
      id: id ?? this.id,
      kind: kind ?? this.kind,
      formId: formId ?? this.formId,
      tagName: tagName ?? this.tagName,
      inputType: inputType ?? this.inputType,
      label: label ?? this.label,
      required: required ?? this.required,
      sensitive: sensitive ?? this.sensitive,
      sensitivity: sensitivity ?? this.sensitivity,
      currentValue: currentValue ?? this.currentValue,
      currentValueRedacted: currentValueRedacted ?? this.currentValueRedacted,
    );
  }

  Map<String, dynamic> toToolJson() {
    return {
      'id': id,
      'kind': kind.jsonName,
      if (formId != null) 'form_id': _boundedToken(formId!, 80),
      if (tagName != null) 'tag': _boundedToken(tagName!, 40),
      if (inputType != null) 'input_type': _boundedToken(inputType!, 40),
      if (label != null) 'label': _boundedText(label!, 200),
      if (required) 'required': true,
      if (sensitive) 'sensitive': true,
      'sensitivity': sensitivity.jsonName,
      if (currentValue != null && !currentValueRedacted)
        'current_value': _boundedText(currentValue!, 500),
      if (currentValueRedacted) 'current_value_redacted': true,
    };
  }

  Map<String, dynamic> toSafeMetadata() {
    return {
      'id': id,
      'kind': kind.jsonName,
      if (formId != null) 'form_id': _boundedToken(formId!, 80),
      if (tagName != null) 'tag': _boundedToken(tagName!, 40),
      if (inputType != null) 'input_type': _boundedToken(inputType!, 40),
      if (required) 'required': true,
      if (sensitive) 'sensitive': true,
      'sensitivity': sensitivity.jsonName,
      if (hasCurrentValue) 'has_current_value': true,
      if (currentValueRedacted) 'current_value_redacted': true,
    };
  }
}

class BrowserElementSummary {
  const BrowserElementSummary({
    required this.id,
    required this.kind,
    this.formId,
    this.tagName,
    this.inputType,
    this.role,
    this.label,
    this.href,
    this.required = false,
    this.sensitive = false,
  });

  final String id;
  final BrowserElementKind kind;
  final String? formId;
  final String? tagName;
  final String? inputType;
  final String? role;
  final String? label;
  final Uri? href;
  final bool required;
  final bool sensitive;

  Map<String, dynamic> toToolJson() {
    final safeHref = safeBrowserUrl(href);
    return {
      'id': id,
      'kind': kind.jsonName,
      if (formId != null) 'form_id': _boundedToken(formId!, 80),
      if (tagName != null) 'tag': _boundedToken(tagName!, 40),
      if (inputType != null) 'input_type': _boundedToken(inputType!, 40),
      if (role != null) 'role': _boundedToken(role!, 40),
      if (label != null) 'label': _boundedText(label!, 200),
      if (safeHref != null) 'href': safeHref.toString(),
      if (required) 'required': true,
      if (sensitive) 'sensitive': true,
    };
  }

  Map<String, dynamic> toSafeMetadata() {
    final safeHref = safeBrowserUrl(href);
    return {
      'id': id,
      'kind': kind.jsonName,
      if (formId != null) 'form_id': _boundedToken(formId!, 80),
      if (tagName != null) 'tag': _boundedToken(tagName!, 40),
      if (inputType != null) 'input_type': _boundedToken(inputType!, 40),
      if (role != null) 'role': _boundedToken(role!, 40),
      if (safeHref != null) 'href_host': safeHref.host,
      if (required) 'required': true,
      if (sensitive) 'sensitive': true,
    };
  }
}

class BrowserActionDraft {
  const BrowserActionDraft({
    required this.id,
    required this.sessionId,
    required this.kind,
    required this.createdAt,
    required this.expiresAt,
    this.targetElementId,
    this.targetUrl,
    this.targetSummary,
    this.targetFormId,
    this.externalActionType,
    this.externalRiskLevel,
    this.formFieldCount = 0,
    this.sensitiveFormFieldCount = 0,
    this.currentValueCount = 0,
    this.fieldValues = const <String, String>{},
    this.sensitiveFieldIds = const <String>{},
    this.fieldSensitivity = const <String, BrowserFormFieldSensitivity>{},
    this.requiresExternalConfirmation = false,
  });

  final String id;
  final String sessionId;
  final BrowserActionKind kind;
  final DateTime createdAt;
  final DateTime expiresAt;
  final String? targetElementId;
  final Uri? targetUrl;
  final String? targetSummary;
  final String? targetFormId;
  final AgentExternalActionType? externalActionType;
  final AgentExternalActionRiskLevel? externalRiskLevel;
  final int formFieldCount;
  final int sensitiveFormFieldCount;
  final int currentValueCount;
  final Map<String, String> fieldValues;
  final Set<String> sensitiveFieldIds;
  final Map<String, BrowserFormFieldSensitivity> fieldSensitivity;
  final bool requiresExternalConfirmation;

  int get fieldCount => fieldValues.length;

  bool get hasSensitiveFields => sensitiveFieldIds.isNotEmpty;

  bool isExpiredAt(DateTime now) => !expiresAt.isAfter(now.toUtc());

  Map<String, dynamic> toSafeMetadata() {
    final safeUrl = safeBrowserUrl(targetUrl);
    return {
      'version': agentBrowserSessionMetadataVersion,
      'draft_id': id,
      'session_id': sessionId,
      'action_kind': kind.jsonName,
      'permission_category': kind.permissionCategory.jsonName,
      if (targetElementId != null) 'target_element_id': targetElementId,
      if (targetFormId != null)
        'target_form_id': _boundedToken(targetFormId!, 80),
      if (safeUrl != null) ...{'url': safeUrl.toString(), 'host': safeUrl.host},
      if (externalActionType != null)
        'action_type': externalActionType!.jsonName,
      if (externalRiskLevel != null) 'risk_level': externalRiskLevel!.jsonName,
      'field_count': fieldValues.length,
      'form_field_count': formFieldCount,
      'sensitive_field_count': sensitiveFieldIds.length,
      'sensitive_form_field_count': sensitiveFormFieldCount,
      'current_value_count': currentValueCount,
      'blocked_field_count': fieldSensitivity.values
          .where((sensitivity) => sensitivity.blocksAgentProvidedValue)
          .length,
      'requires_external_confirmation': requiresExternalConfirmation,
      'created_at': createdAt.toUtc().toIso8601String(),
      'expires_at': expiresAt.toUtc().toIso8601String(),
    };
  }
}

class BrowserNavigationResult {
  const BrowserNavigationResult({
    required this.sessionId,
    required this.status,
    this.session,
    this.snapshot,
    this.url,
    this.errorType,
    this.timedOut = false,
    this.duration,
  });

  factory BrowserNavigationResult.completed({
    required BrowserSession session,
    BrowserPageSnapshot? snapshot,
    Duration? duration,
  }) {
    return BrowserNavigationResult(
      sessionId: session.id,
      status: BrowserNavigationStatus.completed,
      session: session,
      snapshot: snapshot,
      url: session.currentUrl,
      duration: duration,
    );
  }

  factory BrowserNavigationResult.failed({
    required String sessionId,
    required BrowserNavigationStatus status,
    String? errorType,
    Uri? url,
    bool timedOut = false,
    Duration? duration,
  }) {
    return BrowserNavigationResult(
      sessionId: sessionId,
      status: status,
      errorType: errorType,
      url: url,
      timedOut: timedOut,
      duration: duration,
    );
  }

  final String sessionId;
  final BrowserNavigationStatus status;
  final BrowserSession? session;
  final BrowserPageSnapshot? snapshot;
  final Uri? url;
  final String? errorType;
  final bool timedOut;
  final Duration? duration;

  bool get isSuccess => status == BrowserNavigationStatus.completed;

  Map<String, dynamic> toToolJson() {
    final safeUrl = safeBrowserUrl(url ?? session?.currentUrl);
    return {
      'session_id': sessionId,
      'status': status.jsonName,
      if (safeUrl != null) ...{'url': safeUrl.toString(), 'host': safeUrl.host},
      if (errorType != null) 'error_type': _safeErrorType(errorType!),
      if (timedOut) 'timed_out': true,
      if (duration != null) 'duration_ms': duration!.inMilliseconds,
      if (snapshot != null) 'snapshot': snapshot!.toToolJson(),
    };
  }

  Map<String, dynamic> toSafeMetadata() {
    final safeUrl = safeBrowserUrl(url ?? session?.currentUrl);
    return {
      'version': agentBrowserSessionMetadataVersion,
      'session_id': sessionId,
      'navigation_status': status.jsonName,
      if (safeUrl != null) ...{'url': safeUrl.toString(), 'host': safeUrl.host},
      if (errorType != null) 'error_type': _safeErrorType(errorType!),
      if (timedOut) 'timed_out': true,
      if (duration != null) 'duration_ms': duration!.inMilliseconds,
      if (snapshot != null) ...snapshot!.toSafeMetadata(),
    };
  }
}

Uri? safeBrowserUrl(Uri? uri) {
  if (uri == null || uri.host.isEmpty) return null;
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return null;
  if (uri.userInfo.isNotEmpty) return null;
  return Uri(
    scheme: scheme,
    host: uri.host,
    port: _explicitPort(uri),
    path: uri.path,
  );
}

int? _explicitPort(Uri uri) {
  if (!uri.hasPort) return null;
  final defaultPort = uri.scheme.toLowerCase() == 'https' ? 443 : 80;
  return uri.port == defaultPort ? null : uri.port;
}

String _boundedText(String value, int maxChars) {
  final collapsed = value
      .replaceAll(RegExp(r'[\x00-\x1F\x7F]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (collapsed.length <= maxChars) return collapsed;
  return collapsed.substring(0, maxChars);
}

String _boundedToken(String value, int maxChars) {
  final token = value
      .replaceAll(RegExp(r'[^A-Za-z0-9_.:-]'), '_')
      .replaceAll(RegExp(r'_+'), '_');
  return token.length <= maxChars ? token : token.substring(0, maxChars);
}

String _safeErrorType(String value) {
  final sanitized = value.replaceAll(RegExp(r'[^A-Za-z0-9_.$-]'), '_');
  return sanitized.isEmpty ? 'unknown_error' : sanitized;
}
