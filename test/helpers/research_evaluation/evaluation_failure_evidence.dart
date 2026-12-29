// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import 'research_evaluation_harness.dart';

/// Preserve bounded evidence before teardown; a partial artifact is not a pass.
Future<Map<String, Object?>> retainEvaluationFailureEvidence({
  required ResearchEvaluationHarness harness,
  required int chat,
  required List<Map<String, Object?>> artifacts,
  required Directory output,
}) async {
  if (artifacts.length > 128) {
    return {'status': 'not_captured', 'failure_type': 'artifact_count_bound'};
  }
  final scope = WorkspaceScopeBinding(conversationId: chat);
  final receipts = <Map<String, Object?>>[];
  var total = 0;
  for (var index = 0; index < artifacts.length; index++) {
    try {
      final raw = artifacts[index]['path'];
      final path = raw is String ? WorkspacePath.tryParse(raw) : null;
      if (path == null || path.mount != WorkspaceMount.chat) {
        receipts.add({'oracle_index': index, 'status': 'invalid_scope'});
        continue;
      }
      final before = await harness.files.stat(scope, path);
      if (before == null) {
        receipts.add({'oracle_index': index, 'status': 'absent'});
        continue;
      }
      final remaining = 32 * 1024 * 1024 - total;
      final bound = remaining < 8 * 1024 * 1024 ? remaining : 8 * 1024 * 1024;
      if (before.sizeBytes > bound) {
        receipts.add({'oracle_index': index, 'status': 'byte_bound'});
        continue;
      }
      final bytes = await harness.files.readBytes(scope, path, maxBytes: bound);
      final digest = sha256.convert(bytes).toString();
      final after = await harness.files.stat(scope, path);
      if (after == null ||
          before.fileUuid != after.fileUuid ||
          before.revision != after.revision ||
          before.contentHash != after.contentHash ||
          (before.contentHash != null && before.contentHash != digest)) {
        receipts.add({'oracle_index': index, 'status': 'identity_changed'});
        continue;
      }
      final file = File('${output.path}/partial-artifact-$index.bin');
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        receipts.add({'oracle_index': index, 'status': 'output_exists'});
        continue;
      }
      await file.writeAsBytes(bytes, flush: true);
      total += bytes.length;
      receipts.add({
        'oracle_index': index,
        'status': 'captured',
        'bytes': bytes.length,
        'sha256': digest,
        'file_uuid': before.fileUuid,
        'revision': before.revision,
      });
    } catch (error) {
      receipts.add({
        'oracle_index': index,
        'status': 'capture_failed',
        'failure_type': error.runtimeType.toString(),
      });
    }
  }
  return {
    'status': 'partial_evidence_only',
    'whole_original_question_completed': false,
    'model_requests': harness.model.requests.length,
    'completed_model_calls': harness.model.usageReceipts.length,
    'usage_receipts': harness.model.usageReceipts,
    'artifacts': receipts,
  };
}
