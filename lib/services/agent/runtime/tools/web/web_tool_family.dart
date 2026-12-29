// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../../../features/models/data/repositories/model_repository.dart';
import '../../web/native_web_search.dart';
import '../../web/web_extractor.dart';

import '../../../../../features/agent/domain/runtime/session_message.dart';
import '../../contracts/capability_gateway.dart';
import '../../contracts/tool_surface.dart';

/// Exposes page extraction and keyless search when server search is absent.
class WebRuntimeToolFamily implements RuntimeToolFamily {
  const WebRuntimeToolFamily();

  @override
  String get familyId => 'web';

  @override
  Map<String, ToolAdapter> get adapters => const {
    'web_extract': WebExtractToolAdapter(),
    'web_search': WebSearchToolAdapter(),
  };

  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async => [
    if (!(request.modelProfile.supportsServerWebSearch &&
            {
              ApiProviderType.openRouter,
              ApiProviderType.chatGpt,
            }.contains(request.model.provider)) &&
        request.platform.name != 'fuchsia')
      RuntimeToolSpec(
        name: 'web_search',
        functionSchema: schemas.functionSchema('web_search'),
        binding: const KernelAdapterBinding('web_search'),
        parallelClass: ToolParallelClass.barrier,
        effectClass: ToolEffectClass.readOnly,
        kernelNames: const {'v2_web_search'},
        familyId: familyId,
        untrustedOutput: true,
      ),
    RuntimeToolSpec(
      name: 'web_extract',
      functionSchema: schemas.functionSchema('web_extract'),
      binding: const KernelAdapterBinding('web_extract'),
      parallelClass: ToolParallelClass.parallelSafe,
      effectClass: ToolEffectClass.readOnly,
      kernelNames: const {'v2_web_extract_url'},
      familyId: familyId,
      untrustedOutput: true,
    ),
  ];
}

/// Calls the kernel once per URL so each URL receives its own approval check.
class WebExtractToolAdapter implements ToolAdapter {
  const WebExtractToolAdapter();

  @override
  String get adapterId => 'web_extract';

  List<String?>? _urls(ToolInvocationContext ctx) {
    if (ctx.arguments.containsKey('url') && ctx.arguments.containsKey('urls')) {
      return null;
    }
    final raw =
        ctx.arguments['urls'] ??
        (ctx.arguments['url'] is String ? [ctx.arguments['url']] : null);
    if (raw is! List || raw.isEmpty || raw.length > 5) return null;
    final urls = <String?>[];
    for (final entry in raw) {
      final url = entry is String
          ? entry
          : entry is Map
          ? entry['url'] ?? entry['href']
          : null;
      urls.add(url is String && url.trim().isNotEmpty ? url.trim() : null);
    }
    return urls;
  }

  Map<String, Object?> _arguments(String url, ToolInvocationContext ctx) => {
    'url': url,
    if (ctx.arguments['char_limit'] is int)
      'char_limit': ctx.arguments['char_limit'],
  };

  @override
  List<PlannedKernelInvocation>? preview(ToolInvocationContext ctx) {
    final urls = _urls(ctx);
    if (urls == null) return null;
    return [
      for (final url in urls.whereType<String>())
        PlannedKernelInvocation('v2_web_extract_url', _arguments(url, ctx)),
    ];
  }

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    final urls = _urls(ctx);
    if (urls == null) {
      return ToolExecutionOutcome.error(
        'Use exactly one of urls: ["https://..."] (one to five) or url for one page; use char_limit for its text budget.',
        code: 'invalid_arguments',
      );
    }
    final results = <Map<String, Object?>>[];
    for (final url in urls) {
      if (url == null) {
        results.add({
          'url': '',
          'error': 'Expected a URL string.',
          'error_type': 'invalid_arguments',
        });
        continue;
      }
      final result = await ctx.kernel.call(
        'v2_web_extract_url',
        _arguments(url, ctx),
      );
      results.add(_page(result));
    }
    return _outcome(results);
  }

  Map<String, Object?> _page(KernelInvocationResult result) => {
    ...result.result.data,
    for (final key in ['url', 'final_url', 'requested_url', 'redirect_url'])
      if (result.result.data[key] is String)
        key: WebExtractor.resultUrl(result.result.data[key] as String),
    if (result.result.error != null) 'error': result.result.error,
    // Fault metadata supplements a missing public code without renaming it.
    if (result.result.data['error_type'] == null &&
        result.result.faultCode != null)
      'error_type': result.result.faultCode,
  };

  ToolExecutionOutcome _outcome(
    List<Map<String, Object?>> pages, {
    int missingEarlierResults = 0,
  }) {
    final failure = pages.where((page) => page['error'] != null).firstOrNull;
    return ToolExecutionOutcome(
      content: jsonEncode({
        'results': pages,
        // Pure adapter validation and bounded restart omissions may never call
        // the kernel. Preserve their cause at the public result boundary too.
        if (failure != null) ...{
          'error': failure['error'],
          'error_type': failure['error_type'] ?? 'web_extract_failed',
        },
        if (missingEarlierResults > 0) ...{
          'partial_after_restart': true,
          'earlier_results_not_retained': missingEarlierResults,
        },
      }),
      outcome: pages.every((page) => page['error'] == null)
          ? SessionToolOutcome.ok
          : SessionToolOutcome.error,
      effect: SessionEffect.none,
    );
  }

  Map<String, Object?>? _retainedData(Map<String, Object?> entry) {
    final data = entry['data'];
    if (entry['kernelName'] != 'v2_web_extract_url' ||
        data is! Map ||
        !data.keys.every((key) => key is String) ||
        (entry['error'] != null && entry['error'] is! String)) {
      return null;
    }
    return data.cast<String, Object?>();
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) async {
    final urls = _urls(ctx);
    if (urls == null) {
      return ToolExecutionOutcome.error(
        'Invalid URLs.',
        code: 'invalid_arguments',
      );
    }
    final validUrls = urls.whereType<String>().toList();
    if (pausedInvocationIndex < 0 ||
        pausedInvocationIndex >= validUrls.length) {
      return ToolExecutionOutcome.error(
        'Invalid saved extraction index.',
        code: 'invalid_arguments',
      );
    }
    final earlierUrls = validUrls.take(pausedInvocationIndex).toList();
    final pages = <Map<String, Object?>>[];
    final completeHistory =
        earlierInvocationResults.length == earlierUrls.length &&
        List.generate(earlierUrls.length, (index) {
          final entry = earlierInvocationResults[index];
          final data = _retainedData(entry);
          return data != null &&
              (data['url'] is String &&
                      WebExtractor.resultUrl(data['url'] as String) ==
                          WebExtractor.resultUrl(earlierUrls[index]) ||
                  (data['url'] == null && entry['error'] is String));
        }).every((matches) => matches);
    var missing = 0;
    for (var index = 0; index < earlierUrls.length; index++) {
      final url = earlierUrls[index];
      Map<String, Object?>? entry;
      if (completeHistory) {
        entry = earlierInvocationResults[index];
      } else if (earlierUrls
              .where(
                (value) =>
                    WebExtractor.resultUrl(value) ==
                    WebExtractor.resultUrl(url),
              )
              .length ==
          1) {
        final matches = earlierInvocationResults.where((candidate) {
          final retainedUrl = _retainedData(candidate)?['url'];
          return retainedUrl is String &&
              WebExtractor.resultUrl(retainedUrl) ==
                  WebExtractor.resultUrl(url);
        }).toList();
        if (matches.length == 1) entry = matches.single;
      }
      if (entry == null) {
        missing++;
        pages.add({
          'url': WebExtractor.resultUrl(url),
          'status': 'unknown_after_restart',
          'error_type': 'earlier_result_not_retained',
          'error':
              'Earlier extraction result was not retained in bounded '
              'restart history. No refetch was performed.',
        });
      } else {
        pages.add({
          ..._retainedData(entry)!,
          for (final key in ['final_url', 'requested_url', 'redirect_url'])
            if (_retainedData(entry)![key] is String)
              key: WebExtractor.resultUrl(_retainedData(entry)![key] as String),
          'url': WebExtractor.resultUrl(url),
          if (entry['error'] != null) 'error': entry['error'],
        });
      }
    }
    // The resumed invocation has an exact trusted index. Preserve its actual
    // failure/data even when the native error carries no URL identity.
    pages.add(_page(pausedResult));
    for (final url in validUrls.skip(pausedInvocationIndex + 1)) {
      pages.add(
        _page(
          await ctx.kernel.call('v2_web_extract_url', _arguments(url, ctx)),
        ),
      );
    }
    var index = 0;
    return _outcome([
      for (final url in urls)
        if (url == null)
          {
            'url': '',
            'error': 'Expected a URL string.',
            'error_type': 'invalid_arguments',
          }
        else
          pages[index++],
    ], missingEarlierResults: missing);
  }
}

/// Admits explicit providers and binds both endpoints of an optional fallback.
class WebSearchToolAdapter implements ToolAdapter {
  const WebSearchToolAdapter();
  static const _failedKey = 'web_search_default_failed';
  @override
  String get adapterId => 'web_search';
  PlannedKernelInvocation? _call(ToolInvocationContext ctx) {
    final query = ctx.arguments['query'];
    final backend = ctx.arguments['backend'] ?? NativeWebSearch.defaultBackend;
    final fallback = ctx.arguments['fallback_backend'];
    final limit = ctx.arguments['limit'] ?? 5;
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
        (ctx.arguments.containsKey('fallback_backend') &&
            (fallback is! String ||
                !{'exa_mcp', 'parallel_mcp'}.contains(backend) ||
                !{'exa_mcp', 'parallel_mcp'}.contains(fallback) ||
                fallback == backend)) ||
        limit is! int ||
        limit < 1 ||
        limit > 10 ||
        (backend == 'bing_rss' &&
            ctx.state.read(_failedKey) != ctx.turn.run.id)) {
      return null;
    }
    return PlannedKernelInvocation('v2_web_search', {
      'query': query,
      'backend': backend,
      'limit': limit,
      'url': NativeWebSearch.requestUri(query, backend).toString(),
      if (fallback is String) ...{
        'fallback_backend': fallback,
        'fallback_url': NativeWebSearch.requestUri(query, fallback).toString(),
      },
    });
  }

  @override
  List<PlannedKernelInvocation>? preview(ToolInvocationContext ctx) {
    final call = _call(ctx);
    return call == null ? null : [call];
  }

  Future<ToolExecutionOutcome> _finish(
    ToolInvocationContext ctx,
    KernelInvocationResult result,
  ) async {
    final data = result.result.data;
    if (data['backend'] == 'duckduckgo_lite' &&
        {
          'blocked',
          'http_error',
          'timed_out',
          'fetch_error',
          'unrecognized_response',
          'oversized',
          'unsupported_response',
        }.contains(data['status'])) {
      await ctx.state.write(_failedKey, ctx.turn.run.id);
    }
    return ToolExecutionOutcome.fromKernel(result);
  }

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    final call = _call(ctx);
    if (call == null) {
      return ToolExecutionOutcome.error(
        'Invalid query, limit or backend. An optional fallback must select the other anonymous Exa or Parallel backend explicitly. Bing RSS requires an observed DuckDuckGo failure in this run and an explicit backend request.',
      );
    }
    return _finish(ctx, await ctx.kernel.call(call.kernelName, call.arguments));
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) => _finish(ctx, pausedResult);
}
