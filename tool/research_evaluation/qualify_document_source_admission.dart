// SPDX-License-Identifier: MIT
// Explicit operator controller; never discovered as a portable test.
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import '../../test/helpers/research_evaluation/evaluation_source_inspection.dart';
import '../../test/helpers/research_evaluation/evaluation_task.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final root = Platform.environment['UNBOUND_DOCUMENT_ADMISSION_ROOT'];
  final declaredSha =
      Platform.environment['UNBOUND_SOURCE_INSPECTION_PROFILE_SHA256'];
  final destination = Platform.environment['UNBOUND_DOCUMENT_ADMISSION_OUTPUT'];
  if (root == null ||
      !root.startsWith('/') ||
      declaredSha == null ||
      !RegExp(r'^[a-f0-9]{64}$').hasMatch(declaredSha) ||
      destination == null ||
      !destination.startsWith('/')) {
    throw StateError(
      'Declare operator root, exact profile SHA and exclusive output',
    );
  }
  test('output admission is exclusive', () async {
    expect(
      await FileSystemEntity.type(destination, followLinks: false),
      FileSystemEntityType.notFound,
    );
    final created = await Process.run('mkdir', [
      '--mode=700',
      '--',
      destination,
    ]);
    expect(created.exitCode, 0);
  });
  test(
    'actual closed Q07 graph admits identical complete preprocessing bytes',
    () async {
      final base = Directory(root);
      final manifest = File(
        '${base.path}/research-07-fixed-document-v2-pretrial.json',
      );
      final profile = File('${base.path}/operator-profile-v2.json');
      final boundary = File(
        '${base.path}/research-07-fixed-document-v2-pretrial.app-boundary.json',
      );
      final environment = <String, String>{
        'UNBOUND_SOURCE_INSPECTION_PROFILE_FILE': profile.path,
        'UNBOUND_SOURCE_INSPECTION_PROFILE_SHA256': declaredSha,
      };
      final runtime = await sourceInspectionRuntimeFromEnvironment(
        environment,
        manifest,
        boundary,
      );
      final task = await EvaluationTask.load(
        manifest,
        sourceInspectionRuntime: runtime,
      );
      final receipt = task.sourceInspection!.receipt;
      expect((receipt['sources'] as List).length, 11);
      expect(receipt['native_consumption_qualified'], isFalse);
      expect(receipt['network_acquisition_qualified'], isFalse);
      expect(receipt['mandatory_fault_recovery_qualified'], isFalse);
      await expectLater(EvaluationTask.load(manifest), throwsFormatException);
      final asserted = jsonDecode(await manifest.readAsString()) as Map;
      expect(
        () => EvaluationTask.fromJson(asserted.cast<String, Object?>()),
        throwsFormatException,
      );
      await expectLater(
        sourceInspectionRuntimeFromEnvironment(
          {
            ...environment,
            'UNBOUND_SOURCE_INSPECTION_PROFILE_SHA256': '0' * 64,
          },
          manifest,
          boundary,
        ),
        throwsFormatException,
      );
      await File('$destination/preprocessing-admission.json').writeAsString(
        jsonEncode({
          'new_model_calls': 0,
          'source_count': 11,
          'preprocessing_only': true,
          'source_inspection_receipt': receipt,
        }),
      );
    },
  );
}
