// SPDX-License-Identifier: MIT
import '../../features/agent/domain/agent_capability.dart';

/// Removes declared, optional empty strings that their own schema would
/// reject (`minLength` >= 1, or an `enum` without ""): models fill unused
/// optional refs/tokens with "". An empty string the schema accepts keeps its
/// meaning (e.g. `write_file` `content: ""` writes an empty file). Whitespace
/// is meaningful too. [anyEmptyOptional] drops every optional empty string;
/// browser tools use it because no browser argument means anything when "".
/// Returns fresh containers; model arguments stay frozen.
Map<String, dynamic> normalizeAgentArguments(
  Map<String, dynamic> schema,
  Map<String, dynamic> arguments, {
  bool anyEmptyOptional = false,
}) =>
    _normalizeAgentValue(schema, arguments, anyEmptyOptional)
        as Map<String, dynamic>;

Object? _normalizeAgentValue(Map schema, Object? value, bool anyEmpty) {
  if (value is Map) {
    final properties = schema['properties'];
    final required = schema['required'] as List? ?? const [];
    return <String, dynamic>{
      for (final entry in value.entries)
        if (!(properties is Map &&
            properties[entry.key] is Map &&
            !required.contains(entry.key) &&
            entry.value == '' &&
            (anyEmpty || _rejectsEmptyString(properties[entry.key] as Map))))
          entry.key as String: properties is Map && properties[entry.key] is Map
              ? _normalizeAgentValue(
                  properties[entry.key] as Map,
                  entry.value,
                  anyEmpty,
                )
              : entry.value,
    };
  }
  if (value is List && schema['items'] is Map) {
    return value
        .map(
          (item) =>
              _normalizeAgentValue(schema['items'] as Map, item, anyEmpty),
        )
        .toList();
  }
  return value;
}

bool _rejectsEmptyString(Map property) {
  final minLength = property['minLength'];
  final values = property['enum'];
  return (minLength is int && minLength >= 1) ||
      (values is List && !values.contains(''));
}

/// Preserves request authority while replacing only the argument payload.
AgentCapabilityCall normalizeAgentCapabilityCall(
  AgentCapabilityCall call,
  Map<String, dynamic> schema, {
  bool anyEmptyOptional = false,
}) => AgentCapabilityCall(
  run: call.run,
  name: call.name,
  arguments: normalizeAgentArguments(
    schema,
    call.arguments,
    anyEmptyOptional: anyEmptyOptional,
  ),
  executionScope: call.executionScope,
  toolCallId: call.toolCallId,
  resumesPausedCall: call.resumesPausedCall,
  modelId: call.modelId,
  modelSupportsVision: call.modelSupportsVision,
  modelSupportsFiles: call.modelSupportsFiles,
  modelSupportsZdr: call.modelSupportsZdr,
  zdrEnabled: call.zdrEnabled,
  isCancelled: call.isCancelled,
  cancellationSignal: call.cancellationSignal,
  requestIsCurrent: call.requestIsCurrent,
  requireRequestCurrent: call.requireRequestCurrent,
  transferOperation: call.transferOperation,
  trustedUrlFetchHosts: call.trustedUrlFetchHosts,
  onStepStarted: call.onStepStarted,
  onStepFinished: call.onStepFinished,
  delegateTask: call.delegateTask,
  budgetParent: call.budgetParent,
  preparedEgressBytes: call.preparedEgressBytes,
);

/// Checks the JSON Schema subset used by agent capability arguments.
///
/// Returns up to eight violations so the model can repair a call in one turn.
List<String> validateAgentArguments(
  Map<String, dynamic> schema,
  Map<String, dynamic> arguments,
) => validateAgentJsonValue(schema, normalizeAgentArguments(schema, arguments));

/// Checks the supported JSON Schema subset without normalizing returned data.
///
/// Returns up to eight violations, with paths relative to the JSON root.
List<String> validateAgentJsonValue(
  Map<String, dynamic> schema,
  Object? value,
) {
  final problems = <String>[];
  _validateAgentValue(schema, value, r'$', problems);
  return problems.take(8).toList();
}

void _validateAgentValue(
  Map<String, dynamic> schema,
  Object? value,
  String path,
  List<String> problems,
) {
  if (problems.length >= 8) return;
  final type = schema['type'];
  final matches = switch (type) {
    'object' => value is Map,
    'array' => value is List,
    'string' => value is String,
    'integer' => value is int,
    'number' => value is num && value.isFinite,
    'boolean' => value is bool,
    _ => true,
  };
  if (!matches) {
    problems.add('$path must be $type');
    return;
  }

  final choices = schema['enum'];
  if (choices is List && !choices.contains(value)) {
    problems.add('$path must be one of ${choices.join(', ')}');
  }
  if (value is num) {
    final minimum = schema['minimum'];
    final maximum = schema['maximum'];
    if (minimum is num && value < minimum) {
      problems.add('$path must be >= $minimum');
    }
    if (maximum is num && value > maximum) {
      problems.add('$path must be <= $maximum');
    }
  }
  if (value is String) {
    final minimum = schema['minLength'];
    final maximum = schema['maxLength'];
    if (minimum is int && value.length < minimum) {
      problems.add('$path needs at least $minimum characters');
    }
    if (maximum is int && value.length > maximum) {
      problems.add('$path allows at most $maximum characters');
    }
  }
  if (value is List) {
    final minimum = schema['minItems'];
    final maximum = schema['maxItems'];
    if (minimum is int && value.length < minimum) {
      problems.add('$path needs at least $minimum items');
    }
    if (maximum is int && value.length > maximum) {
      problems.add('$path allows at most $maximum items');
    }
    final itemSchema = schema['items'];
    if (itemSchema is Map<String, dynamic>) {
      for (var index = 0; index < value.length; index++) {
        _validateAgentValue(
          itemSchema,
          value[index],
          '$path[$index]',
          problems,
        );
      }
    }
  }
  if (value is Map) {
    final required = schema['required'];
    if (required is List) {
      for (final name in required) {
        if (name is String && !value.containsKey(name)) {
          problems.add('$path.$name is required');
        }
      }
    }
    final properties = schema['properties'];
    if (properties is Map) {
      for (final entry in value.entries) {
        final property = properties[entry.key];
        if (property is Map<String, dynamic>) {
          _validateAgentValue(
            property,
            entry.value,
            '$path.${_argumentField(entry.key)}',
            problems,
          );
        } else if (schema['additionalProperties'] == false) {
          problems.add('$path: unknown field: ${_argumentField(entry.key)}');
        }
      }
    } else if (schema['additionalProperties'] == false) {
      for (final key in value.keys) {
        problems.add('$path: unknown field: ${_argumentField(key)}');
      }
    }
  }
}

// Unknown keys are model data too; only short field identifiers may be echoed.
String _argumentField(Object? key) =>
    key is String &&
        key.length <= 48 &&
        RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*$').hasMatch(key)
    ? key
    : '<unknown>';
