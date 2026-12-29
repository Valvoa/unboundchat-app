// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import '../../../../../helpers/research_evaluation/evaluation_catalog.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

void main() {
  test(
    'generated production catalogue records conditional and execution gaps',
    () async {
      final h = await ResearchEvaluationHarness.create(
        runId: 'catalog-only',
        reasoner: (_) async =>
            throw StateError('catalogue_must_not_request_a_model'),
      );
      addTearDown(h.close);
      final matrix = await generateCapabilityMatrix(h);
      final conditions = matrix['conditions'] as List;
      Map row(String id) =>
          conditions.singleWhere((row) => row['condition_id'] == id) as Map;
      Set<String> names(String id) => ((row(id)['function_tools'] as List).map(
        (t) => t['name'] as String,
      )).toSet();
      expect(names('no-function-tools'), isEmpty);
      expect(
        names('private').intersection({'memory', 'session_search'}),
        isEmpty,
      );
      expect(
        names('remote-child').intersection({
          'delegate_task',
          'clarify',
          'memory',
          'tasks',
          'cronjob',
        }),
        isEmpty,
      );
      expect(
        names('ssh-granted'),
        containsAll(['terminal', 'process', 'ssh_download', 'ssh_upload']),
      );
      expect(names('baseline').intersection({'terminal', 'process'}), isEmpty);
      expect(
        names(
          'platform-fuchsia',
        ).where((n) => n.startsWith('browser_') || n == 'execute_code'),
        isEmpty,
      );
      expect(matrix['metadata_gaps'], isNotEmpty);
      expect(h.model.requests, isEmpty);
      final output = Platform.environment['UNBOUND_RESEARCH_MATRIX_OUTPUT'];
      if (output != null) {
        await File(output).writeAsString(jsonEncode(matrix), flush: true);
      }
    },
  );
}
