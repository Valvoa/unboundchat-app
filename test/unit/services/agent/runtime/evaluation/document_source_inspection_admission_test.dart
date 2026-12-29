// SPDX-License-Identifier: MIT
// Prospective preprocessing admission only; no model or native parser credit.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../../../helpers/research_evaluation/evaluation_source_inspection.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('unknown document contract refuses before any admission', () {
    expect(
      () => sourceInspectionEnabled({
        'qualification': {'source_reproduction_contract': 'unknown'},
      }),
      throwsFormatException,
    );
  });
  test('document contract cannot mint asserted verification', () {
    final candidate = <String, Object?>{
      'qualification': {
        'source_reproduction_contract': 'fixed_document_reproduction_v2',
        'source_inspection_contract': 'source_inspection_evidence_v1',
        'local_source_contract': 'stable_native_source_union_v1',
      },
    };
    expect(sourceInspectionEnabled(candidate), isTrue);
    expect(() => EvaluationTask.fromJson(candidate), throwsFormatException);
  });
  test(
    'explicit document contract without runtime refuses before model',
    () async {
      final owner = await Directory.systemTemp.createTemp(
        'document-runtime-refusal-',
      );
      try {
        final manifest = File('${owner.path}/task.json');
        await manifest.writeAsString(
          jsonEncode({
            'qualification': {
              'source_reproduction_contract': 'fixed_document_reproduction_v2',
              'source_inspection_contract': 'source_inspection_evidence_v1',
              'local_source_contract': 'stable_native_source_union_v1',
            },
          }),
        );
        await expectLater(EvaluationTask.load(manifest), throwsFormatException);
      } finally {
        await owner.delete(recursive: true);
      }
    },
  );
}
