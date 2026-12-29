// SPDX-License-Identifier: MIT
import '../../../../../core/utils/sensitive_data_redactor.dart';

/// Refuses unsupported schemas rather than guessing fields or types.
void validateBrowserProjection(Object? schema) {
  if (schema is! Map || schema['type'] != 'array' || schema['items'] is! Map) {
    throw const FormatException('browser_invalid_schema');
  }
  final item = schema['items'] as Map;
  final props = item['properties'];
  final required = item['required'] ?? const [];
  if (schema.keys.any(
        (key) => !['type', 'items', 'description', 'maxItems'].contains(key),
      ) ||
      item.keys.any(
        (key) => ![
          'type',
          'properties',
          'required',
          'additionalProperties',
          'description',
        ].contains(key),
      ) ||
      item['type'] != 'object' ||
      props is! Map ||
      props.isEmpty ||
      props.length > 12 ||
      required is! List ||
      required.any((key) => !props.containsKey(key))) {
    throw const FormatException('browser_invalid_schema');
  }
  const fields = {
    'id',
    'ref',
    'role',
    'name',
    'text',
    'href',
    'src',
    'value',
    'checked',
    'disabled',
    'hint',
  };
  for (final entry in props.entries) {
    final property = entry.value;
    if (!fields.contains(entry.key) ||
        property is! Map ||
        property.keys.any((key) => !['type', 'description'].contains(key))) {
      throw const FormatException('browser_invalid_schema');
    }
    final types = property['type'] is List
        ? property['type'] as List
        : [property['type']];
    if (types.isEmpty ||
        types.any(
          (type) => ![
            'string',
            'number',
            'integer',
            'boolean',
            'null',
          ].contains(type),
        )) {
      throw const FormatException('browser_invalid_schema');
    }
  }
}

/// Projects only observed facts. Missing required evidence is a typed refusal.
List<Map<String, Object?>> projectBrowserRows(
  Object? rawRows,
  Object? schema,
  List<String> alreadyCollected,
) {
  validateBrowserProjection(schema);
  if (rawRows is! List || rawRows.length > 100) {
    throw const FormatException('browser_invalid_evidence');
  }
  final item = (schema as Map)['items'] as Map;
  final props = item['properties'] as Map;
  final required = item['required'] as List? ?? const [];
  final excluded = alreadyCollected.toSet();
  final seen = <(String, String)>{};
  final rows = <Map<String, Object?>>[];
  for (final raw in rawRows) {
    if (raw is! Map || raw['sensitive'] != null) continue;
    final identifiers = [
      for (final key in ['id', 'ref', 'href'])
        if (raw[key] is String && (raw[key] as String).isNotEmpty)
          raw[key] as String,
    ];
    if (identifiers.any(excluded.contains)) continue;
    // Labels cannot establish identity; keep every row without a stable key.
    (String, String)? identity;
    for (final key in ['id', 'ref', 'href']) {
      final value = raw[key];
      if (value is String && value.isNotEmpty) {
        identity = (key, value);
        break;
      }
    }
    if (identity != null && seen.contains(identity)) continue;
    final row = <String, Object?>{};
    for (final entry in props.entries) {
      if (!raw.containsKey(entry.key)) {
        if (required.contains(entry.key)) {
          throw const FormatException('browser_missing_evidence');
        }
        continue;
      }
      final value = raw[entry.key];
      final type = (entry.value as Map)['type'];
      final types = type is List ? type : [type];
      final valid = types.any(
        (type) => switch (type) {
          'string' => value is String && value.length <= 2048,
          'number' => value is num && value.isFinite,
          'integer' => value is int,
          'boolean' => value is bool,
          'null' => value == null,
          _ => false,
        },
      );
      if (!valid) throw const FormatException('browser_schema_mismatch');
      row[entry.key as String] = value;
    }
    rows.add(row);
    if (identity != null) seen.add(identity);
  }
  return rows;
}

/// Bounds rich backend evidence again at the public tool boundary. Unknown
/// fields and classified private controls never become an attribute dump.
Map<String, Object?> safeBrowserReadResult(
  Map<String, Object?> raw,
  int maxChars,
) {
  final safe = <String, Object?>{};
  final text = raw['text'];
  if (text != null) {
    if (text is! String || text.length > maxChars) {
      throw const FormatException('browser_invalid_evidence');
    }
    safe['text'] = SensitiveDataRedactor.redactBounded(
      text,
      maxChars: maxChars,
    );
  }
  const rowFields = {
    'id',
    'ref',
    'role',
    'name',
    'text',
    'href',
    'src',
    'value',
    'checked',
    'disabled',
    'hint',
    'offset',
    'selected',
    'label',
    'group',
  };
  for (final key in ['rows', 'links', 'matches', 'options']) {
    final list = raw[key];
    if (list == null) continue;
    if (list is! List || list.length > 100) {
      throw const FormatException('browser_invalid_evidence');
    }
    safe[key] = [
      for (final row in list)
        if (row is Map && row['sensitive'] == null)
          {
            for (final field in rowFields)
              if (row.containsKey(field))
                field: _safeReadValue(field, row[field]),
          },
    ];
    if (list.any((row) => row is! Map)) {
      throw const FormatException('browser_invalid_evidence');
    }
  }
  for (final key in [
    'count',
    'total',
    'truncated',
    'continuation',
    'next_offset',
    'doc',
    'rev',
    'scope_ref',
    'url',
    'content_digest',
    'partial',
  ]) {
    if (!raw.containsKey(key)) continue;
    safe[key] = _safeReadValue(key, raw[key]);
  }
  final ids = raw['result_ids'];
  if (ids != null) {
    if (ids is! List || ids.length > 100 || ids.any((id) => id is! String)) {
      throw const FormatException('browser_invalid_evidence');
    }
    safe['result_ids'] = ids.map((id) => _safeReadValue('id', id)).toList();
  }
  final limits = raw['limits'];
  if (limits is String) {
    safe['limits'] = SensitiveDataRedactor.redactBounded(limits, maxChars: 200);
  } else if (limits is Map) {
    safe['limits'] = {
      for (final entry in limits.entries.take(20))
        if (entry.key is String && (entry.key as String).length <= 40)
          entry.key as String: _safeReadValue('limit', entry.value),
    };
  }
  return safe;
}

Object? _safeReadValue(String field, Object? value) {
  if (value == null || value is bool || value is num && value.isFinite) {
    return value;
  }
  if (value is! String || value.length > 2048) {
    throw const FormatException('browser_invalid_evidence');
  }
  if (field == 'href' || field == 'src' || field == 'url') {
    final url = Uri.tryParse(value);
    if (url == null ||
        !['http', 'https'].contains(url.scheme) ||
        url.host.isEmpty) {
      throw const FormatException('browser_invalid_evidence');
    }
    return Uri(
      scheme: url.scheme,
      host: url.host,
      port: url.hasPort ? url.port : null,
      path: url.path,
    ).toString();
  }
  if ([
    'ref',
    'id',
    'doc',
    'scope_ref',
    'continuation',
    'content_digest',
  ].contains(field)) {
    if (value.length > 120) {
      throw const FormatException('browser_invalid_evidence');
    }
    return value;
  }
  return SensitiveDataRedactor.redactBounded(value, maxChars: 2048);
}
