// SPDX-License-Identifier: MIT
import 'dart:convert';
import '../../agent_json_schema_validator.dart';
import '../../../../features/workspace/domain/workspace_path.dart';
import '../delegation/delegation_runner.dart';

import '../contracts/tool_surface.dart';
import 'native_tool_catalog.dart';
import 'native_tool_discovery_schemas.dart';

/// A schema-owned field hint, with no argument keys or values copied into it.
final class NativeToolArgumentException extends FormatException {
  NativeToolArgumentException(
    Map<String, Object?> schema,
    Map<String, Object?> args,
  ) : reason = _fieldReason(schema, args),
      super('native_batch_arguments');

  NativeToolArgumentException._exclusive(List<String> fields)
    : reason = 'Give exactly one of "${fields.join('" or "')}".',
      super('native_batch_arguments');

  /// Bounded model guidance derived only from declared schema field names.
  final String reason;
}

/// Source fields where a call must give exactly one. Anthropic rejects a
/// top-level `oneOf` in `input_schema`, so the wire schema cannot carry this
/// rule; each tool's adapter enforces it when its entry runs.
const _exclusiveSourceFields = {
  'web_extract': ['urls', 'url'],
  'vision_analyze': ['path', 'image_url'],
};

String _fieldReason(Map<String, Object?> schema, Map<String, Object?> args) {
  final properties = schema['properties'];
  final required = schema['required'];
  if (properties is Map) {
    for (final entry in properties.entries) {
      final key = entry.key;
      if (key is! String || !RegExp(r'^[a-z][a-z0-9_]{0,63}$').hasMatch(key)) {
        continue;
      }
      if (required is List &&
          required.contains(key) &&
          !args.containsKey(key)) {
        return 'Required field "$key" is missing.';
      }
      if (args.containsKey(key) &&
          entry.value is Map &&
          !_valid((entry.value as Map).cast<String, Object?>(), args[key])) {
        return 'Invalid field "$key"; follow its declared schema.';
      }
    }
  }
  return 'Arguments do not match the declared schema.';
}

/// Fully validates a discovered batch before any entry is dispatched.
List<NativeDiscoveredCall> admitNativeToolBatch(
  ToolSurface surface,
  Map<String, Object?> arguments, {
  required int maxDelegates,
}) {
  final catalog = nativeCatalogForSurface(surface);
  final calls = NativeToolDiscoverySchemas.calls(arguments, catalog);
  final admitted = <NativeDiscoveredCall>[];
  var delegates = 0;
  for (final call in calls) {
    final spec = catalog.resolve(call.name);
    if (spec.name == 'delegate_task' && ++delegates > maxDelegates) {
      throw const FormatException('native_batch_delegate_limit');
    }
    final function = spec.functionSchema['function'] as Map;
    final schema = (function['parameters'] as Map).cast<String, Object?>();
    final args = normalizeAgentArguments(
      schema,
      call.arguments,
      anyEmptyOptional: call.name.startsWith('browser_'),
    );
    if (!_valid(schema, args)) {
      throw NativeToolArgumentException(schema, args);
    }
    _validateNativeIntent(spec, args);
    admitted.add(NativeDiscoveredCall(call.name, args));
  }
  return admitted;
}

/// Only currently dispatchable entries are visible to local discovery.
NativeToolCatalog nativeCatalogForSurface(ToolSurface surface) =>
    NativeToolCatalog.fromFilteredSpecs(
      surface.tools.where(
        (spec) =>
            spec.binding is! NativeDiscoveryBinding &&
            surface.dispatchAllowed(spec.name),
      ),
    );

void _validateNativeIntent(RuntimeToolSpec spec, Map<String, Object?> args) {
  // Refuse the whole round before any effect, as the schema combinator did.
  final sources = _exclusiveSourceFields[spec.name];
  if (sources != null && sources.where(args.containsKey).length != 1) {
    throw NativeToolArgumentException._exclusive(sources);
  }
  if (spec.name == 'delegate_task') {
    // Use the actual native child contract, not inferred paths in goal text.
    DelegationTask.decode(args);
  }
  if (!{
    'read_file',
    'write_file',
    'patch',
    'search_files',
    'file_manage',
    'pdf_read',
  }.contains(spec.name)) {
    return;
  }
  final raw = args['path'] ?? (spec.name == 'search_files' ? '/chat' : null);
  final path = raw is String ? WorkspacePath.tryParse(raw) : null;
  if (path == null) throw const FormatException('native_batch_workspace_path');
  if (spec.name == 'file_manage' && args['action'] != 'delete') {
    final rawDestination = args['destination'];
    final destination = rawDestination is String
        ? WorkspacePath.tryParse(rawDestination)
        : null;
    if (destination == null || destination.mount != path.mount) {
      throw const FormatException('native_batch_workspace_destination');
    }
  }
}

bool _valid(Map<String, Object?> schema, Object? value, [int depth = 0]) {
  if (depth > 32) return false;
  const keys = {
    'type',
    'properties',
    'required',
    'additionalProperties',
    'items',
    'enum',
    'const',
    'minimum',
    'maximum',
    'exclusiveMinimum',
    'exclusiveMaximum',
    'minLength',
    'maxLength',
    'minItems',
    'maxItems',
    'uniqueItems',
    'pattern',
    'anyOf',
    'oneOf',
    'allOf',
    'description',
    'title',
    'default',
    'examples',
  };
  if (schema.keys.any((key) => !keys.contains(key))) return false;
  bool matches(Object? type) => switch (type) {
    'object' => value is Map,
    'array' => value is List,
    'string' => value is String,
    'integer' => value is int,
    'number' => value is num && value.isFinite,
    'boolean' => value is bool,
    'null' => value == null,
    null => true,
    _ => false,
  };
  final type = schema['type'];
  if (type is List ? !type.any(matches) : !matches(type)) return false;
  for (final key in ['anyOf', 'oneOf', 'allOf']) {
    if (!schema.containsKey(key)) continue;
    final choices = schema[key];
    if (choices is! List || choices.isEmpty || choices.any((s) => s is! Map)) {
      return false;
    }
    final accepted = choices
        .where(
          (s) => _valid((s as Map).cast<String, Object?>(), value, depth + 1),
        )
        .length;
    if ((key == 'anyOf' && accepted == 0) ||
        (key == 'oneOf' && accepted != 1) ||
        (key == 'allOf' && accepted != choices.length)) {
      return false;
    }
  }
  bool equal(Object? a, Object? b) => jsonEncode(a) == jsonEncode(b);
  if (schema.containsKey('enum') &&
      (schema['enum'] is! List ||
          !(schema['enum'] as List).any((v) => equal(v, value)))) {
    return false;
  }
  if (schema.containsKey('const') && !equal(schema['const'], value)) {
    return false;
  }
  if (value is num) {
    for (final key in [
      'minimum',
      'maximum',
      'exclusiveMinimum',
      'exclusiveMaximum',
    ]) {
      final bound = schema[key];
      if (bound != null && bound is! num) return false;
      if (bound is num &&
          switch (key) {
            'minimum' => value < bound,
            'maximum' => value > bound,
            'exclusiveMinimum' => value <= bound,
            _ => value >= bound,
          }) {
        return false;
      }
    }
  }
  if (value is String) {
    if (!_length(schema, value.length, 'minLength', 'maxLength')) return false;
    final pattern = schema['pattern'];
    if (pattern != null) {
      // The only current native schema pattern is a fixed SHA-256 field.
      // Do not execute provider/MCP regexes with unbounded backtracking.
      if (pattern != r'^[a-f0-9]{64}$' ||
          value.length != 64 ||
          value.codeUnits.any(
            (unit) =>
                !((unit >= 48 && unit <= 57) || (unit >= 97 && unit <= 102)),
          )) {
        return false;
      }
    }
  }
  if (value is List) {
    if (!_length(schema, value.length, 'minItems', 'maxItems')) return false;
    if (schema['uniqueItems'] == true &&
        value.map(jsonEncode).toSet().length != value.length) {
      return false;
    }
    if (schema.containsKey('items')) {
      final items = schema['items'];
      if (items is! Map ||
          value.any(
            (v) => !_valid(items.cast<String, Object?>(), v, depth + 1),
          )) {
        return false;
      }
    }
  }
  if (value is Map) {
    final required = schema['required'];
    if (required != null &&
        (required is! List ||
            required.any((key) => key is! String || !value.containsKey(key)))) {
      return false;
    }
    final properties = schema['properties'] ?? const {};
    if (properties is! Map) return false;
    for (final entry in value.entries) {
      final property = properties[entry.key];
      if (property is Map) {
        if (!_valid(property.cast<String, Object?>(), entry.value, depth + 1)) {
          return false;
        }
      } else {
        final additional = schema['additionalProperties'];
        if (additional == false ||
            (additional is Map &&
                !_valid(
                  additional.cast<String, Object?>(),
                  entry.value,
                  depth + 1,
                ))) {
          return false;
        }
        if (additional != null && additional is! bool && additional is! Map) {
          return false;
        }
      }
    }
  }
  return true;
}

bool _length(Map<String, Object?> schema, int size, String min, String max) {
  final lower = schema[min];
  final upper = schema[max];
  return (lower == null || lower is int && size >= lower) &&
      (upper == null || upper is int && size <= upper);
}
