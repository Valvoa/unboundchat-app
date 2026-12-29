// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:convert';
import 'package:unboundchat/services/agent/trace/agent_fault_classifier.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_guardrails.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/browser/browser_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/web/web_tool_family.dart';

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  _Turn([this.runId = 1]);
  final int runId;
  @override
  AgentRun get run => AgentRun(
    id: runId,
    title: 'test',
    query: 'test',
    runType: 'agent_v2',
    status: AgentRunStatus.running,
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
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
  AgentCapabilityResult Function()? guardedReply;

  @override
  Future<KernelInvocationResult> call(
    String kernelName,
    Map<String, Object?> arguments,
  ) async {
    calls.add((kernelName, arguments));
    return KernelInvocationResult(
      kernelName: kernelName,
      result:
          guardedReply?.call() ??
          AgentCapabilityResult.ok(reply(kernelName, arguments)),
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
  _State state, {
  int runId = 1,
}) => ToolInvocationContext(
  toolCallId: 'call-1',
  toolName: name,
  arguments: args,
  rawArguments: '{}',
  turn: _Turn(runId),
  kernel: kernel,
  state: state,
);

void main() {
  for (final publicCode in [
    'parser_failed',
    'response_format_invalid',
    'http_not_found',
    'unsupported_content_type',
    'page_too_large',
    'network_failed',
  ]) {
    test('web adapter preserves public $publicCode live and resumed', () async {
      final kernel = _Kernel((_, _) => {})
        ..guardedReply = () => AgentCapabilityResult(
          data: {'url': 'https://example.org/page', 'error_type': publicCode},
          error: 'Page read failed.',
          faultCode: AgentFaultClassifier.tokenCode(publicCode),
        );
      final ctx = _context(
        'web_extract',
        {'url': 'https://example.org/page'},
        kernel,
        _State(),
      );
      const adapter = WebExtractToolAdapter();
      final live = await adapter.execute(ctx);
      final resumed = await adapter.completeAfterRestart(
        ctx,
        pausedInvocationIndex: 0,
        pausedResult: KernelInvocationResult(
          kernelName: 'v2_web_extract_url',
          result: kernel.guardedReply!(),
          purity: AgentCapabilityPurity.pureRead,
          dispatched: true,
        ),
        earlierInvocationResults: const [],
      );
      for (final result in [live, resumed]) {
        final data = jsonDecode(result.content) as Map;
        expect(data['error_type'], publicCode);
        expect((data['results'] as List).single['error_type'], publicCode);
        expect(result.outcome.name, 'error');
      }
    });
  }

  test(
    'web adapter retains a kernel fault when no public token exists',
    () async {
      final kernel = _Kernel((_, _) => {})
        ..guardedReply = () => const AgentCapabilityResult(
          data: {'url': 'https://example.org/page'},
          error: 'Page read failed.',
          faultCode: 'network_unreachable',
        );
      final result = await const WebExtractToolAdapter().execute(
        _context(
          'web_extract',
          {'url': 'https://example.org/page'},
          kernel,
          _State(),
        ),
      );
      final data = jsonDecode(result.content) as Map;
      expect(data['error_type'], 'network_unreachable');
      expect(
        (data['results'] as List).single['error_type'],
        'network_unreachable',
      );
    },
  );

  test(
    'web adapter validation keeps its fault before any kernel dispatch',
    () async {
      final kernel = _Kernel((_, _) => {});
      for (final (args, hint) in <(Map<String, Object?>, String)>[
        ({}, 'exactly one of urls'),
        (
          {
            'urls': [42],
          },
          'Expected a URL string.',
        ),
        // The wire schema has no oneOf (Anthropic rejects it), so the
        // adapter alone refuses both sources.
        (
          {
            'url': 'https://example.test/a',
            'urls': ['https://example.test/b'],
          },
          'exactly one of urls',
        ),
      ]) {
        final context = _context('web_extract', args, kernel, _State());
        expect(const WebExtractToolAdapter().preview(context) ?? [], isEmpty);
        final result = await const WebExtractToolAdapter().execute(context);
        expect(
          AgentFaultClassifier.result(
            Map<String, Object?>.from(jsonDecode(result.content) as Map),
          )?.code,
          'arguments_invalid',
        );
        expect(result.content, contains(hint));
        expect(result.content, isNot(contains('example.test')));
        expect(kernel.calls, isEmpty);
      }
      for (final args in <Map<String, Object?>>[
        {'url': 'https://example.test/a'},
        {
          'urls': ['https://example.test/a'],
        },
      ]) {
        final result = await const WebExtractToolAdapter().execute(
          _context('web_extract', args, kernel, _State()),
        );
        expect(result.outcome, SessionToolOutcome.ok);
      }
      expect(kernel.calls.map((call) => call.$2['url']), [
        'https://example.test/a',
        'https://example.test/a',
      ]);
    },
  );

  test('web extract url alias routes to the same exact kernel names', () {
    final kernel = _Kernel((_, _) => {});
    final state = _State();
    const adapter = WebExtractToolAdapter();
    for (final args in [
      {'url': 'https://example.test/a', 'char_limit': 2000},
      {
        'urls': ['https://example.test/a'],
        'char_limit': 2000,
      },
    ]) {
      final plan = adapter.preview(
        _context('web_extract', args, kernel, state),
      )!;
      expect(plan.single.kernelName, 'v2_web_extract_url');
      expect(plan.single.arguments, {
        'url': 'https://example.test/a',
        'char_limit': 2000,
      });
    }
  });

  test(
    'round7 private target map reaches the guard through the adapter',
    () async {
      var index = 0;
      final kernel = _Kernel((_, _) => {})
        ..guardedReply = () => BrowserGuardedCapabilityResult(
          data: {
            'session_id': 's1',
            'text': 'Panel',
            'state_digest': '${index % 2}' * 64,
            'pre_state_digest': '${(index + 1) % 2}' * 64,
            'action_target_digest': 'a' * 32,
            'progressed': true,
          },
          targetIdentities: {'e${++index}': 'a' * 32},
          interactiveNodeCount: 1,
        );
      final state = _State()..values.addAll({'sessionId': 's1', 'runId': 1});
      final adapter = BrowserToolAdapter(
        'browser',
        () => throw UnimplementedError(),
      );
      final guard = ToolCallGuardrailController(hardStopEnabled: true);
      for (var i = 0; i < 7; i++) {
        final result = await adapter.execute(
          _context('browser_click', {'ref': 'e$i'}, kernel, state),
        );
        final extra = Map<String, Object?>.from(
          result.display['browserGuard'] as Map,
        );
        expect(extra['target_identities'], {'e${i + 1}': 'a' * 32});
        expect(extra['interactive_node_count'], 1);
        expect(result.content, isNot(contains('target_identities')));
        expect(result.content, isNot(contains('interactive_node_count')));
        guard.afterCall(
          'browser_click',
          {'ref': 'e$i'},
          ToolExecutionOutcomeView(
            result.content,
            result.outcome,
            browserGuard: extra,
          ),
        );
      }
      expect(guard.beforeCall('browser_click', {'ref': 'e7'}).blocked, true);
      expect(state.values.keys, isNot(contains('browserGuard')));
    },
  );

  test('browser wait and paging keep exact requested arguments', () async {
    final kernel = _Kernel((_, _) => {'session_id': 's1'});
    final state = _State()..values.addAll({'sessionId': 's1', 'runId': 1});
    final adapter = BrowserToolAdapter(
      'browser',
      () => throw UnimplementedError(),
    );
    await adapter.execute(
      _context(
        'browser_wait',
        {'text': 'Ready', 'ref_gone': 'e9', 'timeout_ms': 777},
        kernel,
        state,
      ),
    );
    expect(kernel.calls.last.$2, {
      'session_id': 's1',
      'text': 'Ready',
      'ref_gone': 'e9',
      'timeout_ms': 777,
    });
    await adapter.execute(
      _context(
        'browser_snapshot',
        {
          'scope_ref': 'e2',
          'offset': 17,
          'max_chars': 3456,
          'since_rev': 9,
          'interactive_only': false,
        },
        kernel,
        state,
      ),
    );
    expect(kernel.calls.last.$2, {
      'session_id': 's1',
      'scope_ref': 'e2',
      'offset': 17,
      'max_chars': 3456,
      'since_rev': 9,
      'interactive_only': false,
    });
  });

  test('web_extract sends each URL through its own kernel call', () async {
    final kernel = _Kernel(
      (_, args) => {'url': args['url'], 'content': 'page'},
    );
    final state = _State();
    const adapter = WebExtractToolAdapter();
    final ctx = _context(
      'web_extract',
      {
        'urls': ['https://a.example/', 'https://b.example/'],
      },
      kernel,
      state,
    );

    final planned = adapter.preview(ctx)!;
    expect(planned, hasLength(2));
    expect(
      planned.every((call) => call.kernelName == 'v2_web_extract_url'),
      isTrue,
    );
    final result = await adapter.execute(ctx);
    expect(kernel.calls.map((call) => call.$2['url']), [
      'https://a.example/',
      'https://b.example/',
    ]);
    expect(result.content, contains('https://b.example/'));
  });

  for (final url in [
    'https://x.example/item?id=1',
    'https://x.example/watch?v=clip',
    'https://x.example/index.php?title=Article',
    'https://x.example/item?api_key=sk-fixture-secret',
    'https://user:password@x.example/item?id=1',
  ]) {
    test('web_extract preserves raw URL for preview and call $url', () async {
      final kernel = _Kernel(
        (_, args) => {'url': args['url'], 'content': 'page'},
      );
      const adapter = WebExtractToolAdapter();
      final ctx = _context(
        'web_extract',
        {
          'urls': [url],
        },
        kernel,
        _State(),
      );
      expect(adapter.preview(ctx)!.single.arguments['url'], url);
      final result = await adapter.execute(ctx);
      expect(kernel.calls.single.$2['url'], url);
      final page =
          ((jsonDecode(result.content) as Map)['results'] as List).single;
      expect(
        page['url'],
        'https://x.example/${Uri.parse(url).pathSegments.last}',
      );
      expect(result.content, isNot(contains('?')));
      expect(result.content, isNot(contains('password')));
    });
  }

  test('web_extract resumes with earlier per-URL results in order', () async {
    final kernel = _Kernel(
      (_, args) => {'url': args['url'], 'content': 'last'},
    );
    const adapter = WebExtractToolAdapter();
    final ctx = _context(
      'web_extract',
      {
        'urls': [
          'https://a.example/',
          'https://b.example/',
          'https://c.example/',
        ],
      },
      kernel,
      _State(),
    );
    final paused = KernelInvocationResult(
      kernelName: 'v2_web_extract_url',
      result: AgentCapabilityResult.ok({
        'url': 'https://b.example/',
        'content': 'middle',
      }),
      purity: AgentCapabilityPurity.pureRead,
      dispatched: true,
    );
    final result = await adapter.completeAfterRestart(
      ctx,
      pausedInvocationIndex: 1,
      pausedResult: paused,
      earlierInvocationResults: const [
        {
          'kernelName': 'v2_web_extract_url',
          'data': {'url': 'https://a.example/', 'content': 'first'},
        },
      ],
    );
    expect(
      result.content.indexOf('first'),
      lessThan(result.content.indexOf('middle')),
    );
    expect(
      result.content.indexOf('middle'),
      lessThan(result.content.indexOf('last')),
    );
  });

  test('web_extract keeps a per-URL error beside a good page', () async {
    final kernel = _Kernel(
      (_, args) => {'url': args['url'], 'content': 'page'},
    );
    final result = await const WebExtractToolAdapter().execute(
      _context(
        'web_extract',
        {
          'urls': [
            'https://example.com',
            {'unexpected': true},
          ],
        },
        kernel,
        _State(),
      ),
    );
    expect(kernel.calls, hasLength(1));
    expect(result.content, contains('Expected a URL string.'));
    expect(result.content, contains('https://example.com'));
  });

  test('browser opens, navigates, goes back and accepts @ refs', () async {
    final kernel = _Kernel((_, _) => {'session_id': 's1'});
    final state = _State();
    final adapter = BrowserToolAdapter(
      'browser',
      () => throw UnimplementedError(),
    );
    await adapter.execute(
      _context(
        'browser_navigate',
        {'url': 'https://example.com'},
        kernel,
        state,
      ),
    );
    expect(kernel.calls.last.$1, 'agent_browser_open');
    expect(state.read('sessionId'), 's1');

    await adapter.execute(
      _context(
        'browser_navigate',
        {'url': 'https://example.com/next'},
        kernel,
        state,
      ),
    );
    expect(kernel.calls.last.$1, 'agent_browser_navigate');
    expect(kernel.calls.last.$2['session_id'], 's1');

    await BrowserToolAdapter(
      'browser',
      () => throw UnimplementedError(),
    ).execute(_context('browser_back', {}, kernel, state));
    expect(kernel.calls.last.$2['direction'], 'back');

    await BrowserToolAdapter(
      'browser',
      () => throw UnimplementedError(),
    ).execute(_context('browser_click', {'ref': '@e5'}, kernel, state));
    expect(kernel.calls.last.$2['ref'], 'e5');
  });

  test(
    'consecutive turns close only obsolete ownership and open a fresh session',
    () async {
      final kernel = _Kernel(
        (name, _) => {
          'session_id': name == 'agent_browser_open' ? 'fresh' : 'old',
        },
      );
      final state = _State()..values.addAll({'sessionId': 'old', 'runId': 1});
      final adapter = BrowserToolAdapter(
        'browser',
        () => throw UnimplementedError(),
      );
      await adapter.execute(
        _context(
          'browser_navigate',
          {'url': 'https://example.com'},
          kernel,
          state,
          runId: 2,
        ),
      );
      expect(kernel.calls.map((call) => call.$1), [
        'agent_browser_close',
        'agent_browser_open',
      ]);
      expect(kernel.calls.first.$2, {'session_id': 'old', 'owning_run_id': 1});
      expect(state.read('sessionId'), 'fresh');
      expect(state.read('runId'), 2);
      await adapter.execute(
        _context('browser_snapshot', {}, kernel, state, runId: 2),
      );
      expect(kernel.calls.last.$1, 'agent_browser_snapshot');
    },
  );

  test(
    'legacy persisted handle cannot be borrowed for inspection and navigation opens fresh',
    () async {
      final kernel = _Kernel((_, _) => {'session_id': 'fresh'});
      final state = _State()..values['sessionId'] = 'old';
      final adapter = BrowserToolAdapter(
        'browser',
        () => throw UnimplementedError(),
      );
      final denied = await adapter.execute(
        _context('browser_snapshot', {}, kernel, state),
      );
      expect(denied.outcome.name, 'error');
      expect(kernel.calls, isEmpty);
      await adapter.execute(
        _context(
          'browser_navigate',
          {'url': 'https://example.com'},
          kernel,
          state,
        ),
      );
      expect(kernel.calls.single.$1, 'agent_browser_open');
    },
  );

  test(
    'a timed-out browser session is reopened on the next navigation',
    () async {
      final state = _State()..values.addAll({'sessionId': 'stale', 'runId': 1});
      final kernel = _Kernel(
        (name, _) => name == 'agent_browser_navigate'
            ? {
                'session_id': 'stale',
                'timed_out': true,
                'error': 'Browser navigation timed out.',
              }
            : {'session_id': 'fresh'},
      );
      final adapter = BrowserToolAdapter(
        'browser',
        () => throw UnimplementedError(),
      );
      await adapter.execute(
        _context(
          'browser_navigate',
          {'url': 'https://example.com/catalog'},
          kernel,
          state,
        ),
      );
      expect(state.read('sessionId'), isNull);
      final preview = adapter.preview(
        _context('browser_vision', {}, kernel, state),
      );
      expect(
        preview,
        isNull,
        reason: 'Do not screenshot an engine session closed by timeout',
      );
      await adapter.execute(
        _context(
          'browser_navigate',
          {'url': 'https://example.com/catalog'},
          kernel,
          state,
        ),
      );
      expect(kernel.calls.last.$1, 'agent_browser_open');
      expect(state.read('sessionId'), 'fresh');
    },
  );

  test('full snapshot uses extract and select keeps values', () async {
    final kernel = _Kernel((_, _) => {'session_id': 's1'});
    final state = _State()..values.addAll({'sessionId': 's1', 'runId': 1});
    await BrowserToolAdapter(
      'browser',
      () => throw UnimplementedError(),
    ).execute(_context('browser_snapshot', {'full': true}, kernel, state));
    expect(kernel.calls.last.$1, 'agent_browser_extract');

    await BrowserToolAdapter(
      'browser',
      () => throw UnimplementedError(),
    ).execute(
      _context(
        'browser_select',
        {
          'ref': 'e3',
          'values': ['medium'],
        },
        kernel,
        state,
      ),
    );
    expect(kernel.calls.last.$2['values_or_labels'], ['medium']);
  });

  test('browser type, press and scroll preserve engine arguments', () async {
    final kernel = _Kernel((_, _) => {'session_id': 's1'});
    final state = _State()..values.addAll({'sessionId': 's1', 'runId': 1});
    final adapter = BrowserToolAdapter(
      'browser',
      () => throw UnimplementedError(),
    );

    await adapter.execute(
      _context('browser_type', {'ref': 'e2', 'text': 'hello'}, kernel, state),
    );
    expect(kernel.calls.last.$1, 'agent_browser_type');
    expect(kernel.calls.last.$2, containsPair('ref', 'e2'));
    expect(kernel.calls.last.$2, containsPair('text', 'hello'));
    expect(kernel.calls.last.$2, containsPair('clear', true));

    await adapter.execute(
      _context('browser_press', {'key': 'Enter'}, kernel, state),
    );
    expect(kernel.calls.last.$1, 'agent_browser_press');
    expect(kernel.calls.last.$2, containsPair('key', 'Enter'));

    await adapter.execute(
      _context('browser_scroll', {'direction': 'down'}, kernel, state),
    );
    expect(kernel.calls.last.$1, 'agent_browser_scroll');
    expect(kernel.calls.last.$2, containsPair('direction', 'down'));
    expect(kernel.calls.last.$2, containsPair('amount', 500));
  });

  test(
    'browser extras use guarded kernel calls and vision passes annotate',
    () async {
      expect(
        BrowserRuntimeToolFamily.names,
        containsAll(['browser_get_images', 'browser_console']),
      );
      final consoleParameters =
          (const HermesToolSchemaCatalog().functionSchema(
                    'browser_console',
                  )['function']
                  as Map)['parameters']
              as Map;
      expect(
        (consoleParameters['properties'] as Map).containsKey('expression'),
        isFalse,
      );
      final kernel = _Kernel((_, _) => {'session_id': 's1'});
      final state = _State()..values.addAll({'sessionId': 's1', 'runId': 1});
      final adapter = BrowserToolAdapter(
        'browser',
        () => throw UnimplementedError(),
      );
      final vision = adapter.preview(
        _context(
          'browser_vision',
          {'question': 'Look', 'annotate': true},
          kernel,
          state,
        ),
      )!;
      expect(vision.single.kernelName, 'agent_browser_screenshot');
      expect(vision.single.arguments['annotate'], true);
      await adapter.execute(_context('browser_get_images', {}, kernel, state));
      expect(kernel.calls.last.$1, 'agent_browser_get_images');
      await adapter.execute(
        _context('browser_console', {'clear': true}, kernel, state),
      );
      expect(kernel.calls.last.$1, 'agent_browser_console');
      expect(kernel.calls.last.$2['clear'], true);
      final before = kernel.calls.length;
      final rejected = await adapter.execute(
        _context(
          'browser_console',
          {'expression': 'document.cookie'},
          kernel,
          state,
        ),
      );
      expect(rejected.content, contains('unavailable'));
      expect(kernel.calls, hasLength(before));
    },
  );
}
