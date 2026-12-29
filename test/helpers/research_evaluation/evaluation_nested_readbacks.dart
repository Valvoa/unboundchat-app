// SPDX-License-Identifier: MIT
// Evaluator-only proof of actual native nested text artifact readback.
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'evaluation_local_sources.dart';
import 'evaluation_native_write_witness.dart';

String _sha(List<int> bytes) => sha256.convert(bytes).toString();

Map<String, String> _successfulCodeCalls(List<SessionMessage> messages) {
  final calls = <String, String>{}, duplicate = <String>{};
  final seen = <String>{};
  final successes = <String>{}, results = <String>{};
  for (final message in messages) {
    for (final call in message.toolCalls) {
      if (!seen.add(call.id)) duplicate.add(call.id);
      if (call.name != 'execute_code') continue;
      try {
        final args = jsonDecode(call.argumentsJson);
        if (args is Map && args['code'] is String) {
          calls[call.id] = _sha(utf8.encode(args['code'] as String));
        }
      } on FormatException {
        /* Malformed arguments cannot bind a readback. */
      }
    }
    if (message.role == SessionRole.tool && message.toolCallId != null) {
      final id = message.toolCallId!;
      if (!results.add(id)) duplicate.add(id);
      if (message.toolName == 'execute_code' &&
          message.display.outcome == SessionToolOutcome.ok) {
        successes.add(id);
      }
    }
  }
  return {
    for (final entry in calls.entries)
      if (successes.contains(entry.key) && !duplicate.contains(entry.key))
        entry.key: entry.value,
  };
}

/// Necessary native session join only; this never mints a sealed read proof.
bool nativeReadbackParentMatches(
  Map<String, Object?> evidence,
  List<SessionMessage> messages,
) =>
    _successfulCodeCalls(messages)[evidence['parent_call_id']] ==
        evidence['parent_code_sha256'] &&
    evidence['parent_code_sha256'] is String;

bool _stepsMatch(Map<String, Object?> evidence, List<AgentRunStep> steps) {
  final parent = steps
      .where(
        (s) =>
            s.id == evidence['parent_step_id'] &&
            s.runId == evidence['run_id'] &&
            s.capability == 'v2_execute_code' &&
            s.status == AgentRunStepStatus.completed,
      )
      .toList();
  if (parent.length != 1 || parent.single.inputJson == null) return false;
  try {
    final input = jsonDecode(parent.single.inputJson!);
    // Native persistence stores a content-free audit summary, not raw code.
    // Exact code/call binding comes from the private actual bridge observation
    // joined to the successful native session TOOL above.
    if (input is! Map ||
        input['capability'] != 'v2_execute_code' ||
        input['argumentKeys'] is! List ||
        !(input['argumentKeys'] as List).contains('code') ||
        !(input['argumentKeys'] as List).contains('_executeCodeCallId')) {
      return false;
    }
  } on FormatException {
    return false;
  }
  return steps
          .where(
            (s) =>
                s.id == evidence['step_id'] &&
                s.runId == evidence['run_id'] &&
                s.capability == 'v2_read_file' &&
                s.status == AgentRunStepStatus.completed,
          )
          .length ==
      1;
}

/// Exact slice regeneration is necessary but never sufficient without sealed
/// observations, native successful parent and final artifact identity checks.
List<int>? completeReadbackInterval(
  Map<String, Object?> evidence,
  List<int> bytes,
) {
  if (bytes.length > 8 * 1024 * 1024 || evidence['encoding'] != 'text') {
    return null;
  }
  try {
    final lines = utf8.decode(bytes).split('\n');
    final offset = evidence['offset'], limit = evidence['limit'];
    if (offset is! int ||
        limit is! int ||
        offset < 1 ||
        limit < 1 ||
        limit > 2000 ||
        offset > lines.length ||
        evidence['returned_total_lines'] != lines.length) {
      return null;
    }
    final selected = lines.skip(offset - 1).take(limit).toList();
    final numbered = selected.indexed
        .map((x) => '${offset + x.$1}|${x.$2}')
        .join('\n');
    final body = utf8.encode(numbered);
    if (_sha(body) != evidence['slice_sha256'] ||
        body.length != evidence['slice_bytes']) {
      return null;
    }
    return [offset, offset + selected.length];
  } on FormatException {
    return null;
  }
}

List<List<int>> _merge(List<List<int>> intervals) {
  intervals.sort((a, b) => a[0].compareTo(b[0]));
  final result = <List<int>>[];
  for (final interval in intervals) {
    if (result.isEmpty || interval[0] > result.last[1]) {
      result.add(List.of(interval));
    } else if (interval[1] > result.last[1]) {
      result.last[1] = interval[1];
    }
  }
  return result;
}

/// Direct legacy readback remains separate; only explicit opt-in uses this proof.
Future<Map<String, Object?>> qualifyNestedArtifactReadbacks({
  required Map<String, Object?> qualification,
  required List<String> paths,
  required EvaluationLocalReads reads,
  required List<SessionMessage> messages,
  required List<AgentRunStep> steps,
  required WorkspaceFileStore files,
  required WorkspaceScopeBinding scope,
}) async {
  if (qualification['required_tool_contract'] !=
      nativeNestedRequiredToolsContract) {
    return {
      'enabled': false,
      'checks': <Map<String, Object?>>[],
      'qualified_paths': <String>[],
      'qualified_tools': <String>[],
    };
  }
  final successful = _successfulCodeCalls(messages);
  final checks = <Map<String, Object?>>[], qualified = <String>[];
  for (final rawPath in paths) {
    final intervals = <List<int>>[], observations = <Map<String, Object?>>[];
    var total = 0;
    Map<String, Object?>? identity;
    String? failure;
    try {
      final path = WorkspacePath.tryParse(rawPath);
      if (path == null) throw const FormatException('readback_path');
      final before = await files.stat(scope, path);
      if (before == null || before.sizeBytes > 8 * 1024 * 1024) {
        throw const FormatException('readback_missing_or_oversized');
      }
      final bytes = await files.readBytes(
        scope,
        path,
        maxBytes: 8 * 1024 * 1024,
      );
      final after = await files.stat(scope, path);
      final digest = _sha(bytes);
      if (before.fileUuid != after?.fileUuid ||
          before.revision != after?.revision ||
          before.contentHash != digest ||
          after?.contentHash != digest ||
          before.sizeBytes != bytes.length ||
          after?.sizeBytes != bytes.length) {
        throw const FormatException('readback_identity_changed');
      }
      final lines = utf8.decode(bytes).split('\n');
      total = lines.length;
      identity = {
        'file_uuid': before.fileUuid,
        'revision': before.revision,
        'sha256': digest,
        'bytes': bytes.length,
      };
      for (final proof in reads.readbackEvidence) {
        final e = proof.metadata;
        if (e['path'] != rawPath ||
            e['encoding'] != 'text' ||
            e['identity_stable'] != true ||
            e['slice_matches_seed'] != true ||
            e['native_rpc_body_observed'] != true ||
            e['kernel_name'] != 'v2_read_file' ||
            e['file_uuid'] != before.fileUuid ||
            e['revision'] != before.revision ||
            e['sha256'] != digest ||
            e['bytes'] != bytes.length ||
            e['returned_total_lines'] != total ||
            successful[e['parent_call_id']] != e['parent_code_sha256'] ||
            !_stepsMatch(e, steps)) {
          continue;
        }
        final interval = completeReadbackInterval(e, bytes);
        if (interval == null ||
            e['rpc_result_sha256'] is! String ||
            e['rpc_arguments_sha256'] is! String) {
          continue;
        }
        intervals.add(interval);
        observations.add({
          'parent_call_id': e['parent_call_id'],
          'parent_code_sha256': e['parent_code_sha256'],
          'parent_step_id': e['parent_step_id'],
          'step_id': e['step_id'],
          'returned_interval': interval,
          'slice_sha256': e['slice_sha256'],
          'rpc_result_sha256': e['rpc_result_sha256'],
          'native_rpc_body_observed': true,
          'source_slice_delivered_to_main': false,
        });
      }
    } catch (error) {
      failure = error.runtimeType.toString();
    }
    final covered = _merge(intervals), gaps = <List<int>>[];
    var cursor = 1;
    for (final interval in covered) {
      if (interval[0] > cursor) gaps.add([cursor, interval[0]]);
      cursor = interval[1];
    }
    if (cursor < total + 1) gaps.add([cursor, total + 1]);
    final passed =
        failure == null &&
        total > 0 &&
        observations.isNotEmpty &&
        covered.length == 1 &&
        covered.single[0] == 1 &&
        covered.single[1] == total + 1;
    if (passed) qualified.add(rawPath);
    checks.add({
      'path': rawPath,
      'passed': passed,
      'identity': identity,
      'required_interval': [1, total + 1],
      'covered_intervals': covered,
      'uncovered_intervals': gaps,
      'observations': observations,
      'proof_failure_type': ?failure,
      'main_model_body_delivery_qualified': false,
    });
  }
  return {
    'enabled': true,
    'checks': checks,
    'qualified_paths': qualified,
    'qualified_tools': <String>[if (qualified.isNotEmpty) 'read_file'],
  };
}
