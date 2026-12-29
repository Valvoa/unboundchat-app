// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../../agent_json_schema_validator.dart';

/// Checks the supported JSON Schema rules against a child's final answer.
///
/// Hermes accepts a fenced JSON value or prose around the outermost JSON
/// object or array. Schema rules are shared with capability arguments, but
/// returned data must be checked without argument normalization.
List<String> validateDelegationOutput(
  String text,
  Map<String, Object?> schema,
) {
  final raw = text.trim();
  if (raw.isEmpty) return ['Response was empty — expected JSON.'];
  var candidate = raw;
  if (candidate.startsWith('```')) {
    candidate = candidate.substring(candidate.indexOf('\n') + 1);
    if (candidate.trimRight().endsWith('```')) {
      candidate = candidate.trimRight().substring(
        0,
        candidate.trimRight().length - 3,
      );
    }
    candidate = candidate.trim();
  }
  final spans = <({int start, String value})>[];
  for (final (open, close) in [('{', '}'), ('[', ']')]) {
    final start = candidate.indexOf(open);
    final end = candidate.lastIndexOf(close);
    if (start >= 0 && end > start) {
      spans.add((start: start, value: candidate.substring(start, end + 1)));
    }
  }
  spans.sort((a, b) => a.start.compareTo(b.start));
  Object? decoded;
  var found = false;
  for (final span in spans) {
    try {
      decoded = jsonDecode(span.value);
      found = true;
      break;
    } on FormatException catch (error) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeDelegationSchemaDegraded,
        fields: {'phase': LogValue.token('candidate')},
        error: error,
      );
    }
  }
  if (!found) {
    try {
      decoded = jsonDecode(candidate);
    } on FormatException catch (error) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeDelegationSchemaDegraded,
        fields: {'phase': LogValue.token('decode')},
        error: error,
      );
      return ['Response is not valid JSON.'];
    }
  }
  return validateAgentJsonValue(schema, decoded);
}

/// Hermes' single correction message without repeating the full schema.
String buildDelegationCorrection(List<String> errors) =>
    'Your previous final response was rejected by the output contract '
    'validator. Validation errors:\n${errors.map((e) => '- $e').join('\n')}\n\n'
    'Reply with ONLY the corrected JSON object matching the OUTPUT '
    'CONTRACT schema from your task context. No prose, no explanations.';
