// SPDX-License-Identifier: MIT
// Controlled decisions only; actual production file executor and image replay.
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/tools/media/vision_executor.dart';
import '../../../../../helpers/research_evaluation/evaluation_reasoner.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';

class _ControlledVisionReasoner extends AtomicEvaluationReasoner {
  _ControlledVisionReasoner(super.directory, {required this.inspectImage});
  final bool inspectImage;
  final captured = <Map<String, Object?>>[];
  @override
  Future<Map<String, Object?>> call(Map<String, Object?> request) async {
    captured.add(request);
    return {
      'content': captured.length == 1 && inspectImage
          ? ''
          : 'Controlled route qualification only.',
      'complete': captured.length > 1 || !inspectImage,
      'tool_calls': [
        if (captured.length == 1 && inspectImage)
          {
            'name': 'vision_analyze',
            'arguments_json': jsonEncode({
              'image_url': '/chat/test/image.png',
              'question': 'Load the supplied image.',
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

List<String> _imageUrls(Object? value) {
  if (value is List) return value.expand(_imageUrls).toList();
  if (value is Map) {
    if (value['type'] == 'image_url') {
      return [((value['image_url'] as Map)['url']) as String];
    }
    return value.values.expand(_imageUrls).toList();
  }
  return [];
}

void main() {
  Map<String, Object?> baseline() => {
    'version': 1,
    'id': 'vision-route-qualification',
    'question': 'Controlled fixture route.',
    'budgets': {'model_calls': 2, 'seconds': 30},
  };
  test('ordinary cohorts retain false vision profile and send model', () {
    final task = EvaluationTask.fromJson(baseline());
    expect(task.supportsVision, false);
    expect(task.model.supportsVision, false);
    expect(
      EvaluationTask.fromJson({
        ...baseline(),
        'model_profile': {'supports_vision': false},
      }).supportsVision,
      false,
    );
  });
  for (final profile in [
    null,
    true,
    {},
    {'supports_vision': 'true'},
    {'supports_vision': true, 'provider': 'paid'},
    {'other': false},
  ]) {
    test('strictly reject malformed model profile ${jsonEncode(profile)}', () {
      expect(
        () =>
            EvaluationTask.fromJson({...baseline(), 'model_profile': profile}),
        throwsFormatException,
      );
    });
  }
  test(
    'real seeded PNG reaches exact main reasoner request with no vision URL executor',
    () async {
      final pngPath = Platform.environment['UNBOUND_VISION_TASK_PNG'];
      final bytes = await File(
        pngPath ?? 'assets/icons/logo.png',
      ).readAsBytes();
      final digest = sha256.convert(bytes).toString();
      if (pngPath != null) {
        expect(
          digest,
          '689f5a0931198e7205b30db778ac27fabe1aeb9605c20a51a734da9b9e9141be',
        );
      }
      final directory = await Directory.systemTemp.createTemp(
        'vision-task-proof-',
      );
      final transport = _ControlledVisionReasoner(
        directory,
        inspectImage: true,
      );
      try {
        final task = EvaluationTask.fromJson({
          ...baseline(),
          'model_profile': {
            'supports_vision': true,
            'context_length': 258400,
            'max_output_tokens': 4096,
          },
          'oracles': {
            'required_model_images': [
              {
                'path': '/chat/test/image.png',
                'sha256': digest,
                'mime_type': 'image/png',
                'required_tool': 'vision_analyze',
              },
            ],
          },
          'seed_files': [
            {
              'path': '/chat/test/image.png',
              'mime_type': 'image/png',
              'content_base64': base64Encode(bytes),
            },
          ],
        });
        expect(task.model.supportsVision, true);
        final result = await runEvaluationTask(
          task: task,
          transport: transport,
          additionalExecutors: (dependencies) => [
            RuntimeVisionFileExecutor(
              contexts: dependencies.contexts,
              files: () => dependencies.files,
            ),
            RuntimeVisionFileExecutor(
              contexts: dependencies.contexts,
              files: () => dependencies.files,
              project: true,
            ),
            RuntimeVisionDataExecutor(dependencies.contexts),
          ],
        );
        expect(
          ((result['factual_quality'] as Map)['checks'] as List)
              .where((c) => (c as Map)['oracle'] == 'model_image')
              .single['passed'],
          true,
        );
        expect(transport.captured.length, 2);
        for (final request in transport.captured) {
          expect((request['payload'] as Map)['max_tokens'], 4096);
        }
        final first = transport.captured.first['payload'] as Map;
        expect(
          (first['tools'] as List).cast<Map>().map(
            (tool) => (tool['function'] as Map)['name'],
          ),
          contains('vision_analyze'),
        );
        final second = transport.captured.last['payload'] as Map;
        final toolMessages = (second['messages'] as List)
            .cast<Map>()
            .where((message) => message['role'] == 'tool')
            .toList();
        final images = _imageUrls(toolMessages);
        expect(images, hasLength(1));
        expect(images.single, startsWith('data:image/png;base64,'));
        expect(
          sha256
              .convert(base64Decode(images.single.split(',').last))
              .toString(),
          digest,
        );
        final ready =
            jsonDecode(
                  await File('${directory.path}/ready.json').readAsString(),
                )
                as Map;
        expect(
          (ready['payload'] as Map)['installed_kernel_names'],
          isNot(contains('v2_vision_analyze_url')),
        );
        final receiptDirectory =
            Platform.environment['UNBOUND_VISION_TASK_RECEIPT_DIRECTORY'];
        if (receiptDirectory != null) {
          await File(
            '$receiptDirectory/vision-task-route-qualification.json',
          ).writeAsString(
            '${const JsonEncoder.withIndent('  ').convert({'status': 'passed', 'png_sha256': digest, 'controlled_main_reasoner_requests': 2, 'actual_model_inference_calls': 0, 'separate_vision_api_calls': 0, 'executor': 'RuntimeVisionFileExecutor', 'model_profile': task.json['model_profile'], 'actual_production_image_in_main_tool_message': true, 'factual_graphic_interpretation_qualified': false})}\n',
          );
        }
      } finally {
        await directory.delete(recursive: true);
      }
    },
  );
  test('default generic cohort advertises no vision tool', () async {
    final directory = await Directory.systemTemp.createTemp(
      'ordinary-vision-false-',
    );
    final transport = _ControlledVisionReasoner(directory, inspectImage: false);
    try {
      await runEvaluationTask(
        task: EvaluationTask.fromJson(baseline()),
        transport: transport,
      );
      expect(
        (((transport.captured.single['payload'] as Map)['tools']) as List)
            .cast<Map>()
            .map((tool) => (tool['function'] as Map)['name']),
        isNot(contains('vision_analyze')),
      );
    } finally {
      await directory.delete(recursive: true);
    }
  });
}
