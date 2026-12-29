// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:convert';
import 'package:unboundchat/services/agent/trace/agent_fault_classifier.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/web/web_tool_family.dart';

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;
}

class _State extends Fake implements ToolAdapterState {}

class _Kernel implements KernelInvoker {
  final calls = <String>[];
  @override
  AgentPermissionDecision preview(String name, Map<String, Object?> args) =>
      AgentPermissionDecision.allow;
  @override
  Future<KernelInvocationResult> call(
    String name,
    Map<String, Object?> args,
  ) async {
    calls.add(args['url'] as String);
    return _result({'url': args['url'], 'content': 'Actual later result'});
  }
}

KernelInvocationResult _result(Map<String, Object?> data, {String? error}) =>
    KernelInvocationResult(
      kernelName: 'v2_web_extract_url',
      result: AgentCapabilityResult(data: data, error: error),
      purity: AgentCapabilityPurity.pureRead,
      dispatched: true,
    );
Map<String, Object?> _snapshot(
  String url, {
  String content = 'Actual earlier result',
}) => {
  'kernelName': 'v2_web_extract_url',
  'data': {'url': url, 'content': content},
};
Future<ToolExecutionOutcome> _resume(
  _Kernel kernel,
  List<Object?> urls,
  int index,
  List<Map<String, Object?>> history, {
  KernelInvocationResult? paused,
}) => const WebExtractToolAdapter().completeAfterRestart(
  ToolInvocationContext(
    toolCallId: 'call',
    toolName: 'web_extract',
    arguments: {'urls': urls},
    rawArguments: '{}',
    turn: _Turn(),
    kernel: kernel,
    state: _State(),
  ),
  pausedInvocationIndex: index,
  pausedResult:
      paused ??
      _result({
        'url': urls.whereType<String>().elementAt(index),
        'content': 'Actual resumed result',
      }),
  earlierInvocationResults: history,
);
List<Map> _pages(ToolExecutionOutcome result) =>
    ((jsonDecode(result.content) as Map)['results'] as List).cast<Map>();
void main() {
  const a = 'https://a.example/';
  const b = 'https://b.example/';
  const c = 'https://c.example/';
  const d = 'https://d.example/';
  test(
    'restart sends the full query for later reads and strips the result',
    () async {
      const later = 'https://x.example/item?id=1';
      final kernel = _Kernel();
      final result = await _resume(kernel, [a, later], 0, []);
      expect(kernel.calls, [later]);
      expect(_pages(result)[1]['url'], 'https://x.example/item');
      expect(result.content, isNot(contains('?id=1')));
    },
  );
  test('fix B1 restart never restores private URL bits', () async {
    const secret =
        'https://a.example/page?login_hint=owner@example.com#access_token=private-access';
    final result = await _resume(
      _Kernel(),
      [secret, b],
      1,
      [_snapshot('https://a.example/page')],
    );
    expect(_pages(result)[0]['url'], 'https://a.example/page');
    expect(_pages(result)[0]['content'], 'Actual earlier result');
    expect(result.content, isNot(contains('owner@example.com')));
    expect(result.content, isNot(contains('access_token')));
  });
  test(
    'fix B1 missing restart history never restores private URL bits',
    () async {
      const secret = 'https://a.example/page?code=private-code';
      final result = await _resume(_Kernel(), [secret, b], 1, []);
      expect(_pages(result)[0]['url'], 'https://a.example/page');
      expect(result.content, isNot(contains('private-code')));
    },
  );
  test(
    'fix B1 capped history with same path and distinct queries is ambiguous',
    () async {
      final result = await _resume(
        _Kernel(),
        ['https://a.example/page?day=1', 'https://a.example/page?day=2', b],
        2,
        [_snapshot('https://a.example/page')],
      );
      expect(
        _pages(
          result,
        ).take(2).every((page) => page['status'] == 'unknown_after_restart'),
        true,
      );
    },
  );
  test(
    'elided middle result stays unknown while later authorized URL runs once',
    () async {
      final kernel = _Kernel();
      final result = await _resume(kernel, [a, b, c, d], 2, [_snapshot(a)]);
      final data = jsonDecode(result.content) as Map;
      final pages = _pages(result);
      expect(pages.map((p) => p['url']), [a, b, c, d]);
      expect(pages[0]['content'], 'Actual earlier result');
      expect(pages[1]['status'], 'unknown_after_restart');
      expect(pages[1]['error_type'], 'earlier_result_not_retained');
      expect(pages[1].containsKey('content'), false);
      expect(pages[2]['content'], 'Actual resumed result');
      expect(pages[3]['content'], 'Actual later result');
      expect(data['partial_after_restart'], true);
      expect(data['earlier_results_not_retained'], 1);
      expect(
        AgentFaultClassifier.result(Map<String, Object?>.from(data))?.code,
        'earlier_result_not_retained',
      );
      expect(result.outcome, SessionToolOutcome.error);
      expect(kernel.calls, [d]);
    },
  );
  test(
    'duplicate URLs in capped history are ambiguous rather than reassigned',
    () async {
      final kernel = _Kernel();
      final result = await _resume(kernel, [a, a, c, d], 2, [_snapshot(a)]);
      final pages = _pages(result);
      expect(
        pages.take(2).every((p) => p['status'] == 'unknown_after_restart'),
        true,
      );
      expect(pages.take(2).any((p) => p.containsKey('content')), false);
      expect(
        (jsonDecode(result.content) as Map)['earlier_results_not_retained'],
        2,
      );
      expect(kernel.calls, [d]);
    },
  );
  test(
    'complete native duplicate history keeps distinct ordinal results',
    () async {
      final kernel = _Kernel();
      final result = await _resume(
        kernel,
        [a, a, c],
        2,
        [_snapshot(a, content: 'First'), _snapshot(a, content: 'Second')],
      );
      expect(_pages(result).take(2).map((p) => p['content']), [
        'First',
        'Second',
      ]);
      expect(result.outcome, SessionToolOutcome.ok);
      expect(kernel.calls, isEmpty);
    },
  );
  test(
    'malformed wrong-kernel and outside-prefix snapshots cannot claim a page',
    () async {
      for (final entry in <Map<String, Object?>>[
        {
          'kernelName': 'v2_tasks',
          'data': {'url': a, 'content': 'Not a page'},
        },
        {'kernelName': 'v2_web_extract_url', 'data': 'Not a map'},
        _snapshot(d),
        {
          'kernelName': 'v2_web_extract_url',
          'data': {'url': a},
          'error': 42,
        },
      ]) {
        final kernel = _Kernel();
        final result = await _resume(kernel, [a, b, c, d], 2, [entry]);
        expect(
          _pages(
            result,
          ).take(2).every((p) => p['status'] == 'unknown_after_restart'),
          true,
        );
        expect(kernel.calls, [d]);
      }
    },
  );
  test(
    'partial native error without identity cannot be assigned by guess',
    () async {
      final kernel = _Kernel();
      final result = await _resume(
        kernel,
        [a, b, c],
        2,
        [
          {
            'kernelName': 'v2_web_extract_url',
            'data': {'status': 'error'},
            'error': 'Actual native failure',
          },
        ],
      );
      expect(
        _pages(
          result,
        ).take(2).every((p) => p['status'] == 'unknown_after_restart'),
        true,
      );
      expect(kernel.calls, isEmpty);
    },
  );
  test(
    'complete verified ordinal history preserves actual native error',
    () async {
      final kernel = _Kernel();
      final result = await _resume(
        kernel,
        [a, b],
        1,
        [
          {
            'kernelName': 'v2_web_extract_url',
            'data': {'status': 'error'},
            'error': 'Actual native failure',
          },
        ],
      );
      expect(_pages(result)[0]['error'], 'Actual native failure');
      expect(_pages(result)[0]['url'], a);
      expect(result.outcome, SessionToolOutcome.error);
      expect(kernel.calls, isEmpty);
    },
  );
  test(
    'paused native error without identity remains an error beside later results',
    () async {
      final kernel = _Kernel();
      final result = await _resume(
        kernel,
        [a, b],
        0,
        [],
        paused: _result({'status': 'error'}, error: 'Actual resumed failure'),
      );
      expect(_pages(result)[0]['error'], 'Actual resumed failure');
      expect(_pages(result)[0].containsKey('content'), false);
      expect(result.outcome, SessionToolOutcome.error);
      expect(kernel.calls, [b]);
    },
  );
  test('invalid paused index dispatches no later URL', () async {
    for (final index in [-1, 2]) {
      final kernel = _Kernel();
      final result = await _resume(
        kernel,
        [a, b],
        index,
        [],
        paused: _result({'url': a}),
      );
      expect(result.outcome, SessionToolOutcome.error);
      expect(kernel.calls, isEmpty);
      expect(
        AgentFaultClassifier.result(
          Map<String, Object?>.from(jsonDecode(result.content) as Map),
        )?.code,
        'arguments_invalid',
      );
    }
  });
  test(
    'invalid input slots do not consume kernel invocation indices',
    () async {
      final kernel = _Kernel();
      final result = await _resume(
        kernel,
        [
          a,
          {'bad': true},
          b,
          c,
        ],
        1,
        [],
      );
      final pages = _pages(result);
      expect(pages, hasLength(4));
      expect(pages[0]['status'], 'unknown_after_restart');
      expect(pages[1]['error'], 'Expected a URL string.');
      expect(pages[2]['url'], b);
      expect(kernel.calls, [c]);
    },
  );
}
