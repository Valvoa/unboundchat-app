// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'native_tool_catalog.dart';

/// An immutable structurally admitted call; native schema/policy checks follow.
final class NativeDiscoveredCall {
  const NativeDiscoveredCall(this.name, this.arguments);
  final String name;
  final Map<String, Object?> arguments;
}

/// Pure stock-shaped discovery wire schemas and bounded argument decoding.
///
/// These functions are not registered tools and grant no invocation authority.
/// Decoding a call does not replace its underlying native schema or permission
/// admission. The future dispatcher must validate those before any effect.
abstract final class NativeToolDiscoverySchemas {
  /// Stock discovery names and shapes, with explicit local resource bounds.
  static final List<Map<String, Object?>> schemas = List.unmodifiable([
    _schema(
      'tool_search',
      'Search the current authorized local tool catalog.',
      {
        'queries': _strings(7),
        'limit': {'type': 'integer', 'minimum': 1, 'maximum': 25, 'default': 5},
      },
      ['queries'],
    ),
    _schema(
      'tool_describe',
      'Describe exact authorized tool names.',
      {'names': _strings(10)},
      ['names'],
    ),
    _schema(
      'tool_call',
      'Invoke authorized tools through their normal checks.',
      {
        'calls': {
          'type': 'array',
          'minItems': 1,
          'maxItems': 10,
          'items': {
            'type': 'object',
            'properties': {
              'name': {'type': 'string', 'maxLength': 128},
              'arguments': {'type': 'object'},
            },
            'required': ['name', 'arguments'],
            'additionalProperties': false,
          },
        },
      },
      ['calls'],
    ),
  ]);

  /// Decodes one to seven queries; a bare string is a single query.
  static List<String> queries(Map<String, Object?> arguments) {
    _keys(arguments, {'queries', 'limit'});
    searchLimit(arguments);
    return _stringsArgument(arguments['queries'], 7, 2000);
  }

  /// Refuses fractional, boolean, zero, oversized or string limits.
  static int searchLimit(Map<String, Object?> arguments) {
    final value = arguments.containsKey('limit') ? arguments['limit'] : 5;
    if (value is! int || value < 1 || value > 25) {
      throw const FormatException('native_search_limit');
    }
    return value;
  }

  /// Decodes exact names, rejecting duplicates rather than hiding ambiguity.
  static List<String> names(Map<String, Object?> arguments) {
    _keys(arguments, {'names'});
    final values = _stringsArgument(arguments['names'], 10, 128);
    if (values.toSet().length != values.length) {
      throw const FormatException('native_describe_duplicate');
    }
    return values;
  }

  /// Validates the complete bounded batch before returning any call.
  static List<NativeDiscoveredCall> calls(
    Map<String, Object?> arguments,
    NativeToolCatalog catalog,
  ) {
    _keys(arguments, {'calls'});
    final raw = arguments['calls'];
    if (raw is! List || raw.isEmpty || raw.length > 10) {
      throw const FormatException('native_calls_invalid_batch');
    }
    final result = <NativeDiscoveredCall>[];
    var bytes = 0;
    for (final entry in raw) {
      if (entry is! Map<String, Object?>) {
        throw const FormatException('native_call_invalid_entry');
      }
      _keys(entry, {'name', 'arguments'});
      final name = entry['name'];
      final args = entry['arguments'];
      if (name is! String || args is! Map<String, Object?>) {
        throw const FormatException('native_call_invalid_entry');
      }
      catalog.resolve(name);
      final frozen = freezeNativeJson(args) as Map<String, Object?>;
      bytes += utf8.encode(jsonEncode(entry)).length;
      if (bytes > 100000) throw const FormatException('native_call_budget');
      result.add(NativeDiscoveredCall(name, frozen));
    }
    return List.unmodifiable(result);
  }

  static List<String> _stringsArgument(Object? raw, int count, int chars) {
    final values = raw is String ? [raw] : raw;
    if (values is! List || values.isEmpty || values.length > count) {
      throw const FormatException('native_discovery_invalid_list');
    }
    final result = <String>[];
    for (final value in values) {
      if (value is! String ||
          value.trim().isEmpty ||
          value != value.trim() ||
          value.length > chars) {
        throw const FormatException('native_discovery_invalid_string');
      }
      result.add(value);
    }
    return List.unmodifiable(result);
  }

  static void _keys(Map<String, Object?> value, Set<String> allowed) {
    if (value.keys.any((key) => !allowed.contains(key))) {
      throw const FormatException('native_discovery_unknown_key');
    }
  }

  static Map<String, Object?> _strings(int max) => {
    'type': 'array',
    'minItems': 1,
    'maxItems': max,
    'items': {'type': 'string'},
    'description': 'A single string is also accepted as one item.',
  };

  static Map<String, Object?> _schema(
    String name,
    String description,
    Map<String, Object?> properties,
    List<String> required,
  ) =>
      freezeNativeJson({
            'type': 'function',
            'function': {
              'name': name,
              'description': description,
              'parameters': {
                'type': 'object',
                'properties': properties,
                'required': required,
                'additionalProperties': false,
              },
            },
          })
          as Map<String, Object?>;
}
