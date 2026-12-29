// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';

import '../../../../../helpers/research_evaluation/evaluation_permission_controls.dart';

void main() {
  const url = 'https://www.sqlite.org/index.html';
  Map<String, Object?> declaration({
    String capability = 'agent_browser_open',
    String resource = url,
    String category = 'url_fetch',
  }) => {
    'autonomy': 'ask_every_time',
    'source_boundary': finiteFrozenSourceBoundary,
    'source_routes': [
      {'url': url},
    ],
    'permission_controls': [
      {
        'kind': 'allow_once',
        'trigger': 'permission_pause',
        'category': category,
        'max_applications': 1,
        'match': {
          'capability': capability,
          'resource_key': 'url',
          'resources': [resource],
        },
      },
    ],
  };

  test('real browser open URL capability passes finite source admission', () {
    expect(
      () => validateEvaluationPermissionControls(declaration()),
      returnsNormally,
    );
  });
  test('real browser navigation URL capability passes finite admission', () {
    expect(
      () => validateEvaluationPermissionControls(
        declaration(capability: 'agent_browser_navigate'),
      ),
      returnsNormally,
    );
  });
  test('unknown browser name cannot be admitted by its prefix', () {
    expect(
      () => validateEvaluationPermissionControls(
        declaration(capability: 'agent_browser_unknown'),
      ),
      throwsFormatException,
    );
  });
  test('actual browser capability does not authorize an undeclared URL', () {
    expect(
      () => validateEvaluationPermissionControls(
        declaration(resource: 'https://example.com/unlisted'),
      ),
      throwsFormatException,
    );
  });
  test('browser current-run wildcard does not become code authorization', () {
    final task = declaration();
    final control = (task['permission_controls'] as List).single as Map;
    control['category'] = 'code_execution';
    control['match'] = {
      'capability': 'agent_browser_open',
      'current_run': true,
    };
    expect(
      () => validateEvaluationPermissionControls(task),
      throwsFormatException,
    );
  });
}
