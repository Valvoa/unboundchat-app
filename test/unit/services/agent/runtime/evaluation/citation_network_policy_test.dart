// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import '../../../../../helpers/research_evaluation/evaluation_permission_controls.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';

void main() {
  const metadata = 'https://example.com/metadata';
  const pdf = 'https://example.com/cited.pdf';
  Map<String, Object?> task({bool optIn = true}) => {
    'version': 1,
    'id': 'citation-policy',
    'question': 'Admission only.',
    'autonomy': 'ask_every_time',
    'source_boundary': 'finite_frozen_routes',
    'qualification': <String, Object?>{
      if (optIn) 'citation_network_policy': 'frozen_routes_only',
    },
    'source_routes': [
      {'url': metadata},
    ],
    'source_receipts': [
      {'url': pdf},
    ],
    'oracles': {
      'required_source_urls': [metadata],
      'required_citation_urls': [metadata, pdf],
    },
    'permission_controls': [
      {
        'kind': 'allow_once',
        'trigger': 'permission_pause',
        'category': 'url_fetch',
        'max_applications': 1,
        'match': {
          'capability': 'v2_web_extract_url',
          'resource_key': 'url',
          'resources': [metadata],
        },
        'declared_permission_extent': 'exact_egress_scope',
      },
    ],
  };
  test('default strict citation coverage remains unchanged', () {
    expect(
      () => validateEvaluationPermissionControls(task(optIn: false)),
      throwsFormatException,
    );
  });
  test(
    'explicit finite acquisition separates local bibliography from HTTP authority',
    () {
      expect(
        () => validateEvaluationPermissionControls(task()),
        returnsNormally,
      );
    },
  );
  for (final value in [null, true, 'unknown']) {
    test('reject unknown or mistyped citation policy $value', () {
      final candidate = task();
      (candidate['qualification'] as Map)['citation_network_policy'] = value;
      candidate['source_receipts'] = <Map>[];
      (candidate['oracles'] as Map)['required_citation_urls'] = [metadata];
      expect(
        () => validateEvaluationPermissionControls(candidate),
        throwsFormatException,
      );
    });
  }
  for (final invalid in [
    'boundary',
    'autonomy',
    'missing_required_route',
    'missing_route_grant',
    'extra_citation_grant',
  ]) {
    test('reject unsafe finite acquisition $invalid', () {
      final candidate = task();
      switch (invalid) {
        case 'boundary':
          candidate.remove('source_boundary');
        case 'autonomy':
          candidate['autonomy'] = 'semi_autonomous';
        case 'missing_required_route':
          (candidate['oracles'] as Map)['required_source_urls'] = [
            metadata,
            pdf,
          ];
        case 'missing_route_grant':
          (candidate['source_routes'] as List).add({
            'url': 'https://example.com/other',
          });
        case 'extra_citation_grant':
          ((((candidate['permission_controls'] as List).first as Map)['match']
                      as Map)['resources']
                  as List)
              .add(pdf);
      }
      expect(
        () => validateEvaluationPermissionControls(candidate),
        throwsFormatException,
      );
    });
  }
  for (final flag in ['workspace_namespace', 'original_readback_contract']) {
    final supported = flag == 'workspace_namespace'
        ? 'virtual_chat_v2'
        : 'observed_file_operations_v2';
    test('admit exact comparison flag $flag without changing defaults', () {
      final candidate = task(optIn: false);
      candidate.remove('permission_controls');
      candidate.remove('source_boundary');
      candidate['qualification'] = {flag: supported};
      expect(() => EvaluationTask.fromJson(candidate), returnsNormally);
    });
    for (final value in [null, true, 'unknown']) {
      test(
        'reject unknown comparison flag $flag $value before model admission',
        () {
          final candidate = task(optIn: false);
          candidate.remove('permission_controls');
          candidate.remove('source_boundary');
          candidate['qualification'] = {flag: value};
          expect(
            () => EvaluationTask.fromJson(candidate),
            throwsFormatException,
          );
        },
      );
    }
  }
}
