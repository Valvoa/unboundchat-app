// SPDX-License-Identifier: MIT
// Exact image admission and transparent observations of production file vision.
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/tools/media/vision_executor.dart';
import 'evaluation_seed_aliases.dart';

List<Map<String, Object?>> validateModelImageOracles(
  Map<String, Object?> task,
) {
  final oracles = task['oracles'] as Map? ?? const {};
  if (!oracles.containsKey('required_model_images')) return const [];
  final raw = oracles['required_model_images'];
  if (raw is! List ||
      raw.isEmpty ||
      raw.length > 8 ||
      (task['model_profile'] as Map?)?['supports_vision'] != true) {
    throw const FormatException('evaluation_model_image_declaration');
  }
  final seeds = (task['seed_files'] as List? ?? const []).cast<Map>();
  final bytes = resolveEvaluationSeedBytes(seeds.toList());
  final seen = <String>{};
  final result = <Map<String, Object?>>[];
  for (final row in raw) {
    if (row is! Map ||
        row.length != 4 ||
        row.keys.any(
          (key) =>
              !{'path', 'sha256', 'mime_type', 'required_tool'}.contains(key),
        ) ||
        row['path'] is! String ||
        row['sha256'] is! String ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(row['sha256'] as String) ||
        row['required_tool'] != 'vision_analyze' ||
        !{'image/png', 'image/jpeg', 'image/webp'}.contains(row['mime_type'])) {
      throw const FormatException('evaluation_model_image_declaration');
    }
    final path = row['path'] as String;
    final parsed = WorkspacePath.tryParse(path);
    final matching = seeds.where((seed) => seed['path'] == path).toList();
    if (parsed == null ||
        parsed.display != path ||
        parsed.mount != WorkspaceMount.chat ||
        !seen.add(path) ||
        matching.length != 1 ||
        bytes[path] == null ||
        matching.single['mime_type'] != row['mime_type'] ||
        sha256.convert(bytes[path]!).toString() != row['sha256']) {
      throw const FormatException('evaluation_model_image_seed_binding');
    }
    result.add(Map.unmodifiable(row.cast<String, Object?>()));
  }
  return List.unmodifiable(result);
}

/// Searches only actual structured tool-message image parts, never text/stdout.
bool modelRequestHasImage({
  required List<Map<String, Object?>> requests,
  required String callId,
  required String mime,
  required String digest,
}) {
  for (final request in requests) {
    final payload = request['payload'];
    if (payload is! Map || payload['messages'] is! List) continue;
    for (final message in payload['messages'] as List) {
      if (message is! Map ||
          message['role'] != 'tool' ||
          message['tool_call_id'] != callId ||
          message['content'] is! List) {
        continue;
      }
      for (final part in message['content'] as List) {
        if (part is! Map ||
            part['type'] != 'image_url' ||
            part['image_url'] is! Map) {
          continue;
        }
        final url = (part['image_url'] as Map)['url'];
        final prefix = 'data:$mime;base64,';
        if (url is! String ||
            !url.startsWith(prefix) ||
            url.length > 12 * 1024 * 1024) {
          continue;
        }
        try {
          final bytes = base64Decode(url.substring(prefix.length));
          if (bytes.length <= 8 * 1024 * 1024 &&
              sha256.convert(bytes).toString() == digest) {
            return true;
          }
        } on FormatException {
          continue; // Malformed image parts cannot establish a proof.
        }
      }
    }
  }
  return false;
}

class EvaluationModelImages {
  final receipts = <Map<String, Object?>>[];
  AgentCapabilityExecutor observe(
    RuntimeVisionFileExecutor delegate,
    AppDatabase db,
  ) => _ObservedVision(delegate, db, this);

  Future<Map<String, Object?>> prove({
    required Map<String, Object?> oracle,
    required Map<String, Object?> seed,
    required WorkspaceFileStore files,
    required WorkspaceScopeBinding scope,
    required List<SessionMessage> messages,
    required List<AgentRunStep> steps,
    required List<Map<String, Object?>> requests,
  }) async {
    final path = oracle['path'] as String;
    final digest = oracle['sha256'] as String;
    final mime = oracle['mime_type'] as String;
    final proof = <String, Object?>{
      'oracle': 'model_image',
      'path': path,
      'sha256': digest,
      'passed': false,
    };
    final observations = receipts
        .where(
          (r) =>
              r['path'] == path &&
              r['sha256'] == digest &&
              r['mime_type'] == mime &&
              r['file_uuid'] == seed['file_uuid'] &&
              r['revision'] == seed['revision'] &&
              r['identity_stable'] == true &&
              steps.any(
                (s) =>
                    s.id == r['step_id'] &&
                    s.runId == r['run_id'] &&
                    s.capability == 'v2_vision_analyze_file' &&
                    s.status == AgentRunStepStatus.completed,
              ),
        )
        .toList();
    for (final observation in observations) {
      for (final tool in messages.where(
        (m) =>
            m.role == SessionRole.tool &&
            m.toolName == 'vision_analyze' &&
            m.display.outcome == SessionToolOutcome.ok &&
            m.turnRunId == observation['run_id'],
      )) {
        final callId = tool.toolCallId;
        if (callId == null || callId != observation['tool_call_id']) continue;
        final calls = messages
            .where((m) => m.role == SessionRole.assistant && m.seq < tool.seq)
            .expand((m) => m.toolCalls)
            .where((c) => c.id == callId && c.name == 'vision_analyze')
            .toList();
        if (calls.length != 1) continue;
        Object? args;
        try {
          args = jsonDecode(calls.single.argumentsJson);
        } on FormatException {
          continue;
        }
        if (args is! Map || args['image_url'] != path) continue;
        for (final part in tool.content.whereType<SessionImagePart>()) {
          if (part.mimeType != mime) continue;
          final entry = await files.stat(scope, part.file.path);
          if (entry == null ||
              entry.fileUuid != part.file.fileUuid ||
              entry.revision != part.file.revision ||
              entry.sizeBytes > 8 * 1024 * 1024) {
            continue;
          }
          final content = await files.readBytes(
            scope,
            part.file.path,
            maxBytes: 8 * 1024 * 1024,
          );
          if (sha256.convert(content).toString() != digest ||
              !modelRequestHasImage(
                requests: requests,
                callId: callId,
                mime: mime,
                digest: digest,
              )) {
            continue;
          }
          return {
            ...proof,
            'passed': true,
            'step_id': observation['step_id'],
            'run_id': observation['run_id'],
            'tool_call_id': callId,
            'source_file_uuid': seed['file_uuid'],
            'source_revision': seed['revision'],
            'tool_image_file_uuid': entry.fileUuid,
            'tool_image_revision': entry.revision,
            'structured_model_image_sha256': digest,
          };
        }
      }
    }
    return proof;
  }
}

class _ObservedVision implements AgentCapabilityExecutor {
  _ObservedVision(this.delegate, this.db, this.observations);
  final RuntimeVisionFileExecutor delegate;
  final AppDatabase db;
  final EvaluationModelImages observations;
  @override
  AgentCapabilityDefinition get definition => delegate.definition;
  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final raw = call.arguments['path'];
    final path = raw is String ? WorkspacePath.tryParse(raw) : null;
    final turn = delegate.contexts.lookup(call.run.id);
    final before = path == null || turn == null
        ? null
        : await delegate.files().stat(turn.workspace, path);
    final steps = (await db.select(db.agentRunSteps).get())
        .where(
          (s) =>
              s.runId == call.run.id &&
              s.capability == definition.name &&
              s.status == AgentRunStepStatus.running,
        )
        .toList();
    final assistantRows =
        (await db.select(db.agentSessionMessages).get())
            .where(
              (m) =>
                  m.active &&
                  m.turnRunId == call.run.id &&
                  m.role == 'assistant' &&
                  m.toolCallsJson != null,
            )
            .toList()
          ..sort((a, b) => b.seq.compareTo(a.seq));
    final matchingCalls = <String>[];
    if (assistantRows.isNotEmpty && path != null) {
      final calls = jsonDecode(assistantRows.first.toolCallsJson!) as List;
      for (final candidate in calls.cast<Map>()) {
        if (candidate['name'] != 'vision_analyze') continue;
        final arguments = jsonDecode(candidate['arguments'] as String) as Map;
        if (arguments['image_url'] == path.display &&
            candidate['id'] is String) {
          matchingCalls.add(candidate['id'] as String);
        }
      }
    }
    final result = await delegate.execute(call);
    if (result.hasError ||
        path == null ||
        turn == null ||
        before == null ||
        steps.length != 1 ||
        result.data['path'] != path.display) {
      return result;
    }
    final after = await delegate.files().stat(turn.workspace, path);
    for (final attachment in result.imageAttachments) {
      final bytes = base64Decode(attachment.base64Data);
      observations.receipts.add({
        'run_id': call.run.id,
        'step_id': steps.single.id,
        'tool_call_id': matchingCalls.length == 1 ? matchingCalls.single : null,
        'path': path.display,
        'file_uuid': before.fileUuid,
        'revision': before.revision,
        'identity_stable':
            after?.fileUuid == before.fileUuid &&
            after?.revision == before.revision,
        'sha256': sha256.convert(bytes).toString(),
        'mime_type': attachment.mimeType,
      });
    }
    return result;
  }
}
