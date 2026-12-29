// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'package:unboundchat/core/database/database.dart' show AgentRun;
import 'package:unboundchat/features/agent/domain/agent_private_context.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/tools/web/web_search_executor.dart';
import 'package:unboundchat/services/agent/runtime/web/native_web_search.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import '../../../../../helpers/test_database.dart';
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

class _Search extends NativeWebSearch {
  int calls = 0;
  @override
  Future<Map<String, Object?>> search(
    String query, {
    int limit = 5,
    String backend = NativeWebSearch.defaultBackend,
    Future<void>? cancellationSignal,
    String? fallbackBackend,
  }) async {
    calls++;
    return {'status': 'ok', 'backend': backend, 'results': <Object?>[]};
  }
}

void main() {
  test(
    'approved pair grants bind fallback endpoint and search query',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = AgentRunRepository(db);
      final service = AgentPermissionService(repository);
      final run = await repository.createRun(
        query: 'release',
        title: 'Search policy',
        metadata: {
          agentPermissionsMetadataKey: AgentPermissionState.empty.toJson(),
          agentPrivateContextMetadataKey: AgentPrivateContextState.empty.merge({
            AgentPrivateContextSource.workspaceContent,
          }, sinceStepIndex: 0).toJson(),
        },
      );
      final capability = RuntimeWebSearchExecutor().definition;
      final args = <String, Object?>{
        'query': 'release',
        'backend': 'exa_mcp',
        'limit': 5,
        'url': 'https://mcp.exa.ai/mcp',
        'fallback_backend': 'parallel_mcp',
        'fallback_url': 'https://search.parallel.ai/mcp',
      };
      final initial = service.check(
        run: run,
        capability: capability,
        arguments: args,
      );
      expect(initial.decision, AgentPermissionDecision.needsConfirmation);
      await service.requestConfirmation(
        run: run,
        capability: capability,
        category: initial.category,
        scope: initial.scope,
      );
      await service.allowOnceForRun(
        runId: run.id,
        category: initial.category,
        scope: initial.scope,
      );
      final approved = await repository.getRun(run.id);
      expect(
        service
            .check(run: approved, capability: capability, arguments: args)
            .decision,
        AgentPermissionDecision.allow,
      );
      for (final changed in [
        {...args, 'query': 'another query'},
        {...args, 'fallback_url': 'https://other.example/mcp'},
        {
          ...args,
          'backend': 'parallel_mcp',
          'url': 'https://search.parallel.ai/mcp',
          'fallback_backend': 'exa_mcp',
          'fallback_url': 'https://mcp.exa.ai/mcp',
        },
      ]) {
        final result = service.check(
          run: approved,
          capability: capability,
          arguments: changed,
        );
        expect(result.decision, AgentPermissionDecision.needsConfirmation);
        expect(result.scope, isNot(initial.scope));
      }
    },
  );

  test(
    'executor binds both approved endpoints and rejects forged fallback URLs',
    () async {
      final search = _Search();
      final executor = RuntimeWebSearchExecutor(search: search);
      final base = <String, dynamic>{
        'query': 'paper',
        'backend': 'exa_mcp',
        'limit': 5,
        'url': NativeWebSearch.requestUri('paper', 'exa_mcp').toString(),
        'fallback_backend': 'parallel_mcp',
        'fallback_url': NativeWebSearch.requestUri(
          'paper',
          'parallel_mcp',
        ).toString(),
      };
      Future<AgentCapabilityResult> execute(Map<String, dynamic> args) =>
          executor.execute(
            AgentCapabilityCall(
              run: _Run(1),
              name: 'v2_web_search',
              arguments: args,
              executionScope: null,
            ),
          );
      for (final forged in [
        'http://127.0.0.1/private',
        'https://example.org/mcp',
        base['url'],
      ]) {
        expect(
          (await execute({...base, 'fallback_url': forged})).error,
          isNotNull,
        );
      }
      final missing = {...base}..remove('fallback_url');
      expect((await execute(missing)).error, isNotNull);
      expect(search.calls, 0);
      expect((await execute(base)).error, isNull);
      expect(search.calls, 1);
      expect(
        executor.definition.egress.map((field) => field.argument),
        containsAll(['url', 'fallback_url', 'query']),
      );
    },
  );

  test(
    'default selection remains Exa after explicit provider failure',
    () async {
      final state = _State();
      final kernel = _Kernel(
        (_, args) => {'backend': args['backend'], 'status': 'blocked'},
      );
      const adapter = WebSearchToolAdapter();
      await adapter.execute(
        _context(
          'web_search',
          {'query': 'paper', 'backend': 'exa_mcp'},
          kernel,
          state,
        ),
      );
      final ctx = _context('web_search', {'query': 'paper'}, kernel, state);
      expect(adapter.preview(ctx)!.single.arguments['backend'], 'exa_mcp');
      expect(
        adapter.preview(
          _context(
            'web_search',
            {'query': 'paper', 'backend': 'bing_rss'},
            kernel,
            state,
          ),
        ),
        isNull,
      );
      expect(kernel.calls, hasLength(1));
    },
  );

  test(
    'only explicitly chosen distinct anonymous provider pairs dispatch',
    () async {
      const adapter = WebSearchToolAdapter();
      final state = _State();
      final kernel = _Kernel(
        (_, args) => {'status': 'ok', 'backend': args['backend']},
      );
      for (final primary in ['exa_mcp', 'parallel_mcp']) {
        final fallback = primary == 'exa_mcp' ? 'parallel_mcp' : 'exa_mcp';
        final ctx = _context(
          'web_search',
          {'query': 'paper', 'backend': primary, 'fallback_backend': fallback},
          kernel,
          state,
        );
        final plan = adapter.preview(ctx)!.single;
        expect(plan.arguments['backend'], primary);
        expect(plan.arguments['fallback_backend'], fallback);
        expect(Uri.parse(plan.arguments['url'] as String).scheme, 'https');
        expect(
          Uri.parse(plan.arguments['fallback_url'] as String).scheme,
          'https',
        );
        expect(plan.arguments['url'], isNot(plan.arguments['fallback_url']));
        await adapter.execute(ctx);
      }
      expect(kernel.calls, hasLength(2));
    },
  );

  test('invalid fallback selection never reaches kernel', () async {
    const adapter = WebSearchToolAdapter();
    final state = _State();
    final kernel = _Kernel((_, args) => {'status': 'ok'});
    for (final args in [
      {'query': 'paper', 'fallback_backend': 'exa_mcp'},
      {
        'query': 'paper',
        'backend': 'duckduckgo_lite',
        'fallback_backend': 'parallel_mcp',
      },
      {'query': 'paper', 'backend': 'bing_rss', 'fallback_backend': 'exa_mcp'},
      {'query': 'paper', 'backend': 'exa_mcp', 'fallback_backend': 'exa_mcp'},
      {'query': 'paper', 'backend': 'exa_mcp', 'fallback_backend': 'bing_rss'},
      {
        'query': 'paper',
        'backend': 'parallel_mcp',
        'fallback_backend': 'duckduckgo_lite',
      },
      {'query': 'paper', 'backend': 'parallel_mcp', 'fallback_backend': 42},
      {
        'query': 'paper',
        'backend': 'parallel_mcp',
        'fallback_backend': 'https://private.invalid',
      },
    ]) {
      final ctx = _context('web_search', args, kernel, state);
      expect(adapter.preview(ctx), isNull, reason: '$args');
      await adapter.execute(ctx);
    }
    expect(kernel.calls, isEmpty);
  });
}
