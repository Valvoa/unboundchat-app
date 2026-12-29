// SPDX-License-Identifier: MIT
// Controlled decisions only: exact production source reads reach main transport.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/tools/media/vision_executor.dart';

import '../../../../../helpers/research_evaluation/evaluation_reasoner.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';

class _SourceDeliveryReasoner extends AtomicEvaluationReasoner {
  _SourceDeliveryReasoner(super.directory, this.requirements, this.proofs);
  final List<Map> requirements;
  final List<Map> proofs;
  final deliveries = <Map<String, Object?>>[];
  int calls = 0;

  @override
  Future<Map<String, Object?>> call(Map<String, Object?> request) async {
    final previous = calls++ - 1;
    if (previous >= 0 && previous < requirements.length) {
      final payload = request['payload'] as Map;
      final message = (payload['messages'] as List).cast<Map>().lastWhere(
        (m) => m['role'] == 'tool',
      );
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
      final digest = sha256.convert(utf8.encode(content)).toString();
      expect(digest, proofs[previous]['expected_model_content_sha256']);
      expect(
        utf8.encode(content).length,
        proofs[previous]['expected_content_bytes'],
      );
      deliveries.add({
        'path': requirements[previous]['path'],
        'offset': requirements[previous]['offset'],
        'limit': requirements[previous]['limit'],
        'tool_call_id': message['tool_call_id'],
        'main_request_sequence': request['sequence'],
        'returned_content_sha256': digest,
        'returned_content_bytes': utf8.encode(content).length,
      });
    }
    final index = calls - 1;
    return {
      'content': index > requirements.length ? 'Controlled delivery only.' : '',
      'complete': index > requirements.length,
      'tool_calls': [
        if (index < requirements.length)
          {
            'name': 'read_file',
            'arguments_json': jsonEncode({
              'path': requirements[index]['path'],
              'offset': requirements[index]['offset'],
              'limit': requirements[index]['limit'],
            }),
          }
        else if (index == requirements.length)
          {
            'name': 'vision_analyze',
            'arguments_json': jsonEncode({
              'image_url': '/chat/research-05/sources/siemens-sg8-page5.png',
              'question':
                  'Load the supplied image for controlled transport qualification.',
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
  final directory =
      Platform.environment['UNBOUND_Q05_LOCAL_PREFLIGHT_DIRECTORY'];
  test(
    'Q05 exact local table-method ranges and image reach actual main transport',
    () async {
      final file = File(
        '$directory/research-05-common-profile-local-source-v2.json',
      );
      final bytes = await file.readAsBytes();
      expect(
        sha256.convert(bytes).toString(),
        'efc66bdb17e9d3ceba72c763035a8d638cd1af8a37d8eac4772ef862d8996f1d',
      );
      final task = await EvaluationTask.load(file);
      final declaration =
          jsonDecode(
                await File(
                  '$directory/declared-range-contract-v2.json',
                ).readAsString(),
              )
              as Map;
      final requirements = (task.oracles['required_local_sources'] as List)
          .cast<Map>();
      final proofs = (declaration['range_proofs'] as List).cast<Map>();
      final exchange = Directory('$directory/app-controlled-delivery');
      await exchange.create(recursive: true);
      final transport = _SourceDeliveryReasoner(exchange, requirements, proofs);
      final result = await runEvaluationTask(
        task: task,
        transport: transport,
        additionalExecutors: (dependencies) => [
          RuntimeVisionFileExecutor(
            contexts: dependencies.contexts,
            files: () => dependencies.files,
          ),
          RuntimeVisionDataExecutor(dependencies.contexts),
        ],
      );
      await File(
        '$directory/app-controlled-delivery-attempt-v1.json',
      ).writeAsString(
        jsonEncode({
          'result_keys': result.keys.toList(),
          'lifecycle': result['lifecycle'],
          'status': result['status'],
          'error_type': result['error_type'],
          'error': result['error'],
          'controlled_requests': transport.calls,
        }),
      );
      expect(transport.deliveries, hasLength(requirements.length));
      final checks = ((result['factual_quality'] as Map)['checks'] as List)
          .cast<Map>();
      final sourceChecks = checks
          .where((c) => c['oracle'] == 'required_local_source')
          .toList();
      expect(sourceChecks, hasLength(requirements.length));
      expect(sourceChecks.every((c) => c['passed'] == true), true);
      expect(
        checks.where((c) => c['oracle'] == 'model_image').single['passed'],
        true,
      );
      await File(
        '$directory/app-controlled-delivery-receipt-v1.json',
      ).writeAsString(
        jsonEncode({
          'qualification':
              'actual_production_tool_to_main_transport_zero_inference',
          'manifest_sha256': sha256.convert(bytes).toString(),
          'source_checks': sourceChecks,
          'range_deliveries': transport.deliveries,
          'image_check': checks
              .where((c) => c['oracle'] == 'model_image')
              .single,
          'controlled_requests': transport.calls,
          'inference_calls': 0,
          'whole_question_completed': false,
          'factual_answers_not_attempted': true,
        }),
      );
      expect(await file.readAsBytes(), bytes);
    },
    skip: directory == null
        ? 'Explicit protected fixture directory required'
        : false,
  );
}
