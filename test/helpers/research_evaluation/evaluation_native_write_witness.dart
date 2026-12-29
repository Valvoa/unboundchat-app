// SPDX-License-Identifier: MIT
import 'evaluation_invocation_observer.dart';
// Trusted observations only; production writes and their results stay unchanged.
import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';

const nativeNestedRequiredToolsContract = 'native_nested_required_tools_v1';
String _digest(Object? value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();
Object? _canonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  if (value is List) return value.map(_canonical).toList();
  return value;
}

Set<String> creditedNativeRequiredTools({
  required Map<String, Object?> qualification,
  required Set<String> legacyTools,
  Set<String> qualifiedNested = const {},
}) {
  if (qualification.containsKey('required_tool_contract') &&
      qualification['required_tool_contract'] !=
          nativeNestedRequiredToolsContract) {
    throw const FormatException('evaluation_nested_required_tools_contract');
  }
  return {
    ...legacyTools,
    if (qualification['required_tool_contract'] ==
        nativeNestedRequiredToolsContract)
      ...qualifiedNested,
  };
}

class EvaluationNativeWrites {
  final receipts = <Map<String, Object?>>[];
  final _seals = <String>{};
  final diagnostics = <Map<String, Object?>>[];
  final _parentKey = Object();
  Future<T> withinCode<T>(
    int runId,
    String callId,
    String code,
    Future<T> Function() body,
  ) => runZoned(
    body,
    zoneValues: {
      _parentKey: {
        'run_id': runId,
        'call_id': callId,
        'code_sha256': sha256.convert(utf8.encode(code)).toString(),
      },
    },
  );
  AgentCapabilityExecutor observe(
    AgentCapabilityExecutor delegate,
    WorkspaceFileStore files,
    RuntimeRunContextRegistry contexts,
    AppDatabase db,
  ) => _ObservedWrite(delegate, files, contexts, db, this);

  Future<Set<String>> qualify({
    required List<SessionMessage> messages,
    required List<AgentRunStep> steps,
    required WorkspaceFileStore files,
    required WorkspaceScopeBinding scope,
  }) async {
    final calls = <String, String>{},
        successful = <String>{},
        duplicate = <String>{};
    for (final row in messages) {
      for (final call in row.toolCalls.where((c) => c.name == 'execute_code')) {
        try {
          final args = jsonDecode(call.argumentsJson);
          if (args is Map && args['code'] is String) {
            if (calls.containsKey(call.id)) duplicate.add(call.id);
            calls[call.id] = sha256
                .convert(utf8.encode(args['code'] as String))
                .toString();
          }
        } on FormatException {
          /* Invalid native arguments cannot bind writes. */
        }
      }
      if (row.role == SessionRole.tool &&
          row.toolName == 'execute_code' &&
          row.display.outcome == SessionToolOutcome.ok &&
          row.toolCallId != null) {
        successful.add(row.toolCallId!);
      }
    }
    final qualified = <String>{};
    for (final receipt in receipts) {
      if (!_seals.contains(_digest(receipt))) continue;
      final parent = receipt['parent_call_id'];
      if (parent is! String ||
          duplicate.contains(parent) ||
          !successful.contains(parent) ||
          calls[parent] != receipt['parent_code_sha256'] ||
          receipt['committed_identity_matches'] != true ||
          receipt['kernel_name'] != 'v2_write_file') {
        continue;
      }
      if (!steps.any(
        (step) =>
            step.id == receipt['step_id'] &&
            step.runId == receipt['run_id'] &&
            step.capability == receipt['kernel_name'] &&
            step.status == AgentRunStepStatus.completed,
      )) {
        continue;
      }
      final path = WorkspacePath.tryParse(receipt['path'] as String);
      if (path == null) continue;
      try {
        final before = await files.stat(scope, path);
        if (before?.fileUuid != receipt['file_uuid'] ||
            before?.revision != receipt['revision'] ||
            before?.contentHash != receipt['content_sha256']) {
          continue;
        }
        final bytes = await files.readBytes(
          scope,
          path,
          maxBytes: 8 * 1024 * 1024,
        );
        final after = await files.stat(scope, path);
        if (after?.fileUuid == before?.fileUuid &&
            after?.revision == before?.revision &&
            sha256.convert(bytes).toString() == receipt['content_sha256']) {
          qualified.add('write_file');
        }
      } catch (error) {
        diagnostics.add({
          'step_id': receipt['step_id'],
          'witness_status': 'unavailable_at_qualification',
          'failure_type': error.runtimeType.toString(),
        });
      }
    }
    return qualified;
  }
}

class _ObservedWrite implements AgentCapabilityExecutor {
  _ObservedWrite(
    this.delegate,
    this.files,
    this.contexts,
    this.db,
    this.writes,
  );
  final AgentCapabilityExecutor delegate;
  final WorkspaceFileStore files;
  final RuntimeRunContextRegistry contexts;
  final AppDatabase db;
  final EvaluationNativeWrites writes;
  @override
  AgentCapabilityDefinition get definition => delegate.definition;
  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    if (definition.name != 'v2_write_file') return delegate.execute(call);
    final parent = Zone.current[writes._parentKey];
    if (parent is! Map || parent['run_id'] != call.run.id) {
      return delegate.execute(call);
    }
    final turn = contexts.lookup(call.run.id);
    final raw = call.arguments['path'];
    final path = raw is String ? WorkspacePath.tryParse(raw) : null;
    if (turn == null || path == null) return delegate.execute(call);
    final stepId = evaluationInvocationFor(call)?.stepId;
    WorkspaceEntry? prior;
    try {
      prior = await files.stat(turn.workspace, path);
    } catch (error) {
      writes.diagnostics.add({
        'run_id': call.run.id,
        'witness_status': 'unavailable_before_native_write',
        'failure_type': error.runtimeType.toString(),
      });
      return delegate.execute(call);
    }
    final result = await delegate.execute(call);
    if (result.hasError || stepId == null) {
      return result;
    }
    try {
      final before = await files.stat(turn.workspace, path);
      if (before == null ||
          result.data['file_id'] != before.fileUuid ||
          result.data['revision'] != before.revision ||
          (prior != null &&
              prior.fileUuid == before.fileUuid &&
              prior.revision == before.revision)) {
        return result;
      }
      final bytes = await files.readBytes(
        turn.workspace,
        path,
        maxBytes: 8 * 1024 * 1024,
      );
      final after = await files.stat(turn.workspace, path);
      final receipt = <String, Object?>{
        'contract': nativeNestedRequiredToolsContract,
        'run_id': call.run.id,
        'step_id': stepId,
        'kernel_name': definition.name,
        'parent_call_id': parent['call_id'],
        'parent_code_sha256': parent['code_sha256'],
        'arguments_sha256': _digest(_canonical(call.arguments)),
        'path': path.display,
        'file_uuid': before.fileUuid,
        'revision': before.revision,
        'content_sha256': sha256.convert(bytes).toString(),
        'bytes': bytes.length,
        'committed_identity_matches':
            after?.fileUuid == before.fileUuid &&
            after?.revision == before.revision &&
            after?.contentHash == sha256.convert(bytes).toString(),
      };
      writes.receipts.add(receipt);
      writes._seals.add(_digest(receipt));
    } catch (error) {
      writes.diagnostics.add({
        'run_id': call.run.id,
        'kernel_name': definition.name,
        'witness_status': 'unavailable_after_native_commit',
        'failure_type': error.runtimeType.toString(),
      });
    }
    return result;
  }
}
