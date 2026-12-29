// SPDX-License-Identifier: MIT
// Permission declarations authorize finite observer responses, not narrower
// permission semantics than the production kernel actually provides.
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_v2_capabilities.dart';

const finiteFrozenSourceBoundary = 'finite_frozen_routes';

void validateEvaluationSourceBoundary(Map<String, Object?> task) {
  if (!task.containsKey('source_boundary')) return;
  if (task['source_boundary'] != finiteFrozenSourceBoundary ||
      task['autonomy'] != 'ask_every_time' ||
      task['permission_controls'] is! List ||
      task['source_routes'] is! List) {
    throw const FormatException('evaluation_source_boundary');
  }
}

String finiteFrozenSourceContext =
    'Frozen source boundary: only the exact supplied source URLs are available. '
    'Requests for other source URLs are refused without network access. '
    'Treat uncaptured evidence as unavailable and do not claim it was inspected.';

void validateEvaluationPermissionControls(Map<String, Object?> task) {
  final qualification = task['qualification'];
  if (qualification is Map &&
      qualification.containsKey('unlisted_permission_policy') &&
      (qualification['unlisted_permission_policy'] !=
              'deny_unlisted_permission_v1' ||
          task['source_boundary'] != finiteFrozenSourceBoundary ||
          task['autonomy'] != 'ask_every_time' ||
          task['permission_controls'] is! List ||
          task['source_routes'] is! List)) {
    throw const FormatException('evaluation_unlisted_permission_policy');
  }
  final routeOnlyPolicy =
      qualification is Map &&
      qualification.containsKey('citation_network_policy');
  if (routeOnlyPolicy &&
      (qualification['citation_network_policy'] != 'frozen_routes_only' ||
          task['source_boundary'] != finiteFrozenSourceBoundary ||
          task['autonomy'] != 'ask_every_time' ||
          task['permission_controls'] is! List ||
          task['source_routes'] is! List)) {
    throw const FormatException('evaluation_citation_network_policy');
  }
  if (!task.containsKey('permission_controls')) return;
  final controls = task['permission_controls'];
  if (controls is! List || controls.length > 128) {
    throw const FormatException('evaluation_permission_controls_shape');
  }
  final routes = (task['source_routes'] as List? ?? const [])
      .whereType<Map>()
      .map((r) => r['url'])
      .whereType<String>()
      .toSet();
  final known = <String>{...routes};
  final oracles = task['oracles'] as Map? ?? const {};
  if (routeOnlyPolicy) {
    final required = oracles['required_source_urls'] ?? const <Object?>[];
    if (required is! List ||
        required.any((url) => url is! String) ||
        !routes.containsAll(required)) {
      throw const FormatException(
        'evaluation_required_http_source_unconfigured',
      );
    }
    known.addAll(required.cast<String>());
  } else {
    for (final key in ['source_receipts', 'source_capture_receipts']) {
      known.addAll(
        (task[key] as List? ?? const [])
            .whereType<Map>()
            .map((r) => r['url'])
            .whereType<String>(),
      );
    }
    known.addAll(
      (task['seed_files'] as List? ?? const [])
          .whereType<Map>()
          .map((r) => r['source_url'])
          .whereType<String>(),
    );
    known.addAll(
      (oracles['required_citation_urls'] as List? ?? const [])
          .whereType<String>(),
    );
  }
  final covered = <String>{};
  final declarations = <Map>[
    ...controls.whereType<Map>(),
    ...(task['fault_schedule'] as List? ?? const []).whereType<Map>().where(
      (f) => f['boundary'] == 'control' && f['kind'] != 'stop',
    ),
  ];
  if (controls.any((r) => r is! Map)) {
    throw const FormatException('evaluation_permission_control');
  }
  for (final control in declarations) {
    final category = control['category'];
    final match = control['match'];
    final count = control['max_applications'] ?? 1;
    if (!{'allow_once', 'deny'}.contains(control['kind']) ||
        control['trigger'] != 'permission_pause' ||
        category is! String ||
        agentPermissionCategoryFromJson(category) == null ||
        match is! Map ||
        match.keys.any(
          (k) => !{
            'capability',
            'arguments',
            'resource_key',
            'resources',
            'current_run',
          }.contains(k),
        ) ||
        match['capability'] is! String ||
        !(RegExp(
              r'^v2_[a-z][a-z0-9_]*$',
            ).hasMatch(match['capability'] as String) ||
            browserV2ToolNames.contains(match['capability'])) ||
        count is! int ||
        count < 1 ||
        count > 24) {
      throw const FormatException('evaluation_permission_control');
    }
    final arguments = match['arguments'];
    final resources = match['resources'];
    if (arguments != null && (arguments is! Map || arguments.isEmpty) ||
        resources != null &&
            (resources is! List ||
                resources.isEmpty ||
                resources.length > 128 ||
                resources.any((r) => r is! String || r.isEmpty) ||
                resources.toSet().length != resources.length ||
                match['resource_key'] is! String) ||
        match.containsKey('resource_key') && resources == null ||
        match.containsKey('current_run') && match['current_run'] != true ||
        arguments == null &&
            resources == null &&
            match['current_run'] != true) {
      throw const FormatException('evaluation_permission_selector');
    }
    if (match['current_run'] == true &&
        (category != 'code_execution' ||
            match['capability'] != 'v2_execute_code')) {
      throw const FormatException('evaluation_permission_run_selector');
    }
    if (category == 'code_execution' &&
        match['current_run'] != true &&
        (arguments is! Map ||
            arguments['code'] is! String ||
            (arguments['code'] as String).isEmpty)) {
      throw const FormatException('evaluation_permission_code_selector');
    }
    if (category == 'url_fetch' || category == 'web_search') {
      final urls = <String>[
        if (arguments is Map && arguments['url'] is String)
          arguments['url'] as String,
        if (resources is List && match['resource_key'] == 'url')
          ...resources.cast<String>(),
      ];
      if (urls.isEmpty ||
          urls.any((url) {
            final parsed = Uri.tryParse(url);
            return parsed == null ||
                !{'http', 'https'}.contains(parsed.scheme) ||
                parsed.host.isEmpty ||
                parsed.userInfo.isNotEmpty ||
                control['kind'] == 'allow_once' && !routes.contains(url);
          })) {
        throw const FormatException('evaluation_permission_source_selector');
      }
      covered.addAll(urls);
    }
    if (category == 'workspace_artifact_write') {
      final paths = <String>[
        if (arguments is Map && arguments['path'] is String)
          arguments['path'] as String,
        if (resources is List && match['resource_key'] == 'path')
          ...resources.cast<String>(),
      ];
      if (paths.isEmpty ||
          paths.any((p) => WorkspacePath.tryParse(p) == null)) {
        throw const FormatException('evaluation_permission_artifact_selector');
      }
    }
  }
  if (task['autonomy'] == 'ask_every_time' && !covered.containsAll(known)) {
    throw const FormatException('evaluation_permission_known_source_unhandled');
  }
}
