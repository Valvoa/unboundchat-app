// SPDX-License-Identifier: MIT
import '../../../../../features/agent/domain/agent_capability.dart';
import '../../../../../features/agent/domain/agent_permission.dart';
import '../../web/native_web_search.dart';

/// Executes an admitted query against the chosen keyless endpoint.
class RuntimeWebSearchExecutor implements AgentCapabilityExecutor {
  RuntimeWebSearchExecutor({NativeWebSearch? search})
    : _search = search ?? NativeWebSearch();
  final NativeWebSearch _search;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'v2_web_search',
    description: 'Search a public keyless endpoint.',
    requiredPermissionCategory: AgentPermissionCategory.webSearch,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.moderate,
    egress: [
      AgentEgressField(argument: 'url', kind: AgentEgressKind.url),
      AgentEgressField(argument: 'fallback_url', kind: AgentEgressKind.url),
      AgentEgressField(argument: 'query', kind: AgentEgressKind.searchQuery),
    ],
    parameters: {
      'type': 'object',
      'required': ['query', 'url', 'backend', 'limit'],
      'properties': {
        'query': {'type': 'string'},
        'url': {'type': 'string'},
        'backend': {'type': 'string'},
        'fallback_backend': {'type': 'string'},
        'fallback_url': {'type': 'string'},
        'limit': {'type': 'integer'},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    call.requireRequestCurrent?.call();
    final query = call.arguments['query'];
    final backend = call.arguments['backend'];
    final limit = call.arguments['limit'];
    final fallback = call.arguments['fallback_backend'];
    if (query is! String ||
        query.trim().isEmpty ||
        query.length > 2000 ||
        backend is! String ||
        !{
          'duckduckgo_lite',
          'bing_rss',
          'exa_mcp',
          'parallel_mcp',
        }.contains(backend) ||
        (call.arguments.containsKey('fallback_backend') &&
            (fallback is! String ||
                !{'exa_mcp', 'parallel_mcp'}.contains(backend) ||
                !{'exa_mcp', 'parallel_mcp'}.contains(fallback) ||
                fallback == backend)) ||
        (fallback is String
            ? call.arguments['fallback_url'] !=
                  NativeWebSearch.requestUri(query, fallback).toString()
            : call.arguments.containsKey('fallback_url')) ||
        limit is! int ||
        limit < 1 ||
        limit > 10 ||
        call.arguments['url'] !=
            NativeWebSearch.requestUri(query, backend).toString()) {
      return AgentCapabilityResult.failure(
        'Invalid search arguments or endpoint.',
      );
    }
    final data = await _search.search(
      query,
      backend: backend,
      limit: limit,
      fallbackBackend: fallback as String?,
      cancellationSignal: call.cancellationSignal,
    );
    call.throwIfCancelled();
    call.requireRequestCurrent?.call();
    return data['error'] == null
        ? AgentCapabilityResult.ok(data)
        : AgentCapabilityResult(data: data, error: data['error'] as String);
  }
}
