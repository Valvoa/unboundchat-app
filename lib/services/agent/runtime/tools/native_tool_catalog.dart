// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../contracts/tool_surface.dart';
import '../contracts/frozen_tool_json.dart';
export '../contracts/frozen_tool_json.dart' show freezeNativeJson;
import 'remote/remote_tool_search.dart';

/// A frozen discovery view of tools the caller has already authorized.
///
/// This class performs no platform filtering, alias expansion, permission
/// granting, global lookup, or execution. Exact names retain their native spec.
final class NativeToolCatalog {
  NativeToolCatalog.fromFilteredSpecs(Iterable<RuntimeToolSpec> filteredSpecs) {
    final specs = <String, RuntimeToolSpec>{};
    var schemaBytes = 0;
    for (final spec in filteredSpecs) {
      if (specs.length >= 256 ||
          !_validName(spec.name) ||
          discoveryNames.contains(spec.name) ||
          specs.containsKey(spec.name)) {
        throw const FormatException('native_catalog_invalid_name');
      }
      final schema =
          freezeNativeJson(spec.functionSchema) as Map<String, Object?>;
      final function = schema['function'];
      if (schema['type'] != 'function' ||
          function is! Map<String, Object?> ||
          function['name'] != spec.name ||
          function['description'] is! String ||
          function['parameters'] is! Map<String, Object?>) {
        throw const FormatException('native_catalog_invalid_schema');
      }
      final size = utf8.encode(jsonEncode(schema)).length;
      schemaBytes += size;
      if (size > 100000 || schemaBytes > 1048576) {
        throw const FormatException('native_catalog_schema_budget');
      }
      specs[spec.name] = RuntimeToolSpec(
        name: spec.name,
        functionSchema: schema,
        binding: spec.binding,
        parallelClass: spec.parallelClass,
        effectClass: spec.effectClass,
        kernelNames: Set.unmodifiable(spec.kernelNames),
        familyId: spec.familyId,
        untrustedOutput: spec.untrustedOutput,
        resultSpillChars: spec.resultSpillChars,
      );
    }
    final names = specs.keys.toList()..sort();
    _specs = Map.unmodifiable({for (final name in names) name: specs[name]!});
  }

  /// Discovery wrappers cannot recursively discover or invoke themselves.
  static const discoveryNames = {'tool_search', 'tool_describe', 'tool_call'};
  late final Map<String, RuntimeToolSpec> _specs;

  /// Exact callable names in stable lexical order; no unavailable entries.
  Iterable<String> get names => _specs.keys;

  /// Resolves only an exact name from the supplied filtered catalog.
  RuntimeToolSpec resolve(String name) =>
      _specs[name] ?? (throw const FormatException('native_tool_unavailable'));

  /// Returns the frozen complete function schema, without reconstruction.
  Map<String, Object?> describe(String name) => resolve(name).functionSchema;

  /// Performs bounded local lexical search, without a model or remote lookup.
  List<String> search(String query, {int limit = 5}) {
    if (query.trim().isEmpty ||
        query.length > 2000 ||
        limit < 1 ||
        limit > 25) {
      throw const FormatException('native_search_invalid_arguments');
    }
    return List.unmodifiable(
      searchRemoteTools(
        {
          for (final entry in _specs.entries)
            entry.key: {
              'schema': jsonEncode(entry.value.functionSchema),
              'serverId': entry.value.familyId,
            },
        },
        query,
        limit: limit,
      ),
    );
  }

  static bool _validName(String name) =>
      RegExp(r'^[A-Za-z_][A-Za-z0-9_]{0,127}$').hasMatch(name);
}
