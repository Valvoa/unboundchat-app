import 'dart:convert';

import '../../../features/agent/domain/agent_browser_session.dart';
import 'browser_field_sensitivity.dart';

/// Converts the JSON payloads produced by `browser_page_script.dart` into
/// domain models. Pure Dart so the mapping (including sensitivity
/// classification and value redaction) is unit-testable without a WebView.

BrowserPageSnapshot parseBrowserPageSnapshot({
  required Object? payload,
  required String sessionId,
  required Uri fallbackUrl,
  required DateTime capturedAt,
  int? statusCode,
}) {
  final map = _asMap(payload);
  final elements = <BrowserElementSummary>[];
  for (final raw in _asList(map['elements'])) {
    final element = _parseElement(raw);
    if (element != null) elements.add(element);
  }
  return BrowserPageSnapshot(
    sessionId: sessionId,
    url: _parseUrl(map['url']) ?? fallbackUrl,
    capturedAt: capturedAt,
    title: _asString(map['title']),
    text: _asString(map['text']) ?? '',
    elements: elements,
    truncated: map['truncated'] == true,
    statusCode: statusCode,
  );
}

BrowserFormInspection parseBrowserFormInspection({
  required Object? payload,
  required String sessionId,
  required Uri fallbackUrl,
  required DateTime capturedAt,
}) {
  final map = _asMap(payload);
  final fields = <BrowserFormFieldSummary>[];
  for (final raw in _asList(map['fields'])) {
    final field = _parseFormField(raw);
    if (field != null) fields.add(field);
  }
  return BrowserFormInspection(
    sessionId: sessionId,
    url: _parseUrl(map['url']) ?? fallbackUrl,
    capturedAt: capturedAt,
    fields: fields,
    truncated: map['truncated'] == true,
  );
}

/// Captures success or a safe failure reason from a page-script action.
class BrowserScriptActionResult {
  const BrowserScriptActionResult({required this.ok, this.reason});

  final bool ok;
  final String? reason;
}

BrowserScriptActionResult parseBrowserScriptActionResult(Object? payload) {
  final map = _asMap(payload);
  return BrowserScriptActionResult(
    ok: map['ok'] == true,
    reason: _asString(map['reason']),
  );
}

/// Reports how many page fields were filled and which field IDs failed.
class BrowserScriptFillResult {
  const BrowserScriptFillResult({
    required this.appliedCount,
    required this.failedFieldIds,
  });

  final int appliedCount;
  final List<String> failedFieldIds;
}

BrowserScriptFillResult parseBrowserScriptFillResult(Object? payload) {
  final map = _asMap(payload);
  return BrowserScriptFillResult(
    appliedCount: (map['applied'] as num?)?.toInt() ?? 0,
    failedFieldIds: _asList(
      map['failed'],
    ).map((value) => value.toString()).toList(growable: false),
  );
}

String? parseBrowserScriptLinkHref(Object? payload) {
  final map = _asMap(payload);
  if (map['ok'] != true) return null;
  return _asString(map['href']);
}

BrowserElementSummary? _parseElement(Object? raw) {
  if (raw is! Map) return null;
  final id = _safeToken(_asString(raw['id']));
  if (id == null) return null;
  final kind = _elementKind(_asString(raw['kind']));
  final inputType = _asString(raw['type']);
  return BrowserElementSummary(
    id: id,
    kind: kind,
    formId: _safeToken(_asString(raw['formId'])),
    tagName: _asString(raw['tag']),
    inputType: inputType,
    role: _asString(raw['role']),
    label: _asString(raw['label']),
    href: kind == BrowserElementKind.link ? _parseUrl(raw['href']) : null,
    required: raw['required'] == true,
    sensitive: raw['sensitive'] == true,
  );
}

BrowserFormFieldSummary? _parseFormField(Object? raw) {
  if (raw is! Map) return null;
  final id = _safeToken(_asString(raw['id']));
  if (id == null) return null;
  final inputType = _asString(raw['type']);
  final sensitivity = classifyBrowserFormField(
    inputType: inputType,
    name: _asString(raw['name']),
    autocomplete: _asString(raw['autocomplete']),
    label: _asString(raw['label']),
  );
  final hasValue = raw['hasValue'] == true;
  final rawValue = _asString(raw['value']);
  // Values reported for fields that classify as sensitive are dropped here
  // and surfaced as redacted; password values never leave the page script.
  final redactValue = sensitivity.requiresConfirmation || rawValue == null;
  return BrowserFormFieldSummary(
    id: id,
    kind: _elementKind(_asString(raw['kind'])),
    formId: _safeToken(_asString(raw['formId'])),
    tagName: _asString(raw['tag']),
    inputType: inputType,
    label: _asString(raw['label']),
    required: raw['required'] == true,
    sensitive: sensitivity.requiresConfirmation,
    sensitivity: sensitivity,
    currentValue: hasValue && !redactValue ? rawValue : null,
    currentValueRedacted: hasValue && redactValue,
  );
}

BrowserElementKind _elementKind(String? value) {
  for (final kind in BrowserElementKind.values) {
    if (kind.jsonName == value) return kind;
  }
  return BrowserElementKind.other;
}

Map<String, dynamic> _asMap(Object? payload) {
  var value = payload;
  if (value is String) {
    try {
      value = jsonDecode(value);
    } on FormatException {
      return const <String, dynamic>{};
    }
  }
  if (value is Map<String, dynamic>) return value;
  if (value is Map) return value.map((k, v) => MapEntry(k.toString(), v));
  return const <String, dynamic>{};
}

List<Object?> _asList(Object? value) {
  if (value is List) return value;
  return const <Object?>[];
}

String? _asString(Object? value) {
  if (value is! String) return null;
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

String? _safeToken(String? value) {
  if (value == null || value.length > 120) return null;
  if (!RegExp(r'^[A-Za-z0-9_.:-]+$').hasMatch(value)) return null;
  return value;
}

Uri? _parseUrl(Object? value) {
  if (value is! String || value.isEmpty || value.length > 2048) return null;
  return Uri.tryParse(value);
}
