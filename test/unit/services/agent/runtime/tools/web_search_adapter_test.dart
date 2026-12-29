// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'package:flutter/foundation.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/core/database/database.dart' show AgentRun;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/web/web_tool_family.dart';

class _Run extends Fake implements AgentRun {
  _Run(this.id);
  @override
  final int id;
}

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  _Turn([int id = 1]) : run = _Run(id);
  @override
  final AgentRun run;
}

class _State implements ToolAdapterState {
  final values = <String, Object?>{};
  @override
  Object? read(String key) => values[key];
  @override
  Future<void> write(String key, Object? value) async => values[key] = value;
}

class _Kernel implements KernelInvoker {
  final calls = <(String, Map<String, Object?>)>[];
  final Map<String, Object?> Function(String, Map<String, Object?>) reply;
  _Kernel(this.reply);

  @override
  Future<KernelInvocationResult> call(
    String kernelName,
    Map<String, Object?> arguments,
  ) async {
    calls.add((kernelName, arguments));
    return KernelInvocationResult(
      kernelName: kernelName,
      result: AgentCapabilityResult.ok(reply(kernelName, arguments)),
      purity: AgentCapabilityPurity.pureRead,
      dispatched: true,
    );
  }

  @override
  AgentPermissionDecision preview(
    String kernelName,
    Map<String, Object?> arguments,
  ) => AgentPermissionDecision.allow;
}

ToolInvocationContext _context(
  String name,
  Map<String, Object?> args,
  _Kernel kernel,
  _State state,
) => ToolInvocationContext(
  toolCallId: 'call-1',
  toolName: name,
  arguments: args,
  rawArguments: '{}',
  turn: _Turn(),
  kernel: kernel,
  state: state,
);

class _Request extends Fake implements ToolSurfaceRequest {
  _Request(this.server, this.platform);
  final bool server;
  @override
  final TargetPlatform platform;
  @override
  UnifiedModel get model => const UnifiedModel(
    id: 'test',
    name: 'Test',
    provider: ApiProviderType.openRouter,
  );
  @override
  ModelCapabilityProfile get modelProfile => ModelCapabilityProfile(
    supportsTools: true,
    supportsServerWebSearch: server,
    supportsVision: false,
    replayKind: ProviderReplayKind.none,
    contextLength: 8000,
    cacheRoute: PromptCacheRoute.none,
  );
}

void main() {
  test('omitted backend selects Exa without an implicit fallback', () async {
    const adapter = WebSearchToolAdapter();
    final kernel = _Kernel(
      (_, args) => {'backend': args['backend'], 'status': 'http_error'},
    );
    final ctx = _context('web_search', {'query': 'paper'}, kernel, _State());
    final planned = adapter.preview(ctx)!.single;
    expect(planned.arguments['backend'], 'exa_mcp');
    expect(planned.arguments['url'], 'https://mcp.exa.ai/mcp');
    expect(planned.arguments.containsKey('fallback_backend'), false);
    await adapter.execute(ctx);
    expect(kernel.calls, hasLength(1));
  });
  test(
    'native search is advertised only without server search on supported platforms',
    () async {
      const family = WebRuntimeToolFamily();
      const catalog = HermesToolSchemaCatalog();
      expect(
        (await family.tools(
          _Request(false, TargetPlatform.linux),
          catalog,
        )).map((t) => t.name),
        contains('web_search'),
      );
      expect(
        (await family.tools(
          _Request(true, TargetPlatform.linux),
          catalog,
        )).map((t) => t.name),
        isNot(contains('web_search')),
      );
      expect(
        (await family.tools(
          _Request(false, TargetPlatform.fuchsia),
          catalog,
        )).map((t) => t.name),
        isNot(contains('web_search')),
      );
      final without = catalog.functionSchema('execute_code');
      final native = catalog.functionSchema(
        'execute_code',
        dynamicContext: {'nativeWebSearchAvailable': true},
      );
      expect(
        (without['function'] as Map)['description'],
        isNot(contains('tools.web_search(')),
      );
      expect(
        (native['function'] as Map)['description'],
        contains('tools.web_search('),
      );
    },
  );
  test(
    'Bing is rejected before failure, explicitly enabled after failure in same run only',
    () async {
      final state = _State();
      final kernel = _Kernel(
        (_, args) => {
          'backend': args['backend'],
          'status': 'blocked',
          'error': 'Challenge',
        },
      );
      const adapter = WebSearchToolAdapter();
      final fallback = _context(
        'web_search',
        {'query': 'paper', 'backend': 'bing_rss'},
        kernel,
        state,
      );
      expect(adapter.preview(fallback), isNull);
      await adapter.execute(fallback);
      expect(kernel.calls, isEmpty);
      final initial = _context(
        'web_search',
        {'query': 'paper', 'backend': 'duckduckgo_lite'},
        kernel,
        state,
      );
      final planned = adapter.preview(initial)!.single;
      expect(
        planned.arguments['url'],
        'https://lite.duckduckgo.com/lite/?q=paper',
      );
      await adapter.execute(initial);
      expect(
        adapter.preview(fallback)!.single.arguments['url'],
        'https://www.bing.com/search?format=rss&q=paper',
      );
      await adapter.execute(fallback);
      expect(kernel.calls, hasLength(2));
      final later = ToolInvocationContext(
        toolCallId: 'later',
        toolName: 'web_search',
        arguments: fallback.arguments,
        rawArguments: '{}',
        turn: _Turn(2),
        kernel: kernel,
        state: state,
      );
      expect(adapter.preview(later), isNull);
    },
  );
  test(
    'invalid optional input and excessive query length never reach kernel',
    () async {
      final state = _State();
      final kernel = _Kernel((_, args) => {'status': 'ok'});
      const adapter = WebSearchToolAdapter();
      for (final args in [
        {'query': 'x', 'limit': '5'},
        {'query': 'x', 'limit': 100},
        {'query': 'x', 'backend': 'unknown'},
        {'query': 'a' * 2001},
      ]) {
        final ctx = _context('web_search', args, kernel, state);
        expect(adapter.preview(ctx), isNull);
        await adapter.execute(ctx);
      }
      expect(kernel.calls, isEmpty);
    },
  );
}
