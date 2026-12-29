// SPDX-License-Identifier: MIT
/// Fits third-party tool input schemas to what every model upstream accepts.
///
/// Anthropic rejects a request whose tool `input_schema` has `oneOf`, `anyOf`
/// or `allOf` at the top level, and OpenRouter then fails the whole turn, not
/// only that tool. MCP servers generated from Zod unions or intersections emit
/// exactly that shape. The projection runs where a third-party schema enters
/// the tool registry rather than on the wire, so a first-party schema that
/// regresses still fails its own contract test instead of being repaired.
library;

/// How [projectRemoteToolSchema] handled one input schema.
enum RemoteToolSchemaFit {
  /// Already a plain object schema; the same instance is returned.
  unchanged,

  /// Top-level combinators were folded into one object schema.
  projected,

  /// The root is not a well-formed object schema, as MCP requires, so the
  /// tool must not be advertised.
  rejected,
}

/// The advertised form of one third-party input schema.
final class RemoteToolSchemaProjection {
  const RemoteToolSchemaProjection._(
    this.fit,
    this.parameters, {
    this.hasAlternatives = false,
  });

  /// How the schema was handled.
  final RemoteToolSchemaFit fit;

  /// The schema to advertise; `null` only when [fit] is rejected.
  final Map<String, Object?>? parameters;

  /// Whether `anyOf`/`oneOf` alternatives were folded into optional fields,
  /// so the description must add [remoteToolAlternativesNote].
  final bool hasAlternatives;
}

/// Model-facing sentence for a tool whose argument alternatives were folded.
const remoteToolAlternativesNote =
    'Arguments must match one of the alternative argument sets this remote '
    'tool accepts.';

const _combinators = ['allOf', 'anyOf', 'oneOf'];

/// Lifts top-level `allOf`/`anyOf`/`oneOf` off [schema].
///
/// Properties defined only inside branches become optional top-level
/// properties; an existing top-level property is never replaced. `allOf`
/// branches hold for every call, so their `required` names stay required;
/// names required only by one alternative are dropped and the description
/// says an alternative set must be chosen. A top-level `not` only narrows
/// valid calls, so it is dropped too. The remote server still validates every
/// call against its own schema, so folding only loosens what the model is
/// told. Nested combinators inside properties are left untouched.
///
/// A root `$ref`, a non-object `type`, or malformed `properties`/`required`
/// cannot be expressed as an object schema without changing the arguments
/// the server receives, so it is rejected.
RemoteToolSchemaProjection projectRemoteToolSchema(
  Map<String, Object?> schema,
) {
  final type = schema['type'];
  final properties = schema['properties'];
  final required = schema['required'];
  if ((type != null && type != 'object') ||
      schema.containsKey(r'$ref') ||
      (properties != null && properties is! Map) ||
      (required != null && required is! List)) {
    return const RemoteToolSchemaProjection._(
      RemoteToolSchemaFit.rejected,
      null,
    );
  }
  if (!schema.containsKey('not') && !_combinators.any(schema.containsKey)) {
    return RemoteToolSchemaProjection._(RemoteToolSchemaFit.unchanged, schema);
  }
  final mergedProperties = <String, Object?>{
    if (properties is Map)
      for (final entry in properties.entries) '${entry.key}': entry.value,
  };
  final mergedRequired = <Object?>[...?required as List?];
  var hasAlternatives = false;
  void fold(Map<Object?, Object?> node, {required bool everyCall}) {
    for (final key in _combinators) {
      final branches = node[key];
      if (branches is! List) continue;
      // A single-branch alternative is as binding as an `allOf` branch.
      final binding = key == 'allOf' || branches.length < 2;
      if (!binding) hasAlternatives = true;
      for (final branch in branches) {
        if (branch is! Map) continue;
        if (branch['properties'] case final Map branchProperties) {
          for (final entry in branchProperties.entries) {
            mergedProperties.putIfAbsent('${entry.key}', () => entry.value);
          }
        }
        if (everyCall && binding) {
          if (branch['required'] case final List names) {
            for (final name in names) {
              if (!mergedRequired.contains(name)) mergedRequired.add(name);
            }
          }
        }
        fold(branch, everyCall: everyCall && binding);
      }
    }
  }

  fold(schema, everyCall: true);
  return RemoteToolSchemaProjection._(RemoteToolSchemaFit.projected, {
    for (final entry in schema.entries)
      if (entry.key != 'not' && !_combinators.contains(entry.key))
        entry.key: entry.value,
    'type': 'object',
    if (mergedProperties.isNotEmpty || properties != null)
      'properties': mergedProperties,
    if (mergedRequired.isNotEmpty || required != null)
      'required': mergedRequired,
  }, hasAlternatives: hasAlternatives);
}
