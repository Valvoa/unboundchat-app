// SPDX-License-Identifier: MIT
// Packaging admission only; no factual qualification, model calls or dispatcher.
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';
import '../../../../../helpers/research_evaluation/evaluation_fixture_blobs.dart';
import '../../../../../helpers/research_evaluation/evaluation_seed_aliases.dart';

void main() {
  final directory =
      Platform.environment['UNBOUND_SEALED_FIXTURE_PREFLIGHT_DIRECTORY'];
  const hashes = {
    'research-01-neutral-baseline-v2-sealed.json':
        '0af79321cc1f483ce82fe16107e534afae4e54c494a15cda721d317c679d0e62',
    'research-03-neutral-baseline-v2-sealed.json':
        '79e18eee1774610b72c70f17b5982a8cb5e6673191b0db0f3b87f501ef4b1651',
    'research-05-neutral-baseline-v3-sealed.json':
        '46a2e53f3ecf52c8245fa7fc958fd3539e5656ac3238ee653e493d3b7573b3ad',
    'research-06-neutral-baseline-v4-sealed.json':
        '993fef5a6bdf415d1b90b270628a10f8c86f952a43adba7477bf6c3bf35b8073',
  };
  test(
    'fresh vision child admits declared profile and exact page PNG only',
    () async {
      final file = File(
        '$directory/research-05-neutral-baseline-v4-sealed.json',
      );
      final raw = await file.readAsBytes();
      expect(
        sha256.convert(raw).toString(),
        'c8ca86f09377e486691edb573303d24647542234eef862f97d0794b62b956575',
      );
      final task = await EvaluationTask.load(file);
      expect(task.supportsVision, true);
      expect(task.model.supportsVision, true);
      expect(task.oracles['required_tools'], contains('vision_analyze'));
      final seeds = resolveEvaluationSeedBytes(task.maps('seed_files'));
      expect(
        sha256
            .convert(seeds['/chat/research-05/sources/siemens-sg8-page5.png']!)
            .toString(),
        '689f5a0931198e7205b30db778ac27fabe1aeb9605c20a51a734da9b9e9141be',
      );
      expect(await file.readAsBytes(), raw);
      await File(
        '${file.path}.dart-vision-packaging-preflight.json',
      ).writeAsString(
        const JsonEncoder.withIndent('  ').convert({
          'status': 'packaging_admission_passed',
          'manifest_sha256':
              'c8ca86f09377e486691edb573303d24647542234eef862f97d0794b62b956575',
          'model_calls': 0,
          'actual_vision_inference': false,
          'factual_graphic_interpretation_qualified': false,
          'qualification':
              'strict declared vision profile and exact sealed page PNG only; controlled production mainimage route proof is separate',
        }),
      );
    },
    skip: directory == null
        ? 'Explicit protected fixture directory required'
        : false,
  );
  test(
    'fresh image oracle child preserves exact vision parent',
    () async {
      final parent = File(
        '$directory/research-05-neutral-baseline-v4-sealed.json',
      );
      final file = File(
        '$directory/research-05-neutral-baseline-v5-sealed.json',
      );
      final raw = await file.readAsBytes();
      expect(
        sha256.convert(raw).toString(),
        '76a7cda6031b5dd116e0afcf1623740a1ff2c8af0d620d7038e9ca6518c3b751',
      );
      final before = (jsonDecode(await parent.readAsString()) as Map)
          .cast<String, Object?>();
      final after = (jsonDecode(utf8.decode(raw)) as Map)
          .cast<String, Object?>();
      expect(
        after.keys
            .where((key) => jsonEncode(after[key]) != jsonEncode(before[key]))
            .toSet(),
        {'id', 'oracles'},
      );
      final task = await EvaluationTask.load(file);
      expect(task.oracles['required_model_images'], [
        {
          'path': '/chat/research-05/sources/siemens-sg8-page5.png',
          'sha256':
              '689f5a0931198e7205b30db778ac27fabe1aeb9605c20a51a734da9b9e9141be',
          'mime_type': 'image/png',
          'required_tool': 'vision_analyze',
        },
      ]);
      expect(task.supportsVision, true);
      expect(await file.readAsBytes(), raw);
      await File('${file.path}.dart-image-oracle-preflight.json').writeAsString(
        jsonEncode({
          'status': 'packaging_and_image_oracle_admission_passed',
          'manifest_sha256': sha256.convert(raw).toString(),
          'model_calls': 0,
          'factual_graphic_interpretation_qualified': false,
        }),
      );
    },
    skip: directory == null
        ? 'Explicit protected fixture directory required'
        : false,
  );
  for (final entry in hashes.entries) {
    test(
      'actual sealed packaging admission ${entry.key}',
      () async {
        final file = File('$directory/${entry.key}');
        final raw = await file.readAsBytes();
        expect(sha256.convert(raw).toString(), entry.value);
        expect(raw.length, lessThanOrEqualTo(4 * 1024 * 1024));
        final packaged = jsonDecode(utf8.decode(raw)) as Map;
        EvaluationTask.fromJson(
          await resolveEvaluationFixtureBlobs(
            packaged.cast<String, Object?>(),
            file,
          ),
        );
        final task = await EvaluationTask.load(file);
        final parentName = entry.key.startsWith('research-05')
            ? 'research-05-neutral-baseline-v2.json'
            : '${entry.key.substring(0, 11)}-neutral-baseline-v1.json';
        final parentFile = File('$directory/$parentName');
        final parent = jsonDecode(await parentFile.readAsString()) as Map;
        if (entry.key.startsWith('research-06')) {
          final oracles = parent['oracles'] as Map;
          oracles['required_local_sources'] = oracles.remove('local_sources');
          final currentControls = task.maps('permission_controls');
          final currentUrls =
              (currentControls.first['match'] as Map)['resources'] as List;
          expect(
            currentUrls.toSet(),
            task.maps('source_routes').map((route) => route['url']).toSet(),
          );
          final oldMatch =
              ((parent['permission_controls'] as List).first as Map)['match']
                  as Map;
          expect(
            (oldMatch['resources'] as List).toSet().containsAll(currentUrls),
            true,
          );
          oldMatch['resources'] =
              currentUrls; // Reviewed narrowing to actual routes.
        }
        for (final key in ['oracles', 'permission_controls', 'source_routes']) {
          expect(task.json[key], parent[key]);
        }
        expect(task.question.startsWith(parent['question'] as String), true);
        final currentSeeds = resolveEvaluationSeedBytes(
          task.maps('seed_files'),
        );
        final parentSeeds = resolveEvaluationSeedBytes(
          (parent['seed_files'] as List).cast<Map>(),
        );
        expect(currentSeeds, parentSeeds);
        final seedProofs = <Map<String, Object?>>[];
        for (final seed in (packaged['seed_files'] as List).cast<Map>()) {
          final bytes = currentSeeds[seed['path']]!;
          expect(sha256.convert(bytes).toString(), seed['content_blob_sha256']);
          expect(seed['sha256'], seed['content_blob_sha256']);
          seedProofs.add({
            'path': seed['path'],
            'sha256': seed['sha256'],
            'bytes': bytes.length,
          });
        }
        expect(await file.readAsBytes(), raw);
        await File('${file.path}.dart-packaging-preflight.json').writeAsString(
          '${const JsonEncoder.withIndent('  ').convert({'status': 'packaging_admission_passed', 'manifest_sha256': entry.value, 'model_calls': 0, 'network_requests': 0, 'complete_factual_review': false, 'qualification': 'exact sealed blob expansion, approved names-only schema and Q06 permission narrowing only; no factual, method, vision, ZIP or answer trial credit', 'sources': seedProofs})}\n',
        );
      },
      skip: directory == null
          ? 'Explicit protected fixture directory required'
          : false,
    );
  }
}
