// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';
import '../../../../../helpers/research_evaluation/evaluation_model_images.dart';

void main() {
  final bytes = [137, 80, 78, 71];
  final digest = sha256.convert(bytes).toString();
  Map<String, Object?> manifest({Object? oracle, bool vision = true}) => {
    'version': 1,
    'id': 'image-proof-admission',
    'question': 'Controlled image proof.',
    'model_profile': {'supports_vision': vision},
    'seed_files': [
      {
        'path': '/chat/image.png',
        'mime_type': 'image/png',
        'content_base64': base64Encode(bytes),
      },
    ],
    'oracles': {
      'required_model_images':
          oracle ??
          [
            {
              'path': '/chat/image.png',
              'sha256': digest,
              'mime_type': 'image/png',
              'required_tool': 'vision_analyze',
            },
          ],
    },
  };
  test('admit exact seeded image with declared vision profile', () {
    expect(EvaluationTask.fromJson(manifest()).supportsVision, true);
  });
  test('reject image obligations on ordinary profile', () {
    expect(
      () => EvaluationTask.fromJson(manifest(vision: false)),
      throwsFormatException,
    );
  });
  test('reject GIF even when declared seed MIME and digest match', () {
    final task = manifest();
    ((task['seed_files'] as List).single as Map)['mime_type'] = 'image/gif';
    (((task['oracles'] as Map)['required_model_images'] as List).single
            as Map)['mime_type'] =
        'image/gif';
    expect(() => EvaluationTask.fromJson(task), throwsFormatException);
  });
  for (final patch in [
    {'path': 'https://example.com/image.png'},
    {'path': '/chat//image.png'},
    {'path': '/chat/absent.png'},
    {'sha256': '0' * 64},
    {'mime_type': 'image/jpeg'},
    {'mime_type': 'image/gif'},
    {'required_tool': 'read_file'},
    {'host_path': '/tmp/image.png'},
  ]) {
    test('reject contradictory image declaration $patch', () {
      expect(
        () => EvaluationTask.fromJson(
          manifest(
            oracle: [
              {
                'path': '/chat/image.png',
                'sha256': digest,
                'mime_type': 'image/png',
                'required_tool': 'vision_analyze',
                ...patch,
              },
            ],
          ),
        ),
        throwsFormatException,
      );
    });
  }
  for (final malformed in [true, {}, List.filled(9, {})]) {
    test('reject unbounded or malformed image declaration $malformed', () {
      expect(
        () => EvaluationTask.fromJson(manifest(oracle: malformed)),
        throwsFormatException,
      );
    });
  }
  test(
    'structured request proof rejects text, stdout, other roles, IDs and hashes',
    () {
      final uri = 'data:image/png;base64,${base64Encode(bytes)}';
      Map<String, Object?> request(
        Object content, {
        String role = 'tool',
        String id = 'vision-1',
      }) => {
        'payload': {
          'messages': [
            {'role': role, 'tool_call_id': id, 'content': content},
          ],
        },
        'stdout': uri,
      };
      final part = {
        'type': 'image_url',
        'image_url': {'url': uri},
      };
      bool proves(Map<String, Object?> req, {String? hash}) =>
          modelRequestHasImage(
            requests: [req],
            callId: 'vision-1',
            mime: 'image/png',
            digest: hash ?? digest,
          );
      expect(proves(request([part])), true);
      expect(proves(request(uri)), false);
      expect(
        proves(
          request([
            {'type': 'text', 'text': uri},
          ]),
        ),
        false,
      );
      expect(proves(request([part], role: 'assistant')), false);
      expect(proves(request([part], id: 'other-call')), false);
      expect(proves(request([part]), hash: '0' * 64), false);
      expect(
        proves(
          request([
            {
              'type': 'image_url',
              'image_url': {'url': 'data:image/png;base64,%%%'},
            },
          ]),
        ),
        false,
      );
    },
  );
}
