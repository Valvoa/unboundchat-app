// SPDX-License-Identifier: MIT
// Sealed-source admission and actual delivery only; no factual model verdict.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../../../helpers/research_evaluation/evaluation_reasoner.dart';
import '../../../../../helpers/research_evaluation/evaluation_fixture_blobs.dart';
import '../../../../../helpers/research_evaluation/evaluation_seed_aliases.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';

class _RangeReasoner extends AtomicEvaluationReasoner {
  _RangeReasoner(super.directory, this.requirements, this.seeds);
  final List<Map<String, Object?>> requirements;
  final Map<String, List<int>> seeds;
  final deliveries = <Map<String, Object?>>[];
  int calls = 0;

  @override
  Future<Map<String, Object?>> call(Map<String, Object?> request) async {
    final index = calls++;
    if (index > 0) {
      final required = requirements[index - 1];
      final messages = ((request['payload'] as Map)['messages'] as List)
          .cast<Map>();
      final message = messages.lastWhere((m) => m['role'] == 'tool');
      var text = message['content'] as String;
      const closing = '\n</untrusted_tool_result>';
      if (text.startsWith('<untrusted_tool_result')) {
        final start = text.indexOf('\n\n');
        expect(start, greaterThan(0));
        expect(text.endsWith(closing), true);
        text = text.substring(start + 2, text.length - closing.length);
      }
      final body = jsonDecode(text) as Map;
      final content = body['content'] as String;
      final offset = required['offset'] as int;
      final limit = required['limit'] as int;
      final lines = utf8.decode(seeds[required['path']]!).split('\n');
      final selected = lines.skip(offset - 1).take(limit).toList();
      final expected = selected
          .asMap()
          .entries
          .map((e) => '${offset + e.key}|${e.value}')
          .join('\n');
      expect(content, expected);
      deliveries.add({
        'path': required['path'],
        'offset': offset,
        'limit': limit,
        'source_sha256': required['sha256'],
        'tool_call_id': message['tool_call_id'],
        'main_request_sequence': request['sequence'],
        'returned_content_sha256': sha256
            .convert(utf8.encode(content))
            .toString(),
        'returned_content_bytes': utf8.encode(content).length,
        'returned_line_count': selected.length,
      });
    }
    return {
      'content': index == requirements.length
          ? 'Controlled delivery only.'
          : '',
      'complete': index == requirements.length,
      'tool_calls': [
        if (index < requirements.length)
          {
            'name': 'read_file',
            'arguments_json': jsonEncode({
              'path': requirements[index]['path'],
              'offset': requirements[index]['offset'],
              'limit': requirements[index]['limit'],
            }),
          },
      ],
      'usage': {
        'input_tokens': 10,
        'output_tokens': 5,
        'cached_input_tokens': 0,
      },
    };
  }
}

void main() {
  final directory = Platform.environment['UNBOUND_Q19_SEALED_PREFLIGHT'];
  test(
    'Q19 parent retains strict unconfigured citation authority rejection',
    () async {
      final parent = File(
        '$directory/research-19-common-profile-local-sealed-baseline-v1.json',
      );
      expect(EvaluationTask.load(parent), throwsFormatException);
    },
    skip: directory == null
        ? 'Explicit protected sealed fixture required'
        : false,
  );
  test(
    'Q19 complete sealed seeds and declared ranges reach actual main transport',
    () async {
      final file = File(
        '$directory/research-19-common-profile-local-sealed-baseline-v2.json',
      );
      final before = await file.readAsBytes();
      expect(
        sha256.convert(before).toString(),
        '39c4aae288c16f3dc3840b47cd8ee9f31986b41856ce51d7224fffb232026b59',
      );
      final expanded = await resolveEvaluationFixtureBlobs(
        (jsonDecode(utf8.decode(before)) as Map).cast<String, Object?>(),
        file,
      );
      EvaluationTask.fromJson(expanded);
      final task = await EvaluationTask.load(file);
      expect(task.maps('seed_files'), hasLength(18));
      expect(task.oracles['independent_checks'], hasLength(66));
      expect(task.maps('source_routes'), isEmpty);
      expect(task.maps('fault_schedule'), isEmpty);
      final seeds = resolveEvaluationSeedBytes(task.maps('seed_files'));
      for (final seed in task.maps('seed_files')) {
        expect(sha256.convert(seeds[seed['path']]!).toString(), seed['sha256']);
      }
      final requirements = (task.oracles['required_local_sources'] as List)
          .cast<Map<String, Object?>>();
      expect(requirements, hasLength(4));
      final exchange = Directory(
        '$directory/app-controlled-sealed-delivery-v1',
      );
      await exchange.create(recursive: true);
      final reasoner = _RangeReasoner(exchange, requirements, seeds);
      final result = await runEvaluationTask(task: task, transport: reasoner);
      expect(reasoner.calls, 5);
      expect(reasoner.deliveries, hasLength(4));
      final checks = ((result['factual_quality'] as Map)['checks'] as List)
          .cast<Map>();
      final sourceChecks = checks
          .where((c) => c['oracle'] == 'required_local_source')
          .toList();
      expect(sourceChecks, hasLength(4));
      expect(sourceChecks.every((c) => c['passed'] == true), true);
      await File(
        '$directory/app-controlled-sealed-delivery-receipt-v1.json',
      ).writeAsString(
        jsonEncode({
          'qualification':
              'actual_production_tool_to_main_transport_zero_inference',
          'manifest_sha256': sha256.convert(before).toString(),
          'sealed_seed_count': seeds.length,
          'independent_check_count': 66,
          'range_deliveries': reasoner.deliveries,
          'source_checks': sourceChecks,
          'controlled_requests': reasoner.calls,
          'inference_calls': 0,
          'whole_question_completed': false,
          'factual_answers_not_attempted': true,
        }),
      );
      expect(await file.readAsBytes(), before);
    },
    skip: directory == null
        ? 'Explicit protected sealed fixture required'
        : false,
  );
}
