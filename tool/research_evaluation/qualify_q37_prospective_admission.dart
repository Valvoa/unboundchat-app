// SPDX-License-Identifier: MIT
// New prospective metadata admission; immutable prior Q37 scores are unrelated.
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../test/helpers/research_evaluation/evaluation_native_task_boundary.dart';
import '../../test/helpers/research_evaluation/evaluation_source_inspection.dart';
import '../../test/helpers/research_evaluation/evaluation_task.dart';

const _id = 'research-37-source-inspection-nested-readback-v6-prospective-v2';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final rootPath = Platform.environment['UNBOUND_Q37_PROSPECTIVE_ROOT'];
  if (rootPath == null || !rootPath.startsWith('/')) {
    throw StateError('Declare absolute UNBOUND_Q37_PROSPECTIVE_ROOT');
  }
  final profileSha =
      Platform.environment['UNBOUND_SOURCE_INSPECTION_PROFILE_SHA256'];
  if (profileSha == null || !RegExp(r'^[a-f0-9]{64}$').hasMatch(profileSha)) {
    throw StateError('Declare UNBOUND_SOURCE_INSPECTION_PROFILE_SHA256');
  }
  test(
    'Q37 prospective child cold admission keeps source and oracle contract',
    () async {
      final requested =
          Platform.environment['UNBOUND_Q37_PROSPECTIVE_COLD_OUTPUT'];
      if (requested == null || !requested.startsWith('/')) {
        throw StateError(
          'Declare absolute UNBOUND_Q37_PROSPECTIVE_COLD_OUTPUT',
        );
      }
      if (await FileSystemEntity.type(requested, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const FormatException('admission_output_already_exists');
      }
      final created = await Process.run('mkdir', [
        '--mode=700',
        '--',
        requested,
      ]);
      if (created.exitCode != 0) {
        throw const FormatException('admission_output_create_failed');
      }
      final output = Directory(requested);
      final manifest = File('$rootPath/$_id.json');
      final boundary = File('$rootPath/$_id.app-boundary.json');
      expect(
        sha256.convert(await manifest.readAsBytes()).toString(),
        '031118c6db468b89df17c603d50d035466c2791694b3bf48825a4a0164e6b94d',
      );
      expect(
        sha256.convert(await boundary.readAsBytes()).toString(),
        'b13b0cdd7676204347f55c1f9522628737afa8c6dfac424af11a5e3bd7e85524',
      );
      final runtime = await sourceInspectionRuntimeFromEnvironment(
        {
          'UNBOUND_SOURCE_INSPECTION_PROFILE_FILE':
              '$rootPath/source-inspection-runtime-profile-v1.json',
          'UNBOUND_SOURCE_INSPECTION_PROFILE_SHA256': profileSha,
        },
        manifest,
        boundary,
      );
      final task = await EvaluationTask.load(
        manifest,
        sourceInspectionRuntime: runtime,
      );
      final parentFile = File(task.json['parent_manifest_path'] as String);
      expect(
        sha256.convert(await parentFile.readAsBytes()).toString(),
        task.json['parent_manifest_sha256'],
      );
      final parent = jsonDecode(await parentFile.readAsString()) as Map;
      for (final key in [
        'question',
        'original_prompt',
        'seed_files',
        'source_routes',
        'source_receipts',
        'oracles',
        'budgets',
        'model_profile',
        'fault_schedule',
        'permission_controls',
        'whole_question_remaining_gaps',
      ]) {
        expect(task.json[key], parent[key], reason: key);
      }
      expect(
        task.qualification['required_tool_contract'],
        'native_nested_required_tools_v1',
      );
      expect(task.qualification['whole_original_question_completed'], false);
      expect(task.maps('source_routes'), hasLength(11));
      expect(task.oracles['independent_checks'], hasLength(15));
      expect(task.oracles['required_local_sources'], hasLength(27));
      final cold = await EvaluationNativeTaskBoundary.prepare(
        task: task,
        manifest: boundary,
      );
      try {
        expect(
          cold.owner.metadata,
          task.qualification['evaluation_surface_boundary'],
        );
        expect(cold.receipt['url_capture_supported_http'], isEmpty);
        expect(
          cold.receipt['url_capture_unsupported_task_urls'],
          hasLength(11),
        );
      } finally {
        await cold.owner.close();
        await cold.restoreAfterRetirement();
      }
      expect(cold.owner.isRetired, true);
      await File('${output.path}/receipt.json').writeAsString(
        jsonEncode({
          'task_sha256': sha256
              .convert(await manifest.readAsBytes())
              .toString(),
          'boundary_sha256': sha256
              .convert(await boundary.readAsBytes())
              .toString(),
          'cold_owner_retired': true,
          'model_requests': 0,
          'inference_calls': 0,
          'qualification':
              'cold_admission_only_not_source_or_artifact_execution',
        }),
      );
    },
  );
}
