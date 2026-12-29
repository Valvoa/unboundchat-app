// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../../../helpers/research_evaluation/evaluation_owned_reasoner.dart';

void main() {
  test(
    'large native evidence uses a bounded hash-bound terminal envelope',
    () async {
      final root = await Directory.systemTemp.createTemp('owned-terminal-');
      addTearDown(() => root.delete(recursive: true));
      final reasoner = EvaluationOwnedReasoner(root, phases: {'main'});
      final evidence = <String, Object?>{
        'version': 1,
        'run_id': 'large-evidence',
        'operation': 'terminal',
        'payload': {
          'status': 'measured',
          'surface_retired': true,
          'complete_evidence': List.generate(12000, (i) => 'source-receipt-$i'),
        },
      };
      await reasoner.publish('terminal.json', evidence);
      final terminal = File('${root.path}/terminal.json');
      expect(await terminal.length(), lessThanOrEqualTo(65536));
      final envelope = jsonDecode(await terminal.readAsString()) as Map;
      final payload = envelope['payload'] as Map;
      expect(payload['status'], 'measured');
      expect(payload['surface_retired'], true);
      final reference = payload['evidence_receipt'] as Map;
      expect(reference['file'], 'full-terminal-receipt.json');
      final bytes = await File(
        '${root.path}/${reference['file']}',
      ).readAsBytes();
      expect(reference['bytes'], bytes.length);
      expect(reference['sha256'], sha256.convert(bytes).toString());
      expect(jsonDecode(utf8.decode(bytes)), evidence);
    },
  );

  test('small cold failure retains its existing terminal payload', () async {
    final root = await Directory.systemTemp.createTemp('owned-terminal-cold-');
    addTearDown(() => root.delete(recursive: true));
    final reasoner = EvaluationOwnedReasoner(root, phases: {'main'});
    final failure = <String, Object?>{
      'version': 1,
      'run_id': 'cold',
      'operation': 'terminal',
      'payload': {'status': 'runner_failed', 'model_requests_published': 0},
    };
    await reasoner.publish('terminal.json', failure);
    expect(
      jsonDecode(await File('${root.path}/terminal.json').readAsString()),
      failure,
    );
    expect(
      await File('${root.path}/full-terminal-receipt.json').exists(),
      false,
    );
  });
}
