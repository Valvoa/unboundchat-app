// SPDX-License-Identifier: MIT
// Strict protected-pack admission; no model, source fetch or quality verdict.
import 'dart:io';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../../../helpers/research_evaluation/evaluation_seed_aliases.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';

void main() {
  final directory = Platform.environment['UNBOUND_PUBLIC_HEALTH_PREFLIGHT'];
  test(
    'sealed AMR pack admits complete tables and distinct local HTTP obligations',
    () async {
      final file = File(
        '$directory/research-08-neutral-baseline-v2-sealed.json',
      );
      final before = await file.readAsBytes();
      expect(
        sha256.convert(before).toString(),
        '9f5767bb7f8fc64b8b373bf6f32470deb7173acd289fefe8bae73d9abd2b56e4',
      );
      final task = await EvaluationTask.load(file);
      expect(task.maps('seed_files'), hasLength(5));
      expect(task.oracles['independent_checks'], hasLength(226));
      expect(task.maps('fault_schedule'), isEmpty);
      final seeds = resolveEvaluationSeedBytes(task.maps('seed_files'));
      final local = (task.oracles['required_local_sources'] as List)
          .cast<Map<String, Object?>>();
      expect(local, hasLength(2));
      for (final requirement in local) {
        expect(
          sha256.convert(seeds[requirement['path']]!).toString(),
          requirement['sha256'],
        );
      }
      expect(task.oracles['required_source_urls'], [
        'https://www.ecdc.europa.eu/en/about-us/networks/disease-networks-and-laboratory-networks/ears-net-data',
      ]);
      expect(await file.readAsBytes(), before);
    },
    skip: directory == null ? 'Protected captured source pack required' : false,
  );
  test(
    'native contract child preserves source facts and makes delivery explicit',
    () async {
      final parent = await EvaluationTask.load(
        File('$directory/research-08-neutral-baseline-v2-sealed.json'),
      );
      final file = File(
        '$directory/research-08-neutral-native-contract-v3-sealed.json',
      );
      final bytes = await file.readAsBytes();
      expect(
        sha256.convert(bytes).toString(),
        '9e81885eed6ee48b1c5f11407be7bc3c4c6ff21cc8a70712edcbca04f2179af8',
      );
      final child = await EvaluationTask.load(file);
      expect(jsonEncode(child.oracles), jsonEncode(parent.oracles));
      expect(child.question, startsWith(parent.question));
      expect(
        child.question,
        contains('Declared diagnostic delivery obligations'),
      );
      expect(await file.readAsBytes(), bytes);
    },
    skip: directory == null ? 'Protected captured source pack required' : false,
  );
}
